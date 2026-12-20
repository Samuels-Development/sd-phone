---@type table sd-phone config root (configs/config.lua).
local config      = require 'configs.config'
---@type table Accounts persistence layer (server.accounts.store): account/session/vault CRUD + hashing.
local store       = require 'server.accounts.store'
---@type table Reset-code delivery (server.accounts.delivery): targeted in-game mail/SMS sends.
local delivery    = require 'server.accounts.delivery'
---@type table Mail persistence layer (server.mail.store): account lookups + legacy credential sync.
local mailStore   = require 'server.mail.store'
---@type table Birdy persistence layer (server.birdy.store): legacy password hasher for migrated rows.
local birdyStore  = require 'server.birdy.store'
---@type table Settings persistence layer (server.settings.store): citizenid -> phone-number lookups.
local settings    = require 'server.settings.store'
---@type table Player bridge (bridge.server.player): citizenid resolution from a server id.
local player      = require 'bridge.server.player'

---@type string Mail app domain (config.Mail.Domain), appended to bare mail usernames.
local MAIL_DOMAIN = config.Mail.Domain

---@type table Actions module; the table returned at end of file.
local actions     = {}

local util = require 'server.util'
---@type table Node crypto bridge (server.crypto): CSPRNG draws.
local crypto = require 'server.crypto'
local ok, fail, digits, trim = util.ok, util.fail, util.digits, util.trim


-- App whitelists; every handler resolves its payload `app` against one of these.
---@type table<string, boolean> Apps served by the generic register/login/logout/me callbacks.
local DIRECT_APPS    = { photogram = true, cherry = true, vibez = true, ryde = true }
---@type table<string, boolean> Apps offering the in-app account switcher. Squawk owns its own
---register/login because it writes a profile row beside the account, so adding it to DIRECT_APPS
---would let the generic register mint an account with no profile; switching only moves a session.
local SWITCH_APPS    = { photogram = true, cherry = true, vibez = true, ryde = true, birdy = true }
---@type table<string, boolean> Every account app the engine knows (reset + vault callbacks).
local ALL_APPS       = { photogram = true, cherry = true, vibez = true, birdy = true, mail = true, ryde = true }

---@type table<string, fun(password: string): string> Legacy per-app password hashers for migrated rows.
local LEGACY_HASHERS = {
    birdy = birdyStore.hashPassword,
    mail  = mailStore.hashPassword,
}

-- Password-guessing budget. The caller's own bucket stops one character hammering; the
-- per-account bucket is what stops a crowd of alts splitting the work, so it sits well above
-- what one caller can spend and only a coordinated flood can fill it.
---@type integer Guess window in milliseconds.
local GUESS_WINDOW   = 300000
---@type integer Minimum gap between password checks, per caller and per account (ms).
local GUESS_GAP      = 1000
---@type integer Sign-in attempts allowed per caller per window, shared by every sign-in form.
local LOGIN_MAX      = 15
---@type integer Password changes allowed per caller per window.
local CHANGE_MAX     = 10
---@type integer Password checks allowed against one account per window, from everyone.
local TARGET_MAX     = 30

---True when the caller holds the account. Mail keys ownership by mailbox address, every other
---app by session.
---@param app string account app key
---@param cid string framework per-character id
---@param acc table resolved account row
---@return boolean owns
local function ownsAccount(app, cid, acc)
    if app == 'mail' then
        local want  = tostring(acc.username or ''):lower()
        local boxes = mailStore.listEmailsForCitizen(cid) or {}
        for i = 1, #boxes do
            if tostring(boxes[i]):lower() == want then return true end
        end
        return false
    end
    local held = store.listSessionAccounts(app, cid) or {}
    for i = 1, #held do
        if held[i].id == acc.id then return true end
    end
    return false
end



---Spends one password check from the caller's budget for `scope`. Every check costs an scrypt
---on the server, so this runs before the account lookup and a refused call never reaches the
---hash. The sign-in forms of every app pass 'accounts:login', so a caller cannot collect a fresh
---budget per app.
---@param cid string caller citizenid
---@param scope string caller budget key, e.g. 'accounts:login'
---@param max? integer checks allowed per window, LOGIN_MAX when omitted
---@return boolean allowed
function actions.allowGuess(cid, scope, max)
    return util.cooldown(cid, scope, GUESS_GAP)
        and util.rateLimit(cid, scope, GUESS_WINDOW, max or LOGIN_MAX)
end

---Spends one password check from the budget of the account being checked, shared by everyone
---who tries it. Runs after the lookup and before the hash, so alts splitting a guessing run
---between them still meet one ceiling per account.
---@param app string account app key
---@param username string account username (a mailbox address for Mail)
---@return boolean allowed
function actions.allowGuessOn(app, username)
    local key = 'account\0' .. tostring(app) .. '\0' .. tostring(username or ''):lower()
    return util.cooldown(key, 'accounts:guess', GUESS_GAP)
        and util.rateLimit(key, 'accounts:guess', GUESS_WINDOW, TARGET_MAX)
end

