---@type table Store module; the table returned at end of file.
local store = {}


local util = require 'server.util'
---@type table Column back-fills for tables that predate a column (server.migrations).
local migrations = require 'server.migrations'
local function newId() return util.newId(10) end

---@type fun(): string Public alias - composers outside this module (mail actions, the
---accounts-engine delivery mailer) mint their message ids through the store.
store.newId = newId

-- Server-side pepper mixed into every password hash.
---@type string
local PEPPER = 'sd-phone-v1::mail::do-not-leak-this-string'

---@type integer System mails held per identity while it has no mailbox; the oldest go first.
local PENDING_CAP = 25
---@type integer Seconds a held mail waits for a mailbox before it is dropped.
local PENDING_TTL = 14 * 24 * 3600

---The pre-engine mailbox digest: a stable 24-character hex string under a pepper shipped in the
---source, so it protects nothing. Verification only; nothing new is written in this format, and a
---mailbox still holding one is moved to the engine's scrypt hash on its next sign-in.
---@param password string
---@return string 24-char hex digest
function store.hashPassword(password)
    local input = password .. PEPPER
    local h1, h2, h3 = 0x12345678, 0x87654321, 0xABCDEF01
    for i = 1, #input do
        local b = input:byte(i)
        h1 = (h1 * 31 + b) & 0xFFFFFFFF
        h2 = ((h2 ~ ((b << (i % 8)) & 0xFFFFFFFF)) + 0x9E3779B9) & 0xFFFFFFFF
        h3 = (((h3 << 5) | (h3 >> 27)) + b * (h1 + 1)) & 0xFFFFFFFF
    end
    return ('%08x%08x%08x'):format(h1, h2, h3)
end

---Decodes a JSON column value: tables pass through, strings are JSON-decoded, and anything
---else (or a failed decode) becomes {}.
---@param value any
---@return table
local function decodeJson(value)
    if value == nil then return {} end
    if type(value) == 'table' then return value end
    if type(value) == 'string' then
        local ok, decoded = pcall(json.decode, value)
        if ok and type(decoded) == 'table' then return decoded end
    end
    return {}
end

---Encode a table for a JSON column; nil becomes an empty array/object.
---@param tbl table|nil
---@return string
local function encodeJson(tbl) return json.encode(tbl or {}) end

---@type table<string, { owner: thread|nil, waiting: table[] }> Mailbox write locks, keyed by
---lowercased address. An entry exists only while someone holds or awaits it.
local locks = {}

