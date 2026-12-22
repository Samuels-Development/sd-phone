---@type table Store module; the table returned at end of file.
local store = {}


local util = require 'server.util'
---@type table Column and index back-fills for tables that predate them (server.migrations).
local migrations = require 'server.migrations'
local function newId() return util.newId(7) end

store.newId = newId

---Decodes a value into a Lua table: tables pass through, strings are JSON-decoded, and
---anything else (or a failed decode) becomes {}.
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

store.decodeJson = decodeJson

---Encodes a meta table for storage; empty / nil tables become SQL NULL.
---@param tbl table|nil
---@return string|nil
local function encodeJson(tbl)
    if not tbl or next(tbl) == nil then return nil end
    return json.encode(tbl)
end

---Clears every stored group-member name. Members used to be stored under their character name,
---which unmasked whoever was behind a burner number to everyone in the group; names are now the
---member's own My Card name or nothing, and rows from before that fall back to the number.
---@return table stats { cleared }
local function clearGroupMemberNames()
    return { cleared = MySQL.update.await("UPDATE phone_message_group_members SET name = ''") or 0 }
end

---Creates the message tables idempotently, back-fills missing columns, and upgrades the
---reactions primary key. Run once at boot.
function store.ensureSchema()
    -- qb-phone's phone_messages carries a citizenid column too, so only `conversation` tells the
    -- two shapes apart.
    util.rescueLegacyTable('phone_messages', 'conversation')
    util.rescueLegacyTable('phone_message_reactions', 'mid')

    MySQL.query.await([[
        CREATE TABLE IF NOT EXISTS phone_messages (
            id            VARCHAR(16)  NOT NULL,
            mid           VARCHAR(16)  NULL,
            citizenid     VARCHAR(64)  NOT NULL,
            conversation  VARCHAR(48)  NOT NULL,
            sender        VARCHAR(32)  NOT NULL DEFAULT '',
            direction     VARCHAR(16)  NOT NULL,
            kind          VARCHAR(16)  NOT NULL DEFAULT 'text',
            body          TEXT         NULL,
            meta          JSON         NULL,
            is_read       TINYINT(1)   NOT NULL DEFAULT 0,
            withheld      TINYINT(1)   NOT NULL DEFAULT 0,
            created_at    BIGINT       NOT NULL,
            seen_at       BIGINT       NULL,
            PRIMARY KEY (id),
            INDEX idx_phone_messages_thread (citizenid, conversation, created_at),
            INDEX idx_phone_messages_mid (mid),
            INDEX idx_phone_messages_preview (citizenid, withheld, conversation, created_at, direction, is_read)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
    ]])
    util.ensureIndex('phone_messages', 'idx_phone_messages_unread', '(citizenid, is_read)')

    MySQL.query.await([[
        CREATE TABLE IF NOT EXISTS phone_message_reactions (
            mid         VARCHAR(16) NOT NULL,
            citizenid   VARCHAR(64) NOT NULL,
            emoji       VARCHAR(32) NOT NULL,
            created_at  BIGINT      NOT NULL,
            PRIMARY KEY (mid, citizenid, emoji),
            INDEX idx_phone_message_reactions_mid (mid)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
    ]])
    util.ensureColumns('phone_message_reactions', { created_at = 'created_at BIGINT NOT NULL DEFAULT 0' })

    local pk = MySQL.query.await([[
        SELECT COLUMN_NAME AS col FROM information_schema.KEY_COLUMN_USAGE
        WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'phone_message_reactions'
          AND CONSTRAINT_NAME = 'PRIMARY'
    ]]) or {}
    local hasEmojiInPk = false
    local hasMidInPk = false
    for _, r in ipairs(pk) do
        if r.col == 'emoji' then hasEmojiInPk = true end
        if r.col == 'mid' then hasMidInPk = true end
    end
    if #pk > 0 and hasMidInPk and not hasEmojiInPk then
        MySQL.query.await('ALTER TABLE phone_message_reactions DROP PRIMARY KEY, ADD PRIMARY KEY (mid, citizenid, emoji)')
    end

    MySQL.query.await([[
        CREATE TABLE IF NOT EXISTS phone_message_groups (
            id          VARCHAR(16) NOT NULL,
            name        VARCHAR(64) NOT NULL,
            avatar      VARCHAR(512) NULL,
            owner_cid   VARCHAR(64) NOT NULL,
            created_at  BIGINT      NOT NULL,
            PRIMARY KEY (id),
            INDEX idx_phone_message_groups_owner (owner_cid)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
    ]])

    MySQL.query.await([[
        CREATE TABLE IF NOT EXISTS phone_message_group_members (
            group_id    VARCHAR(16) NOT NULL,
            citizenid   VARCHAR(64) NOT NULL,
            number      VARCHAR(32) NOT NULL,
            name        VARCHAR(64) NOT NULL,
            PRIMARY KEY (group_id, citizenid),
            INDEX idx_pmgm_cid (citizenid)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
    ]])

    util.ensureColumns('phone_messages', {
        mid          = 'mid VARCHAR(16) NULL',
        conversation = "conversation VARCHAR(48) NOT NULL DEFAULT ''",
        sender       = "sender VARCHAR(32) NOT NULL DEFAULT ''",
        direction    = "direction VARCHAR(16) NOT NULL DEFAULT 'in'",
        kind         = "kind VARCHAR(16) NOT NULL DEFAULT 'text'",
        body         = 'body TEXT NULL',
        meta         = 'meta JSON NULL',
        is_read      = 'is_read TINYINT(1) NOT NULL DEFAULT 0',
        withheld     = 'withheld TINYINT(1) NOT NULL DEFAULT 0',
        created_at   = 'created_at BIGINT NOT NULL DEFAULT 0',
        seen_at      = 'seen_at BIGINT NULL',
    })
    util.ensureIndex('phone_messages', 'idx_phone_messages_mid', '(mid)')
    util.ensureIndex('phone_messages', 'idx_phone_messages_thread', '(citizenid, conversation, created_at)')
    migrations.apply('phone_messages')
    MySQL.query.await('UPDATE phone_messages SET mid = id WHERE mid IS NULL')

    util.ensureColumns('phone_message_groups', { avatar = 'avatar VARCHAR(512) NULL' })
    util.runOnce('messages_group_member_names', clearGroupMemberNames)

    MySQL.query.await([[
        CREATE TABLE IF NOT EXISTS phone_pending_messages (
            id          VARCHAR(16)  NOT NULL,
            mid         VARCHAR(16)  NOT NULL,
            number      VARCHAR(48)  NOT NULL,
            sender      VARCHAR(32)  NOT NULL,
            kind        VARCHAR(16)  NOT NULL DEFAULT 'text',
            body        TEXT         NULL,
            meta        JSON         NULL,
            created_at  BIGINT       NOT NULL,
            PRIMARY KEY (id),
            INDEX idx_phone_pending_messages_number (number, created_at)
        ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
    ]])

    -- Referential integrity, added on boot so existing installs migrate with no manual SQL.
    -- Each is a no-op once present; orphaned children are cleared first (they point at a
    -- parent that is already gone) and a type or collation mismatch is skipped, never fatal.
    util.ensureForeignKey('phone_message_group_members', 'group_id', 'phone_message_groups', 'id', 'fk_message_group_members_group')
end

---Lists a player's conversation keys, most-recently-active first, each with the newest message
---epoch. Withheld rows are excluded. Read-only.
---@param citizenid string
---@return { conversation: string, last_at: number }[]
function store.threadKeys(citizenid)
    return MySQL.query.await([[
        SELECT conversation, MAX(created_at) AS last_at
        FROM phone_messages
        WHERE citizenid = ? AND withheld = 0
        GROUP BY conversation
        ORDER BY last_at DESC
    ]], { citizenid }) or {}
end

---@type integer Ceiling on the thread list. A migrated mailbox runs to hundreds of threads and
---the list is ordered by recency, so anything past this is not reachable by scrolling to it.
local THREADS_CAP <const> = 200

---Every conversation's newest message plus its unread tally, in ONE query. The list view only
---renders a preview row and a badge per thread, and fetching a whole thread each just to show
---its last line meant a query per conversation (550 of them on a migrated mailbox) before the
---app could paint. Withheld rows are excluded. Read-only.
---@param citizenid string
---@return { conversation: string, id: string, mid: string, sender: string, direction: string, kind: string, body: string, meta: string, is_read: any, seen_at: number|nil, created_at: number, unread: number }[]
function store.threadPreviews(citizenid)
    return MySQL.query.await(([[
        SELECT m.conversation, m.id, m.mid, m.sender, m.direction, m.kind, m.body, m.meta,
               m.is_read, m.seen_at, m.created_at, u.unread
        FROM phone_messages m
        INNER JOIN (
            SELECT conversation,
                   MAX(created_at) AS last_at,
                   SUM(direction = 'incoming' AND is_read = 0) AS unread
            FROM phone_messages
            WHERE citizenid = ? AND withheld = 0
            GROUP BY conversation
        ) u ON u.conversation = m.conversation AND u.last_at = m.created_at
        WHERE m.citizenid = ? AND m.withheld = 0
        GROUP BY m.conversation
        ORDER BY m.created_at DESC
        LIMIT %d
    ]]):format(THREADS_CAP), { citizenid, citizenid }) or {}
end

---True when the player's mailbox already holds at least one copy in this thread. An index dive
---on idx_phone_messages_thread, so it is cheap enough to run before every 1:1 send. Read-only.
---@param citizenid string
---@param conversation string
---@return boolean
function store.threadExists(citizenid, conversation)
    local row = MySQL.single.await(
        'SELECT 1 AS hit FROM phone_messages WHERE citizenid = ? AND conversation = ? LIMIT 1',
        { citizenid, conversation }
    )
    return row ~= nil
end

---How many distinct threads the player's mailbox holds. Read-only.
---@param citizenid string
---@return number
function store.conversationCount(citizenid)
    local n = MySQL.scalar.await(
        'SELECT COUNT(DISTINCT conversation) FROM phone_messages WHERE citizenid = ?',
        { citizenid }
    )
    return tonumber(n) or 0
end

---Reads the newest `limit` messages in one thread, returned oldest-first. The cap is a
---validated integer interpolated into the query. Read-only.
---@param citizenid string
---@param conversation string
---@param limit number
---@return table[]
function store.threadMessages(citizenid, conversation, limit)
    local n = math.floor(tonumber(limit) or 200)
    if n < 1 then n = 1 end
    local rows = MySQL.query.await(([[
        SELECT id, mid, sender, direction, kind, body, meta, is_read, seen_at, created_at
        FROM phone_messages
        WHERE citizenid = ? AND conversation = ? AND withheld = 0
        ORDER BY created_at DESC
        LIMIT %d
    ]]):format(n), { citizenid, conversation }) or {}

    local out, len = {}, #rows
    for i = len, 1, -1 do out[len - i + 1] = rows[i] end
    return out
end

---Inserts one mailbox copy of a message; meta is JSON-encoded here.
---@param id string unique id for this mailbox copy
---@param mid string shared logical message id (same across every copy of one send)
---@param citizenid string mailbox owner
---@param conversation string thread key (peer number, or 'g-'..groupId)
---@param sender string sender's number digits
---@param direction 'incoming'|'outgoing'
---@param kind string
---@param body string|nil
---@param meta table|nil
---@param isRead boolean
---@param createdAt number unix epoch
---@param withheld boolean|nil true = held back (recipient is in airplane mode)
---@return boolean
function store.insertMessage(id, mid, citizenid, conversation, sender, direction, kind, body, meta, isRead, createdAt, withheld)
    local affected = MySQL.insert.await([[
        INSERT INTO phone_messages
            (id, mid, citizenid, conversation, sender, direction, kind, body, meta, is_read, withheld, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
    ]], {
        id, mid, citizenid, conversation, sender, direction, kind,
        body, encodeJson(meta), isRead and 1 or 0, withheld and 1 or 0, createdAt,
    })
    return affected ~= nil
end

---Inserts one mailbox copy per row in a single statement: a group text to N members is one
---round trip instead of N. Each row carries the same fields insertMessage takes, by name.
---@param rows { id: string, mid: string, citizenid: string, conversation: string, sender: string, direction: string, kind: string, body: string|nil, meta: table|nil, isRead: boolean, createdAt: number, withheld: boolean|nil }[]
function store.insertMessages(rows)
    if #rows == 0 then return end
    local marks, params = {}, {}
    for i = 1, #rows do
        local r = rows[i]
        marks[i] = '(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)'
        local n = #params
        params[n + 1]  = r.id
        params[n + 2]  = r.mid
        params[n + 3]  = r.citizenid
        params[n + 4]  = r.conversation
        params[n + 5]  = r.sender
        params[n + 6]  = r.direction
        params[n + 7]  = r.kind
        params[n + 8]  = r.body
        params[n + 9]  = encodeJson(r.meta)
        params[n + 10] = r.isRead and 1 or 0
        params[n + 11] = r.withheld and 1 or 0
        params[n + 12] = r.createdAt
    end
    MySQL.insert.await(
        'INSERT INTO phone_messages (id, mid, citizenid, conversation, sender, direction, kind, body, meta, is_read, withheld, created_at) VALUES '
        .. table.concat(marks, ', '),
        params)
end

---Rows in a thread, off the thread index. What decides whether a prune is due at all.
---@param citizenid string
---@param conversation string
---@return integer
function store.threadCount(citizenid, conversation)
    return tonumber(MySQL.scalar.await(
        'SELECT COUNT(*) FROM phone_messages WHERE citizenid = ? AND conversation = ?',
        { citizenid, conversation })) or 0
end

---Prunes a thread down to its newest `keep` rows. The LIMIT is a validated integer
---interpolated into the query. Scoped to the owner's mailbox.
---@param citizenid string
---@param conversation string
---@param keep number
function store.pruneThread(citizenid, conversation, keep)
    local n = math.floor(tonumber(keep) or 200)
    if n < 1 then n = 1 end
    MySQL.update.await(([[
        DELETE FROM phone_messages
        WHERE citizenid = ? AND conversation = ?
          AND id NOT IN (
              SELECT id FROM (
                  SELECT id FROM phone_messages
                  WHERE citizenid = ? AND conversation = ?
                  ORDER BY created_at DESC
                  LIMIT %d
              ) AS keep_rows
          )
    ]]):format(n), { citizenid, conversation, citizenid, conversation })
end

---Marks every inbound message in a thread as read, scoped to its owner.
---@param citizenid string
---@param conversation string
function store.markThreadRead(citizenid, conversation)
    MySQL.update.await([[
        UPDATE phone_messages
        SET is_read = 1
        WHERE citizenid = ? AND conversation = ? AND direction = 'incoming' AND is_read = 0
    ]], { citizenid, conversation })
end

---Stamps a sender's own outgoing copies of one thread with the moment the peer read them, so
---their thread can swap the Delivered caption for a Read one. Only rows carrying no stamp yet
---are touched, so the first read is the one that sticks and a repeat call costs nothing.
---@param senderCid string the sender's mailbox, whose outgoing copies get stamped
---@param conversation string the sender's thread key, i.e. the reader's number
---@param seenAt number unix epoch
---@return integer stamped row count
function store.markOutgoingSeen(senderCid, conversation, seenAt)
    local affected = MySQL.update.await([[
        UPDATE phone_messages
        SET seen_at = ?
        WHERE citizenid = ? AND conversation = ? AND direction = 'outgoing' AND seen_at IS NULL
    ]], { seenAt, senderCid, conversation })
    return tonumber(affected) or 0
end

---Counts unread inbound messages across every thread an owner has, excluding withheld rows.
---Read-only.
---@param citizenid string
---@return number
function store.unreadCount(citizenid)
    local row = MySQL.single.await([[
        SELECT COUNT(*) AS n FROM phone_messages
        WHERE citizenid = ? AND direction = 'incoming' AND is_read = 0 AND withheld = 0
    ]], { citizenid })
    return row and tonumber(row.n) or 0
end

---Conversations holding withheld (airplane-mode) messages for an owner. Read-only.
---@param citizenid string
---@return { conversation: string }[]
function store.withheldConversations(citizenid)
    return MySQL.query.await([[
        SELECT DISTINCT conversation FROM phone_messages
        WHERE citizenid = ? AND withheld = 1
    ]], { citizenid }) or {}
end

---Releases every withheld message for an owner. Idempotent.
---@param citizenid string
function store.releaseWithheld(citizenid)
    MySQL.update.await(
        'UPDATE phone_messages SET withheld = 0 WHERE citizenid = ? AND withheld = 1',
        { citizenid }
    )
end

---Queues a message for a registered number that is currently out of service (unique phones:
---its SIM is in no phone). Delivered by deliverPending when the number attaches again.
---@param id string
---@param mid string shared logical message id
---@param number string target number digits
---@param sender string sender's number digits
---@param kind string
---@param body string|nil
---@param meta table|nil
---@param createdAt number unix epoch
function store.queuePending(id, mid, number, sender, kind, body, meta, createdAt)
    MySQL.insert.await([[
        INSERT INTO phone_pending_messages (id, mid, number, sender, kind, body, meta, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
    ]], { id, mid, number, sender, kind, body, encodeJson(meta), createdAt })
end

---How many messages are queued for a number. Read-only.
---@param number string target number digits
---@return number
function store.pendingCount(number)
    local row = MySQL.single.await(
        'SELECT COUNT(*) AS n FROM phone_pending_messages WHERE number = ?', { number })
    return row and tonumber(row.n) or 0
end

---Numbers whose queue is being drained right now.
local drainingPending = {}

---Drains the queue for a number: returns its rows oldest-first and deletes them in one step,
---so a second concurrent drain gets nothing.
---@param number string target number digits
---@return { id: string, mid: string, sender: string, kind: string, body: string|nil, meta: string|nil, created_at: number }[]
function store.takePending(number)
    -- The select and the delete are two awaits, so two overlapping drains (a SIM inserted while
    -- the load drain runs) both read the same rows and delivered each message twice. One drain
    -- per number at a time; the overlapping one gets nothing and the first delivers it all.
    if not number or drainingPending[number] then return {} end
    drainingPending[number] = true
    local ok, rows = pcall(function()
        local found = MySQL.query.await([[
            SELECT id, mid, sender, kind, body, meta, created_at
            FROM phone_pending_messages
            WHERE number = ?
            ORDER BY created_at ASC
            LIMIT 500
        ]], { number }) or {}
        if #found > 0 then
            local ids = {}
            for i = 1, #found do ids[i] = found[i].id end
            local placeholders = ('?,'):rep(#ids):sub(1, -2)
            MySQL.update.await(
                'DELETE FROM phone_pending_messages WHERE id IN (' .. placeholders .. ')', ids)
        end
        return found
    end)
    drainingPending[number] = nil
    if not ok then
        print(('[sd-phone] pending messages drain failed: %s'):format(tostring(rows)))
        return {}
    end
    return rows
end

---Deletes queued messages older than `maxAgeSeconds`; the carrier eventually gives up. Run at boot.
---@param maxAgeSeconds number
function store.prunePending(maxAgeSeconds)
    MySQL.update.await(
        'DELETE FROM phone_pending_messages WHERE created_at < ?',
        { os.time() - math.floor(tonumber(maxAgeSeconds) or 0) }
    )
end

---Deletes a player's copy of an entire thread; other participants' copies stay put.
---@param citizenid string
---@param conversation string
function store.deleteThread(citizenid, conversation)
    MySQL.update.await(
        'DELETE FROM phone_messages WHERE citizenid = ? AND conversation = ?',
        { citizenid, conversation }
    )
end

---Inserts a new group thread. Returns false on failure.
---@param id string
---@param name string
---@param ownerCid string
---@param createdAt number
---@return boolean
function store.createGroup(id, name, ownerCid, createdAt)
    local affected = MySQL.insert.await(
        'INSERT INTO phone_message_groups (id, name, owner_cid, created_at) VALUES (?, ?, ?, ?)',
        { id, name, ownerCid, createdAt }
    )
    return affected ~= nil
end

---Read a single group row, or nil. Read-only.
---@param groupId string
---@return { id: string, name: string, avatar: string|nil, owner_cid: string }|nil
function store.getGroup(groupId)
    if not groupId or groupId == '' then return nil end
    return MySQL.single.await(
        'SELECT id, name, avatar, owner_cid FROM phone_message_groups WHERE id = ?',
        { groupId }
    )
end

---Updates a group's name and picture.
---@param groupId string
---@param name string
---@param avatar string|nil
function store.updateGroup(groupId, name, avatar)
    MySQL.update.await(
        'UPDATE phone_message_groups SET name = ?, avatar = ? WHERE id = ?',
        { name, avatar, groupId }
    )
end

---Add a member to a group. Idempotent - re-adding the same citizen just refreshes their cached
---number / name.
---@param groupId string
---@param citizenid string
---@param number string
---@param name string
function store.addGroupMember(groupId, citizenid, number, name)
    MySQL.update.await([[
        INSERT INTO phone_message_group_members (group_id, citizenid, number, name)
        VALUES (?, ?, ?, ?)
        ON DUPLICATE KEY UPDATE number = VALUES(number), name = VALUES(name)
    ]], { groupId, citizenid, number, name })
end

---Every member of a group. Read-only.
---@param groupId string
---@return { citizenid: string, number: string, name: string }[]
function store.groupMembers(groupId)
    return MySQL.query.await(
        'SELECT citizenid, number, name FROM phone_message_group_members WHERE group_id = ?',
        { groupId }
    ) or {}
end

---True iff the citizen is a member of the group. Read-only.
---@param groupId string
---@param citizenid string
---@return boolean
function store.isGroupMember(groupId, citizenid)
    local row = MySQL.single.await(
        'SELECT 1 AS hit FROM phone_message_group_members WHERE group_id = ? AND citizenid = ? LIMIT 1',
        { groupId, citizenid }
    )
    return row ~= nil
end

---Group ids the player belongs to, paired with the group name. Read-only.
---@param citizenid string
---@return { id: string, name: string }[]
function store.groupsForMember(citizenid)
    return MySQL.query.await([[
        SELECT g.id, g.name
        FROM phone_message_groups g
        INNER JOIN phone_message_group_members m ON m.group_id = g.id
        WHERE m.citizenid = ?
        ORDER BY g.created_at DESC
    ]], { citizenid }) or {}
end

---Removes a member from a group. No-op when they're not a member.
---@param groupId string
---@param citizenid string
function store.removeGroupMember(groupId, citizenid)
    MySQL.update.await(
        'DELETE FROM phone_message_group_members WHERE group_id = ? AND citizenid = ?',
        { groupId, citizenid }
    )
end

---Live member count for a group. Read-only.
---@param groupId string
---@return number
function store.groupMemberCount(groupId)
    local row = MySQL.single.await(
        'SELECT COUNT(*) AS n FROM phone_message_group_members WHERE group_id = ?',
        { groupId }
    )
    return row and tonumber(row.n) or 0
end

---Hard-deletes an empty group and any stray rows tied to it.
---@param groupId string
function store.deleteGroup(groupId)
    MySQL.update.await('DELETE FROM phone_message_group_members WHERE group_id = ?', { groupId })
    MySQL.update.await('DELETE FROM phone_message_groups WHERE id = ?', { groupId })
end

---Resolves a caller's mailbox copy to its shared logical id, verifying the row is theirs.
---Returns nil if the message isn't in the caller's mailbox. Read-only.
---@param id string the caller's copy id
---@param citizenid string
---@return string|nil
function store.midForCopy(id, citizenid)
    return MySQL.scalar.await(
        'SELECT mid FROM phone_messages WHERE id = ? AND citizenid = ? LIMIT 1',
        { id, citizenid }
    )
end

---Toggles a player's reaction for one emoji on a message: an existing reaction is removed,
---otherwise it's added. Returns true if it was added.
---@param mid string
---@param citizenid string
---@param emoji string
---@param createdAt number
---@return boolean added
function store.toggleReaction(mid, citizenid, emoji, createdAt)
    local exists = MySQL.scalar.await(
        'SELECT 1 FROM phone_message_reactions WHERE mid = ? AND citizenid = ? AND emoji = ? LIMIT 1',
        { mid, citizenid, emoji }
    ) ~= nil
    if exists then
        MySQL.query.await(
            'DELETE FROM phone_message_reactions WHERE mid = ? AND citizenid = ? AND emoji = ?',
            { mid, citizenid, emoji }
        )
        return false
    end
    MySQL.query.await(
        'INSERT IGNORE INTO phone_message_reactions (mid, citizenid, emoji, created_at) VALUES (?, ?, ?, ?)',
        { mid, citizenid, emoji, createdAt }
    )
    return true
end

---Every reaction on one message, oldest first. Read-only.
---@param mid string
---@return { citizenid: string, emoji: string }[]
function store.reactionsFor(mid)
    return MySQL.query.await(
        'SELECT citizenid, emoji FROM phone_message_reactions WHERE mid = ? ORDER BY created_at ASC',
        { mid }
    ) or {}
end

---Reactions for many messages at once, as { [mid] = { {citizenid, emoji}, ... } } ordered
---oldest-first. Nil/empty mids are skipped. Read-only.
---@param mids string[]
---@return table<string, { citizenid: string, emoji: string }[]>
function store.reactionsForMids(mids)
    local out = {}
    local list, ph = {}, {}
    for i = 1, #mids do
        local m = mids[i]
        if m and m ~= '' then list[#list + 1] = m; ph[#ph + 1] = '?' end
    end
    if #list == 0 then return out end
    local rows = MySQL.query.await(
        ('SELECT mid, citizenid, emoji FROM phone_message_reactions WHERE mid IN (%s) ORDER BY created_at ASC')
            :format(table.concat(ph, ',')),
        list
    ) or {}
    for _, r in ipairs(rows) do
        local bucket = out[r.mid]
        if not bucket then bucket = {}; out[r.mid] = bucket end
        bucket[#bucket + 1] = { citizenid = r.citizenid, emoji = r.emoji }
    end
    return out
end

---Reads one message's raw meta column (JSON string or table). Read-only.
---@param id string
---@return any
function store.messageMeta(id)
    return MySQL.scalar.await('SELECT meta FROM phone_messages WHERE id = ? LIMIT 1', { id })
end

---Finds the newest still-pending request card of `kind` in one mailbox thread, scanning the
---newest five candidates. Scoped to the owner's mailbox. Read-only.
---@param citizenid string
---@param conversation string
---@param kind string
---@return string|nil copy id
function store.latestPendingRequest(citizenid, conversation, kind)
    local rows = MySQL.query.await([[
        SELECT id, meta FROM phone_messages
        WHERE citizenid = ? AND conversation = ? AND kind = ?
        ORDER BY created_at DESC
        LIMIT 5
    ]], { citizenid, conversation, kind }) or {}
    for _, r in ipairs(rows) do
        local meta = decodeJson(r.meta)
        if meta.requestStatus == nil or meta.requestStatus == 'pending' then return r.id end
    end
    return nil
end

---Overwrites one message's meta blob.
---@param id string
---@param meta table|nil
function store.updateMeta(id, meta)
    MySQL.update.await('UPDATE phone_messages SET meta = ? WHERE id = ?', { encodeJson(meta), id })
end

---Every mailbox copy of a logical message. Read-only.
---@param mid string
---@return { id: string, citizenid: string, conversation: string }[]
function store.siblingCopies(mid)
    return MySQL.query.await(
        'SELECT id, citizenid, conversation FROM phone_messages WHERE mid = ?',
        { mid }
    ) or {}
end

---The newest text message matching `q` in each of a player's threads, newest thread first.
---Withheld copies are excluded, as in the thread list. Read-only.
---@param citizenid string
---@param q string
---@param limit integer
---@return { conversation: string, body: string, created_at: number }[]
function store.search(citizenid, q, limit)
    local like = '%' .. util.escapeLike(q) .. '%'
    return MySQL.query.await(([[
        SELECT m.conversation, m.body, m.created_at
        FROM phone_messages m
        INNER JOIN (
            SELECT conversation, MAX(created_at) AS hit_at
            FROM phone_messages
            WHERE citizenid = ? AND withheld = 0 AND kind = 'text' AND body LIKE ? ESCAPE '\\'
            GROUP BY conversation
        ) h ON h.conversation = m.conversation AND h.hit_at = m.created_at
        WHERE m.citizenid = ? AND m.withheld = 0 AND m.kind = 'text' AND m.body LIKE ? ESCAPE '\\'
        GROUP BY m.conversation
        ORDER BY m.created_at DESC
        LIMIT %d
    ]]):format(limit), { citizenid, like, citizenid, like }) or {}
end

return store