---@type integer Longest password any creation path accepts.
local MAX_PASSWORD_LEN = math.max(64, config.Birdy.MaxPasswordLength or 0, config.Mail.MaxPasswordLength or 0)

---Checks a plaintext password against an account's stored hash, trying the app's legacy hasher on
---a miss. Any match held in an older format is written back as a current hash on the way out.
---@param account table account row (store shape, passwordHash included)
---@param plain any client-supplied plaintext password
---@return boolean verified
function actions.verifyPassword(account, plain)
    if type(plain) ~= 'string' or plain == '' or #plain > MAX_PASSWORD_LEN then return false end
    if store.verifyPassword(plain, account.passwordHash) then
        if store.needsRehash(account.passwordHash) then
            store.setPassword(account.id, store.hashPassword(plain))
        end
        return true
    end
    local legacy = LEGACY_HASHERS[account.app]
    if legacy and legacy(plain) == account.passwordHash then
        store.setPassword(account.id, store.hashPassword(plain))
        return true
    end
    return false
end

---Validates and normalises a username: mail accounts use the email address capped at 64, every
---other app is a plain handle capped at 30 with a character whitelist.
---@param app string account app key
---@param raw any client-supplied username
---@return string|nil username
---@return table? refusal keyed refusal envelope when username is nil
local function validUsername(app, raw)
    local u = trim(raw):lower()
    if app == 'mail' then
        if #u < 5 or #u > 64 or u:find('%s') or not u:find('@', 1, true) then
            return nil, fail('accounts.emailAddressLooksInvalid', 'That email address looks invalid')
        end
        return u, nil
    end
    if #u < 3 then return nil, fail('accounts.usernameNeedsLeast3Characters', 'Username needs at least 3 characters') end
    if #u > 30 then
        return nil, fail('accounts.usernameMust30CharactersFewer', 'Username must be 30 characters or fewer')
    end
    if not u:match('^[%w_%.]+$') then return nil, fail('accounts.lettersNumbersOnly', 'Letters, numbers, _ and . only') end
    return u, nil
end

---Validates a password: 6-64 characters, strings only.
---@param raw any client-supplied password
---@return string|nil password
---@return table? refusal keyed refusal envelope when password is nil
local function validPassword(raw)
    if type(raw) ~= 'string' or #raw < 6 then
        return nil, fail('accounts.passwordMustLeast6Characters', 'Password must be at least 6 characters')
    end
    if #raw > 64 then
        return nil, fail('accounts.passwordMust64CharactersFewer', 'Password must be 64 characters or fewer')
    end
    return raw, nil
end

---Validates an optional recovery email: nil when blank, otherwise it must resolve to an existing
---Mail-app account (a bare username gets the mail domain appended).
---@param raw any client-supplied email
---@return string|nil email
---@return table? refusal keyed refusal envelope when the address was given but is unknown
local function validEmail(raw)
    local e = trim(raw):lower()
    if e == '' then return nil, nil end
    if not e:find('@', 1, true) then e = e .. '@' .. MAIL_DOMAIN end
    if not mailStore.getAccount(e) then
        return nil, fail('accounts.noMailAccountAddressExists', 'No Mail account with that address exists')
    end
    return e, nil
end

---@type table Accounts limits (configs/accounts.lua).
local ACCT_CFG = config.Accounts or {}

---How many accounts one character may create in an app; 0 means unlimited.
---@param app string account app key
---@return integer limit
local function accountLimit(app)
    local per = type(ACCT_CFG.PerApp) == 'table' and ACCT_CFG.PerApp[app] or nil
    local n = tonumber(per) or tonumber(ACCT_CFG.MaxPerApp) or 1
    return n < 0 and 0 or math.floor(n)
end

---@type fun(app: string): integer Public alias, so an app that owns its own registration (Mail)
---caps itself from configs/accounts.lua instead of carrying a second number of its own.
actions.accountLimit = accountLimit

---The refusal to hand back when `cid` has already created as many accounts in `app` as the
---config allows; nil while there is room. 0 configured means unlimited.
---@param app string account app key
---@param count integer accounts this character has created in the app
---@return table|nil refusal keyed refusal envelope, nil while there is room
function actions.accountCapMessage(app, count)
    local limit = accountLimit(app)
    if limit <= 0 or count < limit then return nil end
    if limit == 1 then
        return fail('accounts.alreadyHaveAccountApp', 'You already have an account for this app')
    end
    return fail('accounts.haveAtMostAccountsApp', 'You can have at most {n} accounts for this app', { n = limit })
end

---Validates an optional recovery phone: nil when blank, otherwise 7-15 digits.
---@param raw any client-supplied phone number
---@return string|nil phone
---@return table? refusal keyed refusal envelope when the number was given but is unusable
local function validPhone(raw)
    local p = digits(raw)
    if p == '' then return nil, nil end
    if #p < 7 or #p > 15 then return nil, fail('accounts.phoneNumberLooksInvalid', 'That phone number looks invalid') end
    return p, nil
end