---Runs `fn` while holding the mailbox's write lock. Every write here reads the whole messages
---blob, changes it in Lua and writes it back, awaiting the database at both ends, so two writes to
---one mailbox used to interleave and the second silently dropped what the first had added - a
---lost mail on a busy inbox. Holders run one at a time in arrival order; the thread that already
---holds the lock may take it again, so a locked write can call another. Code that cannot yield
---(a main chunk) cannot wait its turn either, so it runs unlocked rather than stranding a waiter
---that would jam the mailbox for good.
---@param email string mailbox address
---@param fn fun(): any work to run under the lock
---@return any ... whatever `fn` returns; an error inside it releases the lock and is re-raised
local function withMailbox(email, fn)
    local key = tostring(email or ''):lower()
    local me = coroutine.running()
    local lock = locks[key]
    if lock and lock.owner == me then return fn() end
    if lock then
        if not coroutine.isyieldable() then return fn() end
        local turn = promise.new()
        lock.waiting[#lock.waiting + 1] = turn
        Citizen.Await(turn)
    else
        lock = { waiting = {} }
        locks[key] = lock
    end
    lock.owner = me
    local res = table.pack(pcall(fn))
    lock.owner = nil
    local nextTurn = table.remove(lock.waiting, 1)
    if nextTurn then nextTurn:resolve() else locks[key] = nil end
    if not res[1] then error(res[2], 0) end
    return table.unpack(res, 2, res.n)
end

store.withMailbox = withMailbox

---@type integer Hard ceiling on one account's stored messages blob. Every append, mark-read and
---flag is a read-decode-encode-write of the WHOLE blob on the main thread, so the blob size is
---what a caller pays per call - MaxMessagesPerAccount alone does not bound it, because one
---message can carry a 10k body plus five 5k note attachments.
local MAX_ACCOUNT_BYTES = 512 * 1024

---Drops the oldest messages until the array's encoded size fits the account budget. The newest
---message is always kept, even alone over budget, so a delivery is never silently lost.
---@param messages table[] oldest-first
---@return table[] messages the same array when it already fits
local function fitBudget(messages)
    local total, from = 2, 1
    for i = #messages, 1, -1 do
        local encodedOk, encoded = pcall(json.encode, messages[i])
        total = total + ((encodedOk and type(encoded) == 'string') and #encoded + 1 or MAX_ACCOUNT_BYTES)
        if total > MAX_ACCOUNT_BYTES and i < #messages then from = i + 1; break end
    end
    if from == 1 then return messages end

    local out = {}
    for i = from, #messages do out[#out + 1] = messages[i] end
    return out
end

---Hydrate a raw row from `phone_mail_accounts` into the canonical Lua shape with `messages`
---and `logged_in_citizens` pre-decoded.
---@param row table|nil
---@return table|nil
local function hydrateRow(row)
    if not row then return nil end
    return {
        email              = row.email,
        password_hash      = row.password_hash,
        display_name       = row.display_name,
        messages           = decodeJson(row.messages),
        logged_in_citizens = decodeJson(row.logged_in_citizens),
    }
end

---@type integer Rows per statement when the session index is rebuilt, matching the lb-phone
---importer's chunk size.
local RECONCILE_CHUNK = 300

---Rebuilds `phone_mail_sessions` from `logged_in_citizens`, which stays the source of truth.
---Runs every boot so an older install, a hand-edited row or a table truncated out from under the
---index self-heals; when the two already agree it is two reads and no writes.
---@return integer added
---@return integer removed
local function reconcileSessions()
    local accounts = MySQL.query.await('SELECT email, logged_in_citizens FROM phone_mail_accounts') or {}
    local want = {}
    for i = 1, #accounts do
        local email = accounts[i].email
        local list = decodeJson(accounts[i].logged_in_citizens)
        for j = 1, #list do
            local cid = list[j]
            if type(cid) == 'string' and cid ~= '' and type(email) == 'string' then
                want[cid .. '\0' .. email:lower()] = { cid, email }
            end
        end
    end

    local have = MySQL.query.await('SELECT citizenid, email FROM phone_mail_sessions') or {}
    local stale = {}
    for i = 1, #have do
        local key = tostring(have[i].citizenid) .. '\0' .. tostring(have[i].email):lower()
        if want[key] then want[key] = nil else stale[#stale + 1] = have[i] end
    end

    local add = {}
    for _, pair in pairs(want) do add[#add + 1] = pair end

    for i = 1, #add, RECONCILE_CHUNK do
        local groups, params = {}, {}
        for j = i, math.min(i + RECONCILE_CHUNK - 1, #add) do
            groups[#groups + 1] = '(?,?)'
            params[#params + 1] = add[j][1]
            params[#params + 1] = add[j][2]
        end
        MySQL.query.await(
            'INSERT IGNORE INTO phone_mail_sessions (citizenid, email) VALUES ' .. table.concat(groups, ','), params)
    end

    for i = 1, #stale, RECONCILE_CHUNK do
        local groups, params = {}, {}
        for j = i, math.min(i + RECONCILE_CHUNK - 1, #stale) do
            groups[#groups + 1] = '(?,?)'
            params[#params + 1] = stale[j].citizenid
            params[#params + 1] = stale[j].email
        end
        MySQL.query.await(
            'DELETE FROM phone_mail_sessions WHERE (citizenid, email) IN (' .. table.concat(groups, ',') .. ')', params)
    end

    return #add, #stale
end

---@type fun(): integer, integer Public alias so the lb-phone importer can rebuild the index right
---after it writes logged_in_citizens, instead of leaving mail signed out until the next boot.
store.reconcileSessions = reconcileSessions

---@type boolean Whether phone_mail_accounts carries unread_inbox. Set by ensureSchema; until then,
---and on a database where the column could not be added, counts come from the blobs as before.
local unreadColumn = false

---True when a column is present on a table.
---@param tbl string
---@param column string
---@return boolean
local function hasColumn(tbl, column)
    return (tonumber(MySQL.scalar.await([[
        SELECT COUNT(*) FROM information_schema.columns
        WHERE table_schema = DATABASE() AND table_name = ? AND column_name = ?
    ]], { tbl, column })) or 0) > 0
end

---Unread inbox messages in a decoded messages array: the number the badge shows for a mailbox.
---@param messages table[]
---@return integer unread
local function countUnread(messages)
    local n = 0
    for i = 1, #messages do
        local m = messages[i]
        if m.folder == 'inbox' and m.read ~= true then n = n + 1 end
    end
    return n
end

---Creates the single Mail table idempotently. Run once at boot. lb-phone's mail app uses the
---same table name with a different shape; such a table is moved aside first.
function store.ensureSchema()
    util.rescueLegacyTable('phone_mail_accounts', 'password_hash')

    MySQL.query.await([[
        CREATE TABLE IF NOT EXISTS phone_mail_accounts (
            email              VARCHAR(64)  NOT NULL,
            password_hash      VARCHAR(255) NOT NULL,
            display_name       VARCHAR(64)  NOT NULL,
            messages           JSON         NOT NULL,
            logged_in_citizens JSON         NOT NULL,
            created_by_cid     VARCHAR(64)  NULL,
            created_at         TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
            unread_inbox       INT          NULL,
            PRIMARY KEY (email)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
    ]])

    -- Signing out only drops the session, so the concurrent-session cap cannot bound how many
    -- accounts one character has minted. This column is what a lifetime cap counts.
    util.ensureColumns('phone_mail_accounts', {
        display_name       = "display_name VARCHAR(64) NOT NULL DEFAULT ''",
        messages           = 'messages JSON NULL',
        logged_in_citizens = 'logged_in_citizens JSON NULL',
        created_by_cid     = 'created_by_cid VARCHAR(64) NULL',
        created_at         = 'created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP',
    })
    migrations.apply('phone_mail_accounts')
    unreadColumn = hasColumn('phone_mail_accounts', 'unread_inbox')
    util.ensureIndex('phone_mail_accounts', 'idx_phone_mail_accounts_creator', '(created_by_cid)')

    -- Index over logged_in_citizens: JSON_SEARCH cannot use one, so every badge snapshot scanned
    -- the whole accounts table and decoded each match's messages blob. The collation has to match
    -- first: joining two IMPLICIT collations is a hard "illegal mix of collations" error, not a
    -- slow query, on a database whose accounts table drifted to MariaDB's newer default.
    util.ensureCollation('phone_mail_accounts')

    util.ensureTable('phone_mail_sessions', 'citizenid', [[
        CREATE TABLE IF NOT EXISTS phone_mail_sessions (
            citizenid VARCHAR(64) NOT NULL,
            email     VARCHAR(64) NOT NULL,
            PRIMARY KEY (citizenid, email),
            KEY idx_phone_mail_sessions_email (email)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
    ]])

    util.ensureTable('phone_mail_saved_emails', 'citizenid', [[
        CREATE TABLE IF NOT EXISTS phone_mail_saved_emails (
            citizenid  VARCHAR(64)  NOT NULL,
            email      VARCHAR(128) NOT NULL,
            declined   TINYINT(1)   NOT NULL DEFAULT 0,
            created_at TIMESTAMP    NOT NULL DEFAULT CURRENT_TIMESTAMP,
            PRIMARY KEY (citizenid, email)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
    ]])

    -- Backfills installs that created the table before the declined flag existed.
    local declinedPresent = MySQL.scalar.await([[
        SELECT COUNT(*) FROM information_schema.columns
        WHERE table_schema = DATABASE() AND table_name = 'phone_mail_saved_emails' AND column_name = 'declined'
    ]])
    if (tonumber(declinedPresent) or 0) == 0 then
        MySQL.query.await('ALTER TABLE phone_mail_saved_emails ADD COLUMN declined TINYINT(1) NOT NULL DEFAULT 0')
    end

    MySQL.query.await([[
        CREATE TABLE IF NOT EXISTS phone_mail_pending (
            id         BIGINT      NOT NULL AUTO_INCREMENT,
            citizenid  VARCHAR(64) NOT NULL,
            mail       LONGTEXT    NOT NULL,
            created_at INT         NOT NULL,
            PRIMARY KEY (id),
            KEY idx_phone_mail_pending_cid (citizenid, id)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
    ]])
    MySQL.update.await('DELETE FROM phone_mail_pending WHERE created_at < ?', { os.time() - PENDING_TTL })

    -- Last, after every CREATE TABLE above: this is the only step here that reads player data, so
    -- a throw inside it must not cost the tables below it.
    local added, removed = reconcileSessions()
    if added + removed > 0 then
        print(('^3[sd-phone]^0 phone_mail_sessions reconciled: +%d, -%d'):format(added, removed))
    end
end

---Reads a mail account without its messages blob (nil if no row matches): address, credential
---column, display name and signed-in list. What an ownership check or a sender lookup needs, at
---none of the cost of decoding up to 512 KB of mail. Read-only.
---@param email string
---@return { email: string, password_hash: string, display_name: string, logged_in_citizens: string[] }|nil
function store.getAccountSummary(email)
    if not email or email == '' then return nil end
    local row = MySQL.single.await(
        'SELECT email, password_hash, display_name, logged_in_citizens FROM phone_mail_accounts WHERE email = ?',
        { email }
    )
    if not row then return nil end
    return {
        email              = row.email,
        password_hash      = row.password_hash,
        display_name       = row.display_name,
        logged_in_citizens = decodeJson(row.logged_in_citizens),
    }
end

---Reads a single mail account (nil if no row matches); the email match is case-insensitive.
---Read-only.
---@param email string
---@return table|nil
function store.getAccount(email)
    if not email or email == '' then return nil end
    local row = MySQL.single.await(
        'SELECT email, password_hash, display_name, messages, logged_in_citizens FROM phone_mail_accounts WHERE email = ?',
        { email }
    )
    return hydrateRow(row)
end

---Inserts a brand-new account with empty messages + sessions. Returns false when the insert
---fails.
---@param email string
---@param passwordHash string
---@param displayName string
---@param createdByCid string|nil creator citizenid, stamped so a lifetime cap can count them
---@return boolean
function store.insertAccount(email, passwordHash, displayName, createdByCid)
    local ok = pcall(function()
        if unreadColumn then
            MySQL.insert.await([[
                INSERT INTO phone_mail_accounts (email, password_hash, display_name, messages, logged_in_citizens, created_by_cid, unread_inbox)
                VALUES (?, ?, ?, '[]', '[]', ?, 0)
            ]], { email, passwordHash, displayName, createdByCid })
        else
            MySQL.insert.await([[
                INSERT INTO phone_mail_accounts (email, password_hash, display_name, messages, logged_in_citizens, created_by_cid)
                VALUES (?, ?, ?, '[]', '[]', ?)
            ]], { email, passwordHash, displayName, createdByCid })
        end
    end)
    return ok
end

---How many accounts a character has ever created, signed in or not. Read-only.
---@param citizenid string
---@return number
function store.countAccountsCreatedBy(citizenid)
    local n = MySQL.scalar.await(
        'SELECT COUNT(*) FROM phone_mail_accounts WHERE created_by_cid = ?', { citizenid })
    return tonumber(n) or 0
end

---Adds a citizenid to an account's logged-in list. Idempotent. The session index row is written
---on the idempotent path too, so a session that predates the index (or one an external write
---added to the JSON) picks up its row here rather than waiting for a boot. Runs under the mailbox
---lock, since the list is rewritten whole like the messages are.
---@param email string
---@param citizenid string
---@return boolean
function store.addSession(email, citizenid)
    return withMailbox(email, function()
        local acc = store.getAccount(email); if not acc then return false end
        MySQL.insert.await(
            'INSERT IGNORE INTO phone_mail_sessions (citizenid, email) VALUES (?, ?)', { citizenid, acc.email })
        for i = 1, #acc.logged_in_citizens do
            if acc.logged_in_citizens[i] == citizenid then return true end
        end
        acc.logged_in_citizens[#acc.logged_in_citizens + 1] = citizenid
        local affected = MySQL.update.await(
            'UPDATE phone_mail_accounts SET logged_in_citizens = ? WHERE email = ?',
            { encodeJson(acc.logged_in_citizens), email }
        )
        return (affected or 0) > 0
    end)
end

---Removes a citizenid from an account's logged-in list. No-op when the citizenid was never in
---the list. Runs under the mailbox lock.
---@param email string
---@param citizenid string
---@return boolean
function store.removeSession(email, citizenid)
    return withMailbox(email, function()
        local acc = store.getAccount(email); if not acc then return false end
        local filtered = {}
        for i = 1, #acc.logged_in_citizens do
            if acc.logged_in_citizens[i] ~= citizenid then
                filtered[#filtered + 1] = acc.logged_in_citizens[i]
            end
        end
        local affected = MySQL.update.await(
            'UPDATE phone_mail_accounts SET logged_in_citizens = ? WHERE email = ?',
            { encodeJson(filtered), email }
        )
        MySQL.update.await(
            'DELETE FROM phone_mail_sessions WHERE citizenid = ? AND email = ?', { citizenid, acc.email })
        return (affected or 0) > 0
    end)
end

---Signs everyone but keepCid out of a mailbox; a nil keepCid signs everyone out. The index rows go
---even when the list never held them, because the password sync reads the index and a stale row
---would still receive the new password. Runs under the mailbox lock.
---@param email string
---@param keepCid? string citizen who stays signed in
---@return integer removed citizens taken off the list
function store.keepOnlySession(email, keepCid)
    return withMailbox(email, function()
        local acc = store.getAccount(email); if not acc then return 0 end
        local kept = {}
        for i = 1, #acc.logged_in_citizens do
            if acc.logged_in_citizens[i] == keepCid then kept[#kept + 1] = keepCid end
        end
        local removed = #acc.logged_in_citizens - #kept
        if removed > 0 then
            MySQL.update.await(
                'UPDATE phone_mail_accounts SET logged_in_citizens = ? WHERE email = ?',
                { encodeJson(kept), email }
            )
        end
        MySQL.update.await(
            'DELETE FROM phone_mail_sessions WHERE email = ? AND citizenid <> ?', { acc.email, keepCid or '' })
        return removed
    end)
end

---Lists every account the given citizenid is currently logged into, as an indexed join over
---`phone_mail_sessions`. Read-only.
---
---`logged_in_citizens` stays the source of truth: the junction only narrows which rows are read,
---and each candidate is still confirmed against the JSON, so an index row the JSON disagrees with
---is ignored rather than trusted.
---@param citizenid string
---@return table[] hydrated accounts
function store.listAccountsForCitizen(citizenid)
    local rows = MySQL.query.await([[
        SELECT a.email, a.password_hash, a.display_name, a.messages, a.logged_in_citizens
        FROM phone_mail_sessions s
        JOIN phone_mail_accounts a ON a.email = s.email
        WHERE s.citizenid = ?
          AND JSON_SEARCH(a.logged_in_citizens, 'one', ?) IS NOT NULL
        ORDER BY a.created_at ASC
    ]], { citizenid, citizenid }) or {}

    for i = 1, #rows do rows[i] = hydrateRow(rows[i]) end
    return rows
end

---The addresses of every mailbox the citizenid is signed into, oldest first, without decoding a
---single messages blob; the same confirmed join as listAccountsForCitizen. Read-only.
---@param citizenid string
---@return string[] emails
function store.listEmailsForCitizen(citizenid)
    local rows = MySQL.query.await([[
        SELECT a.email
        FROM phone_mail_sessions s
        JOIN phone_mail_accounts a ON a.email = s.email
        WHERE s.citizenid = ?
          AND JSON_SEARCH(a.logged_in_citizens, 'one', ?) IS NOT NULL
        ORDER BY a.created_at ASC
    ]], { citizenid, citizenid }) or {}
    local out = {}
    for i = 1, #rows do out[i] = rows[i].email end
    return out
end

---Writes an account's whole messages blob, and the unread count recomputed from that same array,
---so the count is never maintained by increments that could drift from the mail itself. Every
---message write goes through here, under the mailbox lock.
---@param email string
---@param messages table[]
---@return integer affected
local function writeMessages(email, messages)
    if not unreadColumn then
        return MySQL.update.await(
            'UPDATE phone_mail_accounts SET messages = ? WHERE email = ?',
            { encodeJson(messages), email }
        ) or 0
    end
    return MySQL.update.await(
        'UPDATE phone_mail_accounts SET messages = ?, unread_inbox = ? WHERE email = ?',
        { encodeJson(messages), countUnread(messages), email }
    ) or 0
end

---Counts one mailbox's unread inbox mail from its blob and stores the number, under the mailbox
---lock. Only a row whose count is unknown (imported, or written before the column existed) takes
---this path, once.
---@param email string
---@return integer unread
local function recountUnread(email)
    return withMailbox(email, function()
        local acc = store.getAccount(email); if not acc then return 0 end
        local n = countUnread(acc.messages)
        MySQL.update.await('UPDATE phone_mail_accounts SET unread_inbox = ? WHERE email = ?', { n, email })
        return n
    end)
end

---Fills unread_inbox for every mailbox that has no count yet. Runs after the schema boots, so the
---first badge after an update reads numbers instead of decoding every blob; anything it misses is
---counted the first time its badge is asked for.
---@return integer filled
function store.backfillUnread()
    if not unreadColumn then return 0 end
    local rows = MySQL.query.await('SELECT email FROM phone_mail_accounts WHERE unread_inbox IS NULL') or {}
    for i = 1, #rows do
        recountUnread(rows[i].email)
        Wait(0)
    end
    return #rows
end

---Appends a message to an account's messages array, pruning the oldest past `maxRetained`, under
---the mailbox lock. Returns false if the account doesn't exist; on success the account as written
---comes back too, so a sender needs no second read for its signed-in list.
---@param email string
---@param message table
---@param maxRetained number cap on stored messages per account; oldest pruned first
---@return boolean appended
---@return table|nil account hydrated account, messages as written
function store.appendMessage(email, message, maxRetained)
    return withMailbox(email, function()
        local acc = store.getAccount(email); if not acc then return false end
        acc.messages[#acc.messages + 1] = message

        if maxRetained and #acc.messages > maxRetained then
            local trimmed = {}
            local offset = #acc.messages - maxRetained
            for i = offset + 1, #acc.messages do
                trimmed[#trimmed + 1] = acc.messages[i]
            end
            acc.messages = trimmed
        end
        acc.messages = fitBudget(acc.messages)

        return writeMessages(email, acc.messages) > 0, acc
    end)
end

---Mutates a single message inside the account's JSON by id via `apply(message) -> message|nil`;
---apply returning nil deletes the message. Returns false when no message matched. Runs under the
---mailbox lock.
---@param email string
---@param messageId string
---@param apply fun(msg: table): table|nil
---@return boolean updated true if a message was found + persisted
function store.mutateMessage(email, messageId, apply)
    return withMailbox(email, function()
        local acc = store.getAccount(email); if not acc then return false end
        local rewritten = {}
        local hit = false
        for i = 1, #acc.messages do
            local m = acc.messages[i]
            if m.id == messageId then
                hit = true
                local replaced = apply(m)
                if replaced ~= nil then
                    rewritten[#rewritten + 1] = replaced
                end
            else
                rewritten[#rewritten + 1] = m
            end
        end
        if not hit then return false end
        return writeMessages(email, rewritten) > 0
    end)
end

---Marks every listed message id as read in a single read-modify-write, so a "mark all" cannot
---lose updates by racing N concurrent single-message writes. Ids not present are ignored. Runs
---under the mailbox lock.
---@param email string
---@param ids string[]
---@return number changed count of messages newly flagged read
function store.markManyRead(email, ids)
    return withMailbox(email, function()
        local acc = store.getAccount(email); if not acc then return 0 end
        local want = {}
        for i = 1, #ids do want[ids[i]] = true end
        local changed = 0
        for i = 1, #acc.messages do
            local m = acc.messages[i]
            if want[m.id] and m.read ~= true then
                m.read = true
                changed = changed + 1
            end
        end
        if changed == 0 then return 0 end
        writeMessages(email, acc.messages)
        return changed
    end)
end

---Overwrites an account's stored password hash.
---@param email string
---@param passwordHash string
function store.setPasswordHash(email, passwordHash)
    MySQL.update.await('UPDATE phone_mail_accounts SET password_hash = ? WHERE email = ?', { passwordHash, email })
end

---Permanently deletes an account and all its mail.
---@param email string
function store.deleteAccount(email)
    if not email or email == '' then return end
    MySQL.update.await('DELETE FROM phone_mail_accounts WHERE email = ?', { email })
    MySQL.update.await('DELETE FROM phone_mail_sessions WHERE email = ?', { email })
end

---Counts unread inbox messages across every Mail account the citizen is signed into. Every badge
---push asks for this, so it reads the stored per-mailbox count rather than decoding each blob; a
---mailbox with no count yet is counted from its blob once and remembered.
---@param citizenid string
---@return number
function store.unreadCount(citizenid)
    if not unreadColumn then
        local n = 0
        for _, acc in ipairs(store.listAccountsForCitizen(citizenid)) do n = n + countUnread(acc.messages) end
        return n
    end
    local rows = MySQL.query.await([[
        SELECT a.email, a.unread_inbox
        FROM phone_mail_sessions s
        JOIN phone_mail_accounts a ON a.email = s.email
        WHERE s.citizenid = ?
          AND JSON_SEARCH(a.logged_in_citizens, 'one', ?) IS NOT NULL
    ]], { citizenid, citizenid }) or {}
    local n = 0
    for i = 1, #rows do
        local count = tonumber(rows[i].unread_inbox)
        n = n + (count or recountUnread(rows[i].email))
    end
    return n
end

---A citizenid's saved compose addresses, oldest-saved first. Read-only.
---@param citizenid string
---@return string[]
function store.listSavedEmails(citizenid)
    local rows = MySQL.query.await(
        'SELECT email FROM phone_mail_saved_emails WHERE citizenid = ? AND declined = 0 ORDER BY created_at ASC, email ASC',
        { citizenid }) or {}
    local out = {}
    for i = 1, #rows do out[#out + 1] = rows[i].email end
    return out
end

---Addresses the citizenid declined the save prompt for; each suppresses future prompts.
---Read-only.
---@param citizenid string
---@return string[]
function store.listDeclinedEmails(citizenid)
    local rows = MySQL.query.await(
        'SELECT email FROM phone_mail_saved_emails WHERE citizenid = ? AND declined = 1 ORDER BY created_at ASC, email ASC',
        { citizenid }) or {}
    local out = {}
    for i = 1, #rows do out[#out + 1] = rows[i].email end
    return out
end

---Saves an address for a citizenid; a previously declined row is revived to saved. Returns
---false only when the per-character cap of saved rows is already reached.
---@param citizenid string
---@param email string
---@param maxSaved integer
---@return boolean
function store.addSavedEmail(citizenid, email, maxSaved)
    -- Count then insert: serialized per character so two saves at once cannot both pass the cap.
    return util.withLock('mail:saved:' .. tostring(citizenid), function()
    local count = tonumber(MySQL.scalar.await(
        'SELECT COUNT(*) FROM phone_mail_saved_emails WHERE citizenid = ? AND declined = 0', { citizenid })) or 0
    if count >= maxSaved then return false end
    MySQL.insert.await([[
        INSERT INTO phone_mail_saved_emails (citizenid, email, declined) VALUES (?, ?, 0)
        ON DUPLICATE KEY UPDATE declined = 0
    ]], { citizenid, email })
    return true
    end)
end

---Records a declined save prompt so the address is never offered again. A no-op when the
---address is already saved (INSERT IGNORE keeps the saved row).
---@param citizenid string
---@param email string
function store.declineSavedEmail(citizenid, email)
    MySQL.insert.await('INSERT IGNORE INTO phone_mail_saved_emails (citizenid, email, declined) VALUES (?, ?, 1)', { citizenid, email })
end

---Removes a saved address. Idempotent.
---@param citizenid string
---@param email string
function store.removeSavedEmail(citizenid, email)
    MySQL.update.await('DELETE FROM phone_mail_saved_emails WHERE citizenid = ? AND email = ?', { citizenid, email })
end

---Holds one system mail for an identity with no mailbox yet, keeping only the newest PENDING_CAP.
---@param citizenid string
---@param mail table systemSend payload, minus `to`
function store.queuePending(citizenid, mail)
    MySQL.insert.await('INSERT INTO phone_mail_pending (citizenid, mail, created_at) VALUES (?, ?, ?)',
        { citizenid, json.encode(mail), os.time() })
    MySQL.update.await([[
        DELETE FROM phone_mail_pending WHERE citizenid = ? AND id NOT IN (
            SELECT id FROM (
                SELECT id FROM phone_mail_pending WHERE citizenid = ? ORDER BY id DESC LIMIT ?
            ) newest
        )
    ]], { citizenid, citizenid, PENDING_CAP })
end

---Identities whose held mail is being drained right now.
local draining = {}

---Removes and returns every unexpired mail held for an identity, oldest first. One drain at a time
---per identity: the select and the delete are two awaits, so two overlapping drains used to read
---the same rows and deliver every held mail twice. The overlapping one gets nothing; the first
---delivers it all.
---@param citizenid string
---@return table[] mails systemSend payloads, minus `to`
function store.takePending(citizenid)
    if not citizenid or draining[citizenid] then return {} end
    draining[citizenid] = true
    local okRead, rows = pcall(MySQL.query.await,
        'SELECT id, mail FROM phone_mail_pending WHERE citizenid = ? AND created_at >= ? ORDER BY id ASC',
        { citizenid, os.time() - PENDING_TTL })
    rows = okRead and rows or {}
    if #rows == 0 then draining[citizenid] = nil return {} end
    local okDelete = pcall(MySQL.update.await, 'DELETE FROM phone_mail_pending WHERE citizenid = ? AND id <= ?',
        { citizenid, rows[#rows].id })
    draining[citizenid] = nil
    -- Not delivered when the delete failed: they stay held for the next drain instead of doubling.
    if not okDelete then return {} end

    local out = {}
    for i = 1, #rows do
        local mail = decodeJson(rows[i].mail)
        if next(mail) then out[#out + 1] = mail end
    end
    return out
end

return store