---Creates an account for an already-whitelisted app: validates username/password, optional
---recovery contacts (at least one required, each unique per app), and display name. Pass the
---caller's citizenid so a recovery number they do not own is refused; every client-reachable
---path has one, and the guard lives here rather than in a caller so no route can skip it.
---@param app string account app key (already validated)
---@param payload table|nil client-supplied { username, password, name?, email?, phone? }
---@param cid string|nil caller citizenid; when given, the recovery phone must be theirs
---@return table envelope on success data = { account }
function actions.createAccount(app, payload, cid)
    payload = payload or {}
    local username, ur = validUsername(app, payload.username); if not username then return ur end
    local password, pr = validPassword(payload.password); if not password then return pr end
    local email, er = validEmail(payload.email); if er then return er end
    local phone, hr = validPhone(payload.phone); if hr then return hr end

    -- Recovery codes go to this number, so one the caller does not own is useless to them and
    -- lets a character sidestep the per-app contact-uniqueness cap below.
    if phone and cid then
        local mine = digits(settings.getPhoneNumber(cid))
        if mine ~= '' and phone ~= mine then
            return fail('accounts.useOwnPhoneNumberSo', 'Use your own phone number so you can recover the account')
        end
    end
    if not email and not phone then
        return fail('accounts.addEmailPhoneNumberSo', 'Add an email or phone number so you can recover the account')
    end
    local displayName = trim(payload.name)
    if displayName == '' then displayName = username end
    if #displayName > 50 then return fail('accounts.nameMust50CharactersFewer', 'Name must be 50 characters or fewer') end

    if store.getAccount(app, username) then return fail('accounts.usernameTaken', 'That username is taken') end

    -- Accounts may share a recovery email and number; what caps a character is how many they
    -- have created here. Usernames stay unique per app, so the accounts remain distinguishable.
    if cid then
        local capped = actions.accountCapMessage(app, store.countAccountsFor(app, cid))
        if capped then return capped end
    end

    local id = store.insertAccount(app, username, displayName, store.hashPassword(password), email, phone, cid)
    if not id then return fail('accounts.failedCreateAccount', 'Failed to create the account') end
    return ok({ account = store.getAccountById(id) })
end

---Returns the account shape handed back to a client: identity + recovery contacts, never the
---password hash.
---@param a table account row
---@return table public fields { username, name, email, phone }
local function publicAccount(a)
    return { username = a.username, name = a.displayName, email = a.email, phone = a.phone }
end

---Registers a new account for one of the direct apps and signs the caller into it, with the
---session keyed to the citizenid resolved from `source`.
---@param source number player server id
---@param payload table|nil client-supplied registration fields (see createAccount)
---@return table envelope on success data = { me }
function actions.register(source, payload)
    payload = payload or {}
    local app = payload.app
    if not DIRECT_APPS[app] then return fail('accounts.unknownApp', 'Unknown app') end
    local cid = player.getIdentifier(source); if not cid then return fail('accounts.playerNotFound', 'Player not found') end
    if not util.cooldown(cid, 'accounts:register', 1500) then return fail('accounts.slowDown', 'Slow down') end
    -- Failed attempts count too, and a player setting up all four apps hits several of them
    -- ('username taken', weak password), so the budget has to clear a whole first-session setup.
    if not util.rateLimit(cid, 'accounts:register', 600000, 30) then
        return fail('accounts.tooManySignUpAttempts', 'Too many sign-up attempts. Try again shortly')
    end

    local res = actions.createAccount(app, payload, cid)
    if not res.success then return res end
    store.setSession(app, cid, res.data.account.id)
    return ok({ me = publicAccount(res.data.account) })
end

---Signs the caller into an existing account, trying the identity as a username first, then as
---the linked recovery email; failure returns a uniform 'Wrong username or password'.
---@param source number player server id
---@param payload table|nil client-supplied { app, username, password }
---@return table envelope on success data = { me }
function actions.login(source, payload)
    payload = payload or {}
    local app = payload.app
    if not DIRECT_APPS[app] then return fail('accounts.unknownApp', 'Unknown app') end
    local cid = player.getIdentifier(source); if not cid then return fail('accounts.playerNotFound', 'Player not found') end

    if not actions.allowGuess(cid, 'accounts:login') then
        return fail('accounts.tooManySignAttemptsTry', 'Too many sign-in attempts. Try again shortly')
    end

    local raw = trim(payload.username):lower()
    if raw == '' then return fail('accounts.wrongUsernamePassword', 'Wrong username or password') end

    local acc = store.getAccount(app, raw)
    if not acc then
        local e = raw
        if not e:find('@', 1, true) then e = e .. '@' .. MAIL_DOMAIN end
        local matches = store.findAccountsByContact(app, e, nil)
        if #matches == 1 then acc = matches[1] end
    end
    if acc and not actions.allowGuessOn(app, acc.username) then
        return fail('accounts.tooManySignAttemptsTry', 'Too many sign-in attempts. Try again shortly')
    end
    if not acc or not actions.verifyPassword(acc, payload.password) then
        return fail('accounts.wrongUsernamePassword', 'Wrong username or password')
    end
    store.setSession(app, cid, acc.id)
    return ok({ me = publicAccount(acc) })
end

---Signs the caller out of an app, clearing only their own session.
---@param source number player server id
---@param payload table|nil client-supplied { app }
---@return table envelope
function actions.logout(source, payload)
    local app = payload and payload.app
    -- SWITCH_APPS rather than DIRECT_APPS: Squawk registers itself, but it still needs a plain
    -- logout, or the switcher is its only way out of an account.
    if not SWITCH_APPS[app] then return fail('accounts.unknownApp', 'Unknown app') end
    local cid = player.getIdentifier(source)
    if not cid then return ok({ switchedTo = nil }) end

    -- Ends this account's session only. Any other account the player is signed into stays that
    -- way, and the next most recently used one becomes active, so they land on it rather than
    -- at the sign-in screen.
    local current = store.getSessionAccount(app, cid)
    if not current then return ok({ switchedTo = nil }) end
    store.clearAccountSession(app, cid, current.id)

    local nextAccount = store.getSessionAccount(app, cid)
    return ok({ switchedTo = nextAccount and nextAccount.username or nil, me = nextAccount and publicAccount(nextAccount) or nil })
end

---Signs `cid` out of every account in one app, or out of every account app at once when `app` is
---nil. Ends sessions only: vault entries are left alone, so Settings > Passwords still offers a
---one-tap way back in.
---@param cid string framework per-character id
---@param app? string account app key; nil clears every app the engine knows
---@return integer signedOut accounts the caller was signed out of
function actions.signOutEverywhere(cid, app)
    local signedOut = 0

    -- Mail predates the engine and keeps its sessions in its own table, so it is never covered by
    -- the shared session clears below.
    if app == nil or app == 'mail' then
        for _, email in ipairs(mailStore.listEmailsForCitizen(cid)) do
            if mailStore.removeSession(email, cid) then signedOut = signedOut + 1 end
        end
    end

    if app == nil then
        signedOut = signedOut + store.clearAllSessions(cid)
    elseif app ~= 'mail' then
        signedOut = signedOut + store.clearSession(app, cid)
    end

    return signedOut
end

---How many accounts the caller has in `app` against the configured cap, plus the refusal to show
---when they are at it. Read-only; the create paths enforce the same cap themselves.
---@param source number player server id
---@param payload table|nil client-supplied { app }
---@return table envelope on success data = { limit, count, canCreate, message?, messageKey?, messageVars? }
function actions.capacity(source, payload)
    local app = payload and payload.app
    if not ALL_APPS[app] then return fail('accounts.unknownApp', 'Unknown app') end
    local cid = player.getIdentifier(source); if not cid then return fail('accounts.playerNotFound', 'Player not found') end

    -- Mail predates the engine, so its mailboxes are counted off its own created_by_cid rather
    -- than the engine's account table, exactly as its own create path does.
    local key = tostring(app)
    local count = key == 'mail'
        and mailStore.countAccountsCreatedBy(cid)
        or store.countAccountsFor(key, cid)

    local capped = actions.accountCapMessage(key, count)
    return ok({
        limit       = accountLimit(key),
        count       = count,
        canCreate   = capped == nil,
        message     = capped and capped.message or nil,
        messageKey  = capped and capped.messageKey or nil,
        messageVars = capped and capped.messageVars or nil,
    })
end

---Signs the caller out of one app's accounts, or out of every account app when no app is given.
---@param source number player server id
---@param payload table|nil client-supplied { app? }
---@return table envelope on success data = { signedOut }
function actions.signOutAll(source, payload)
    payload = type(payload) == 'table' and payload or {}
    local app = payload.app
    if app ~= nil and not ALL_APPS[app] then return fail('accounts.unknownApp', 'Unknown app') end
    local cid = player.getIdentifier(source); if not cid then return fail('accounts.playerNotFound', 'Player not found') end
    if not util.cooldown(cid, 'accounts:signOutAll', 1000) then return fail('accounts.slowDown', 'Slow down') end

    return ok({ signedOut = actions.signOutEverywhere(cid, app) })
end

---The caller's saved logins for one app, as switch targets: username, display name, profile
---picture, and which one is signed in. Passwords never leave the server.
---@param source number player server id
---@param payload table|nil client-supplied { app }
---@return table envelope on success data = { accounts, active }
function actions.switchable(source, payload)
    local app = payload and payload.app
    if not SWITCH_APPS[app] then return fail('accounts.unknownApp', 'Unknown app') end
    local cid = player.getIdentifier(source); if not cid then return fail('accounts.playerNotFound', 'Player not found') end

    -- Live sessions, not vault entries: the switcher moves between accounts the player is
    -- actually signed into, so signing out of one drops it from the list until they add it back.
    local signedIn = store.listSessionAccounts(app, cid)
    local names = {}
    for i = 1, #signedIn do names[i] = signedIn[i].username end

    -- The picture belongs to the app's profile row, not the account row, so it is read in one
    -- batch here rather than left to the UI, which has no session for the accounts it is offering.
    local avatars = store.avatarsFor(app, names)
    local out = {}
    for i = 1, #signedIn do
        out[i] = {
            username = signedIn[i].username,
            name     = signedIn[i].displayName,
            email    = signedIn[i].email,
            avatar   = avatars[signedIn[i].username:lower()],
        }
    end
    return ok({ accounts = out, active = signedIn[1] and signedIn[1].username or nil })
end

---Accounts the caller could sign into for `app`: saved-password entries they do NOT already hold
---a session for. The sign-in screen's picker, and the complement of `switchable`, which lists the
---sessions they already have.
---@param source number player server id
---@param payload table|nil client-supplied { app }
---@return table envelope on success data = { accounts }
function actions.signInOptions(source, payload)
    local app = payload and payload.app
    if not SWITCH_APPS[app] then return fail('accounts.unknownApp', 'Unknown app') end
    local cid = player.getIdentifier(source); if not cid then return fail('accounts.playerNotFound', 'Player not found') end

    local held = {}
    for _, acc in ipairs(store.listSessionAccounts(app, cid)) do held[acc.username:lower()] = true end

    local out = {}
    for _, row in ipairs(store.listVaultEntries(cid)) do
        if row.app == app and not held[row.username:lower()] then
            local acc = store.getAccount(app, row.username)
            if acc then
                out[#out + 1] = { username = acc.username, name = acc.displayName, email = acc.email }
            end
        end
    end
    return ok({ accounts = out })
end

---Signs the caller into another of their own saved accounts without retyping the password. The
---vault is a convenience, not an authority: its stored password is verified against the account,
---so a stale entry fails rather than granting access. Anyone can write any login into their own
---vault, which makes that check a password guess, so it spends the sign-in budget like one.
---@param source number player server id
---@param payload table|nil client-supplied { app, username }
---@return table envelope on success data = { me }
function actions.switchAccount(source, payload)
    payload = payload or {}
    local app = payload.app
    if not SWITCH_APPS[app] then return fail('accounts.unknownApp', 'Unknown app') end
    local cid = player.getIdentifier(source); if not cid then return fail('accounts.playerNotFound', 'Player not found') end
    if not util.cooldown(cid, 'accounts:switch', 500) then return fail('accounts.slowDown', 'Slow down') end

    local username = trim(payload.username):lower()
    if username == '' then return fail('accounts.pickAccount', 'Pick an account') end

    -- Already signed into it: switching is just making that session the active one, so no
    -- password is involved. This is the path the switcher takes.
    for _, held in ipairs(store.listSessionAccounts(app, cid)) do
        if held.username:lower() == username then
            store.setSession(app, cid, held.id)
            return ok({ me = publicAccount(held) })
        end
    end

    -- Not signed in: signing in again needs the saved password, verified against the account.
    local saved
    for _, row in ipairs(store.listVaultEntries(cid)) do
        if row.app == app and row.username:lower() == username then saved = row break end
    end
    if not saved then return fail('accounts.noSavedPasswordAccount', 'No saved password for that account') end

    local acc = store.getAccount(app, saved.username)
    if acc and not (actions.allowGuess(cid, 'accounts:login') and actions.allowGuessOn(app, acc.username)) then
        return fail('accounts.tooManySignAttemptsTry', 'Too many sign-in attempts. Try again shortly')
    end
    if not acc or not actions.verifyPassword(acc, saved.password) then
        return fail('accounts.savedPasswordNoLongerWorks', 'Saved password no longer works. Sign in again')
    end

    store.setSession(app, cid, acc.id)
    return ok({ me = publicAccount(acc) })
end

---Returns the caller's current session account in public shape; loggedIn = false when there is
---no session or no identity.
---@param source number player server id
---@param payload table|nil client-supplied { app }
---@return table envelope data = { loggedIn, me? }
function actions.me(source, payload)
    local app = payload and payload.app
    if not DIRECT_APPS[app] then return fail('accounts.unknownApp', 'Unknown app') end
    local cid = player.getIdentifier(source)
    if not cid then return ok({ loggedIn = false }) end
    local acc = store.getSessionAccount(app, cid)
    if not acc then return ok({ loggedIn = false }) end
    return ok({ loggedIn = true, me = publicAccount(acc) })
end

-- In-memory password-reset code state, keyed app:accountId.
---@type table<string, { code: string, expires: integer, attempts: integer, channel: string }> Live codes by app:accountId.
local resetCodes     = {}

---@type integer Reset-code lifetime in seconds.
local CODE_TTL       = 600
---@type integer Wrong guesses allowed per code before it is voided.
local MAX_ATTEMPTS   = 5
---@type integer Codes issuable per caller within one request window.
local MAX_REQUESTS   = 3
---@type integer Issue-rate window length in seconds.
local REQUEST_WINDOW = 600

---Builds the reset-state key from app and resolved account id.
---@param app string account app key
---@param accountId number account row id
---@return string key
local function resetKey(app, accountId) return app .. ':' .. accountId end

---Resolves a recovery identity (a username, or the email or phone number on file) to the single
---matching account and its delivery channel; ambiguity or no match returns an error.
---@param app string account app key
---@param raw string trimmed client-supplied identity
---@return table|nil acc matched account
---@return string|nil channel 'email' or 'sms'
---@return string|nil err
local function resolveRecovery(app, raw)
    if raw == '' then return nil, nil, 'Enter the username, email or phone number on the account' end

    -- A username names exactly one account, so it is the only identity that still resolves once
    -- several accounts share a recovery contact. Identity and delivery are separate here: the
    -- name picks the account, its stored contact decides where the code goes. Mail usernames are
    -- addresses, which is why an address identifies the mailbox rather than being the
    -- destination - a code sent to the mailbox you are locked out of is no use.
    local named = raw:lower()
    if app == 'mail' and not named:find('@', 1, true) then named = named .. '@' .. MAIL_DOMAIN end
    local byName = store.getAccount(app, named)
    if byName then
        local canEmail = app ~= 'mail' and byName.email and byName.email ~= ''
        local canSms   = byName.phone and byName.phone ~= ''
        if canEmail then return byName, 'email', nil end
        if canSms   then return byName, 'sms',   nil end
        return nil, nil, 'That account has no email or phone number to send a code to'
    end

    local email, phone, channel
    if raw:find('@', 1, true) or raw:match('%a') then
        if app == 'mail' then
            return nil, nil, 'No Mail account uses that address'
        end
        local e = raw:lower()
        if not e:find('@', 1, true) then e = e .. '@' .. MAIL_DOMAIN end
        email, channel = e, 'email'
    else
        local p = digits(raw)
        if #p < 7 or #p > 15 then return nil, nil, 'Enter the username, email or phone number on the account' end
        phone, channel = p, 'sms'
    end

    local matches = store.findAccountsByContact(app, email, phone)
    if #matches == 0 then return nil, nil, 'No account uses that contact' end
    if #matches > 1 then
        return nil, nil, 'More than one account uses that contact. Enter the account username instead'
    end
    return matches[1], channel, nil
end

---Issues a password-reset code, rate-limited per account and delivered only to the linked
---mailbox or phone number; the response carries just the channel name.
---@param source number player server id
---@param payload { app: string, identity: string }|nil
---@return table envelope data = { channel }
function actions.requestReset(source, payload)
    payload = payload or {}
    local app = payload.app
    if not ALL_APPS[app] then return fail('accounts.unknownApp', 'Unknown app') end

    local cid = player.getIdentifier(source); if not cid then return fail('accounts.playerNotFound', 'Player not found') end

    local identity = trim(payload.identity)
    if identity == '' then return fail('accounts.enterUsernameEmailPhoneNumber', 'Enter the username, email or phone number on the account') end

    if not util.cooldown(cid, 'accounts:requestReset', 2000)
        or not util.rateLimit(cid, 'accounts:requestReset', REQUEST_WINDOW * 1000, MAX_REQUESTS) then
        return fail('accounts.tooManyCodesRequestedTry', 'Too many codes requested. Try again in a few minutes')
    end

    local acc, channel = resolveRecovery(app, identity)
    if not acc then return ok({}) end

    local code = ('%06d'):format(crypto.randomInt(0, 999999))
    local sent
    if channel == 'email' then
        sent = delivery.sendCodeEmail(acc.email, app, code)
    else
        sent = delivery.sendCodeSms(acc.phone, app, code)
    end
    if not sent then return ok({}) end

    resetCodes[resetKey(app, acc.id)] = { code = code, expires = os.time() + CODE_TTL, attempts = 0, channel = channel }
    return ok({ channel = channel })
end

---Returns the live reset code when the caller's registered number or mail sign-in received it;
---every miss returns the same empty ok envelope.
---@param source number player server id
---@param payload { app: string, identity: string }|nil
---@return table envelope data = { code?, source? }
function actions.suggestCode(source, payload)
    payload = payload or {}
    local app = payload.app
    if not ALL_APPS[app] then return fail('accounts.unknownApp', 'Unknown app') end
    local cid = player.getIdentifier(source)
    if not cid then return ok({}) end

    local acc = (resolveRecovery(app, trim(payload.identity)))
    if not acc then return ok({}) end

    local entry = resetCodes[resetKey(app, acc.id)]
    if not entry or os.time() > entry.expires then return ok({}) end

    if entry.channel == 'sms' then
        local myNumber = digits(settings.getPhoneNumber(cid))
        if acc.phone and myNumber ~= '' and myNumber == acc.phone then
            return ok({ code = entry.code, source = 'messages' })
        end
    else
        local mailAcc = acc.email and mailStore.getAccount(acc.email)
        if mailAcc then
            for i = 1, #mailAcc.logged_in_citizens do
                if mailAcc.logged_in_citizens[i] == cid then
                    return ok({ code = entry.code, source = 'mail' })
                end
            end
        end
    end
    return ok({})
end

---Ends every sign-in on an account whose password just changed except keepCid's. It has to run
---before the vault sync, which hands the new password to whoever is still signed in. Mail keeps
---its sign-ins in its own tables.
---@param app string account app key
---@param acc table account row
---@param keepCid? string the character who changed it; nil ends every sign-in
local function signOutOthers(app, acc, keepCid)
    if app == 'mail' then
        mailStore.keepOnlySession(acc.username, keepCid)
    else
        store.clearOtherSessions(app, acc.id, keepCid)
    end
end

---Redeems a reset code and sets a new password, enforcing expiry and attempt limits, deleting
---the code on success, signing every other character out of the account and syncing the vault
---copies. Mail's own credential column is cleared rather than rewritten: the engine account holds
---the password, and that column only ever held the old in-file digest, which is cheap to crack.
---@param source number player server id
---@param payload { app: string, identity: string, code: string, password: string }|nil
---@return table envelope
function actions.confirmReset(source, payload)
    payload = payload or {}
    local app = payload.app
    if not ALL_APPS[app] then return fail('accounts.unknownApp', 'Unknown app') end

    local acc = (resolveRecovery(app, trim(payload.identity)))
    if not acc then return fail('accounts.codeHasExpiredRequestNew', 'That code has expired. Request a new one') end

    local key = resetKey(app, acc.id)
    local entry = resetCodes[key]
    if not entry or os.time() > entry.expires then
        resetCodes[key] = nil
        return fail('accounts.codeHasExpiredRequestNew', 'That code has expired. Request a new one')
    end
    entry.attempts = entry.attempts + 1
    if entry.attempts > MAX_ATTEMPTS then
        resetCodes[key] = nil
        return fail('accounts.tooManyWrongAttemptsRequest', 'Too many wrong attempts. Request a new code')
    end
    if digits(payload.code) ~= entry.code then return fail('accounts.wrongCode', 'Wrong code') end

    local password, pr = validPassword(payload.password); if not password then return pr end

    local resetter = player.getIdentifier(source)
    store.setPassword(acc.id, store.hashPassword(password))
    if app == 'mail' then mailStore.setPasswordHash(acc.username, '') end
    signOutOthers(app, acc, resetter)
    store.syncVaultPassword(app, acc.username, password, acc.id, resetter)
    resetCodes[key] = nil
    return ok()
end

---Changes an account's password using the current password. Like confirmReset, it signs every
---other character out, syncs the saved Passwords-app copies and clears mail's old credential column.
---@param source number player server id
---@param payload { app?: string, identity?: string, currentPassword?: string, newPassword?: string }
---@return table envelope
function actions.changePassword(source, payload)
    payload = payload or {}
    local app = payload.app
    if not ALL_APPS[app] then return fail('accounts.unknownApp', 'Unknown app') end
    local cid = player.getIdentifier(source); if not cid then return fail('accounts.playerNotFound', 'Player not found') end
    if not actions.allowGuess(cid, 'accounts:changePassword', CHANGE_MAX) then
        return fail('accounts.tooManyAttemptsTryAgain', 'Too many attempts. Try again shortly')
    end

    local username = trim(payload.identity or '')
    if username == '' then return fail('accounts.accountRequired', 'Account is required') end
    local acc = store.getAccount(app, username)
    if not acc or not ownsAccount(app, cid, acc) then
        return fail('accounts.currentPasswordIncorrect', 'Current password is incorrect')
    end
    if not actions.allowGuessOn(app, acc.username) then
        return fail('accounts.tooManyAttemptsTryAgain', 'Too many attempts. Try again shortly')
    end
    if not actions.verifyPassword(acc, payload.currentPassword) then
        return fail('accounts.currentPasswordIncorrect', 'Current password is incorrect')
    end
    local password, pr = validPassword(payload.newPassword); if not password then return pr end
    store.setPassword(acc.id, store.hashPassword(password))
    if app == 'mail' then mailStore.setPasswordHash(acc.username, '') end
    signOutOthers(app, acc, cid)
    store.syncVaultPassword(app, acc.username, password, acc.id, cid)
    return ok()
end

---@type integer Most logins one custom app may keep in a single character's vault.
local CUSTOM_VAULT_CAP <const> = 10

---@type integer Longest custom app identifier the vault's app column holds behind its prefix.
local CUSTOM_ID_MAX <const> = 64

---Writes one validated login into a character's vault under an already-trusted app key, with
---fields capped to their column widths and a bare email getting the mail domain appended.
---@param cid string framework per-character id
---@param app string vault app key
---@param payload table { username, password, email?, phone? }
---@return table envelope
local function saveVault(cid, app, payload)
    local username = trim(payload.username):lower()
    local password = payload.password
    if username == '' or type(password) ~= 'string' or password == '' then
        return fail('accounts.nothingSave', 'Nothing to save')
    end
    if #username > 64 then return fail('accounts.usernameMust64CharactersFewer', 'Username must be 64 characters or fewer') end
    if #password > 64 then return fail('accounts.passwordMust64CharactersFewer', 'Password must be 64 characters or fewer') end
    local email = trim(payload.email):lower()
    if email ~= '' and not email:find('@', 1, true) then email = email .. '@' .. MAIL_DOMAIN end
    if #email > 120 then return fail('accounts.emailAddressLooksInvalid', 'That email address looks invalid') end
    local phone = digits(payload.phone)
    if #phone > 20 then return fail('accounts.phoneNumberLooksInvalid', 'That phone number looks invalid') end

    store.saveVaultEntry(cid, app, username, password,
        email ~= '' and email or nil,
        phone ~= '' and phone or nil)
    return ok()
end

---Saves one login into the caller's own Passwords-app vault.
---@param source number player server id
---@param payload { app: string, username: string, password: string, email?: string, phone?: string }|nil
---@return table envelope
function actions.savePassword(source, payload)
    payload = payload or {}
    if not ALL_APPS[payload.app] then return fail('accounts.unknownApp', 'Unknown app') end
    local cid = player.getIdentifier(source); if not cid then return fail('accounts.playerNotFound', 'Player not found') end
    return saveVault(cid, payload.app, payload)
end

---Saves a login a custom app asked to keep, under that app's own key so it can never land on a
---built-in app's entry. Write-only: nothing hands a custom app its saved logins back. Capped per
---app so one cannot fill a character's vault.
---@param source number player server id
---@param payload { app: string, username: string, password: string, email?: string, phone?: string }|nil
---@return table envelope
function actions.saveCustomPassword(source, payload)
    payload = payload or {}
    local id = type(payload.app) == 'string' and trim(payload.app) or ''
    if id == '' or #id > CUSTOM_ID_MAX or id:find('%c') then return fail('accounts.unknownApp', 'Unknown app') end
    local cid = player.getIdentifier(source); if not cid then return fail('accounts.playerNotFound', 'Player not found') end

    local app = 'custom:' .. id
    local username = trim(payload.username):lower()
    if store.countVaultEntries(cid, app, username) >= CUSTOM_VAULT_CAP then
        return fail('accounts.vaultFull', 'This app has saved too many logins. Remove one in Passwords first.')
    end
    return saveVault(cid, app, payload)
end

---Returns the caller's own vault entries; empty for an unresolvable identity.
---@param source number player server id
---@return table envelope data = { entries }
function actions.listPasswords(source)
    local cid = player.getIdentifier(source)
    if not cid then return ok({ entries = {} }) end
    return ok({ entries = store.listVaultEntries(cid) })
end

---Deletes one vault entry, scoped to the caller's citizenid; the id must be a finite integer.
---@param source number player server id
---@param payload { id?: number }|nil
---@return table envelope
function actions.deletePassword(source, payload)
    local cid = player.getIdentifier(source); if not cid then return fail('accounts.playerNotFound', 'Player not found') end
    local id = tonumber(payload and payload.id)
    if not id or id ~= id or id == math.huge or id == -math.huge or id ~= math.floor(id) then
        return fail('accounts.entryNotFound', 'Entry not found')
    end
    store.deleteVaultEntry(cid, id)
    return ok()
end

---Returns the caller's own phone number.
---@param source number player server id
---@return table envelope data = { number }
function actions.myNumber(source)
    local cid = player.getIdentifier(source)
    if not cid then return fail('accounts.playerNotFound', 'Player not found') end
    return ok({ number = settings.getPhoneNumber(cid) })
end

---Every mail address this character is signed into, for the recovery-email quick fill. `email` is
---the first and is kept so an older UI build still fills something.
---@param source number player server id
---@return table envelope data = { email?, emails }
function actions.myEmail(source)
    local cid = player.getIdentifier(source)
    if not cid then return ok({ emails = {} }) end
    local emails = {}
    for _, email in ipairs(mailStore.listEmailsForCitizen(cid)) do
        if email ~= '' then emails[#emails + 1] = email end
    end
    return ok({ email = emails[1], emails = emails })
end

---Resolves an export-supplied (app, username) pair to a full account row, nil for an unknown
---app or blank/non-string username; the username is trimmed and lowercased.
---@param app any account app key (must be in ALL_APPS)
---@param username any account username
---@return table|nil account full store row, passwordHash included
local function exportAccount(app, username)
    if type(app) ~= 'string' or not ALL_APPS[app] then return nil end
    if type(username) ~= 'string' then return nil end
    local u = trim(username):lower()
    if u == '' then return nil end
    return store.getAccount(app, u)
end

---Returns whether an account exists for `app`.
---@param app string account app key
---@param username string account username
---@return boolean exists
function actions.accountExists(app, username)
    return exportAccount(app, username) ~= nil
end

---Returns one account in its public shape, or nil when the app is unknown or no such account
---exists.
---@param app string account app key
---@param username string account username
---@return table|nil account public shape
function actions.getPublicAccount(app, username)
    local acc = exportAccount(app, username)
    return acc and publicAccount(acc) or nil
end

---Returns the account a citizen is currently signed into for `app`, in public shape; nil on
---any miss.
---@param app string account app key
---@param citizenid string framework per-character id
---@return table|nil account public shape
function actions.getPublicSession(app, citizenid)
    if type(app) ~= 'string' or not ALL_APPS[app] then return nil end
    if type(citizenid) ~= 'string' or citizenid == '' then return nil end
    local acc = store.getSessionAccount(app, citizenid)
    return acc and publicAccount(acc) or nil
end

return actions
