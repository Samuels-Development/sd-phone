---@type table sd-phone config root (configs/config.lua).
local config = require 'configs.config'

---@type table TURN provisioning config (configs/phone.lua Turn): Provider, TtlSeconds, MonthlyCapGB.
local TURN = (config.Phone or {}).Turn or {}

---@type table Cloudflare TURN usage cap; the table returned at end of file.
---
---Cloudflare bills TURN egress past 1,000 GB a month and has no hard cap of its own. This reads the
---account's TURN egress for the last 31 days from Cloudflare's GraphQL analytics and, once it reaches
---Turn.MonthlyCapGB or cannot be read, tells ice.lua to stop handing out Cloudflare credentials and
---to revoke the ones already out. Cloudflare drops calls on a revoked credential within about five
---minutes, and credentials expire within two hours, which bounds a copied one. A rolling 31 days
---rather than the calendar month keeps every billing period under the cap whatever day the owner's
---bill starts on.
---The cap is on by default and fails closed: without the analytics convars it cannot see usage, so
---nothing is relayed through Cloudflare until they are set or Turn.MonthlyCapGB is 0.
local turncap = {}

---@type integer Bytes in a GB as Cloudflare bills it (decimal).
local GB <const> = 1000000000
---@type integer Seconds of usage counted: the longest billing month.
local WINDOW_S <const> = 31 * 86400
---@type integer Milliseconds between usage checks. The default cap's 10 GB of headroom is far more
---than five minutes of relayed calls can use.
local POLL_MS <const> = 300000
---@type integer Seconds a good reading stays trusted while later checks fail.
local STALE_S <const> = 1800
---@type number Share of the cap that earns a console warning.
local WARN_AT <const> = 0.8
---@type number Cap used when the Turn block has no MonthlyCapGB (one written before the cap existed).
local DEFAULT_CAP_GB <const> = 990
---@type integer Longest Cloudflare credential lifetime while the cap is on. Cloudflare drops a
---relayed connection a few minutes after its credential is revoked or expires, but keeps accepting
---new connections on a revoked credential, so only expiry bounds what a copied one can relay after
---the cap trips.
local MAX_TTL_S <const> = 7200
---@type string Cloudflare's GraphQL analytics endpoint.
local ENDPOINT <const> = 'https://api.cloudflare.com/client/v4/graphql'
---@type string Account-wide TURN egress between two instants. Every TURN key on the account counts,
---because the free allowance belongs to the account, not to a key.
local QUERY <const> = [[
query ($account: string!, $from: Time!, $to: Time!) {
  viewer {
    accounts(filter: { accountTag: $account }) {
      callsTurnUsageAdaptiveGroups(limit: 1, filter: { datetime_geq: $from, datetime_leq: $to }) {
        sum { egressBytes }
      }
    }
  }
}]]

---@type number Cap in bytes; 0 means off.
local capBytes = math.max(0, tonumber(TURN.MonthlyCapGB) or DEFAULT_CAP_GB) * GB

---@type number|nil Bytes used in the window at the last good reading.
local usedBytes
---@type integer|nil os.time() of the last good reading.
local readAt
---@type string|nil Why the last check failed; cleared by the next good one.
local failure
---@type string|nil State the console was last told about, so each change prints once.
local announced
---@type boolean Whether a good reading has ever been printed, to tell "on" from "resumed".
local everRead = false
---@type boolean Whether the 80% warning has printed since usage was last under it.
local warned = false
---@type boolean Whether relaying was allowed at the last evaluation.
local wasAllowed = true
---@type fun()[] Called each time relaying goes from allowed to blocked.
local blockedHandlers = {}

---@param s string
---@return string
local function trim(s)
    return (s:gsub('^%s+', ''):gsub('%s+$', ''))
end

---@return string accountId, string token the analytics convars, trimmed
local function analyticsConvars()
    return trim(GetConvar('sd_cf_account_id', '')), trim(GetConvar('sd_cf_analytics_token', ''))
end

---@param t integer unix seconds
---@return string ISO-8601 UTC timestamp, the form Cloudflare's Time filters take
local function isoUtc(t)
    return os.date('!%Y-%m-%dT%H:%M:%SZ', t)
end

---@param bytes number
---@return string bytes in GB with one decimal
local function gb(bytes)
    return ('%.1f'):format(bytes / GB)
end

---@return integer the cap in whole GB, for messages
local function capGb()
    return math.floor(capBytes / GB)
end

---@param decoded any a decoded Cloudflare response
---@return string|nil the first error message in it
local function firstError(decoded)
    local errors = type(decoded) == 'table' and decoded.errors
    local first = type(errors) == 'table' and errors[1]
    return type(first) == 'table' and first.message and tostring(first.message) or nil
end

---Turns Cloudflare's answer into a byte count. A token that is not a valid token fails with HTTP
---400/401 and a message saying so. A valid token without access to the account comes back as
---HTTP 200 with `errors` and no data, so that is an error here, never 0 bytes. An account that has
---not used TURN yet answers with no groups, which is 0 bytes.
---@param status integer HTTP status
---@param body string|table|nil raw response
---@return number|nil bytes, string|nil err
local function parseUsage(status, body)
    local decoded
    if body then
        local ok, value = pcall(json.decode, body)
        if ok then decoded = value end
    end

    if status ~= 200 then
        local message = firstError(decoded)
        return nil, message and ('HTTP %s: %s'):format(tostring(status), message) or ('HTTP %s'):format(tostring(status))
    end
    if type(decoded) ~= 'table' then return nil, 'unreadable response' end

    if type(decoded.errors) == 'table' and decoded.errors[1] then
        return nil, firstError(decoded) or 'GraphQL error'
    end

    local accounts = type(decoded.data) == 'table' and type(decoded.data.viewer) == 'table'
        and decoded.data.viewer.accounts
    if type(accounts) ~= 'table' or type(accounts[1]) ~= 'table' then
        return nil, 'account not found, or the token cannot read it'
    end

    local total = 0
    for _, group in ipairs(accounts[1].callsTurnUsageAdaptiveGroups or {}) do
        total = total + (tonumber(type(group.sum) == 'table' and group.sum.egressBytes) or 0)
    end
    return total
end

---Reads the account's TURN egress for the last 31 days.
---@return number|nil bytes, string|nil err
local function fetchUsage()
    local account, token = analyticsConvars()
    local now = os.time()
    local p = promise.new()

    PerformHttpRequest(ENDPOINT, function(status, body)
        p:resolve({ status = status, body = body })
    end, 'POST', json.encode({
        query = QUERY,
        variables = { account = account, from = isoUtc(now - WINDOW_S), to = isoUtc(now) },
    }), {
        ['Authorization'] = 'Bearer ' .. token,
        ['Content-Type'] = 'application/json',
    })

    local res = Citizen.Await(p)
    return parseUsage(res.status, res.body)
end

---@type table<string, true> States in which Cloudflare credentials may be handed out: a fresh
---reading under the cap, or the owner turned the cap off. Everything else fails closed.
local RELAYING <const> = { ok = true, off = true }

---@return string state 'off' | 'unconfigured' | 'ok' | 'capped' | 'unknown'
local function stateNow()
    if capBytes <= 0 then return 'off' end
    if not turncap.configured() then return 'unconfigured' end
    if not readAt or os.time() - readAt > STALE_S then return 'unknown' end
    if usedBytes >= capBytes then return 'capped' end
    return 'ok'
end

---Prints a state change once, and the 80% warning once per crossing.
---@param state string
local function announce(state)
    if state == 'ok' then
        if usedBytes >= capBytes * WARN_AT then
            if not warned then
                print(('^3[sd-phone]^0 TURN usage is at %d%% of the cap: %s GB of %d GB in the last 31 days.')
                    :format(math.floor(usedBytes / capBytes * 100), gb(usedBytes), capGb()))
            end
            warned = true
        else
            warned = false
        end
    end

    if state == announced then return end
    local previous = announced
    announced = state

    if state == 'unconfigured' then
        if previous then print(turncap.bootWarning(true)) end
    elseif state == 'ok' then
        local text = everRead and 'TURN relaying resumed: %s GB of %d GB used in the last 31 days.'
            or 'TURN cap on: %s GB of %d GB used in the last 31 days.'
        print(('^2[sd-phone]^0 ' .. text):format(gb(usedBytes), capGb()))
        everRead = true
    elseif state == 'capped' then
        print(('^1[sd-phone]^0 TURN cap reached: %s GB of %d GB in the last 31 days. Cloudflare relaying is paused and resumes by itself as older usage leaves the window.')
            :format(gb(usedBytes), capGb()))
        everRead = true
    elseif state == 'unknown' then
        print(('^1[sd-phone]^0 TURN usage could not be read (%s). Cloudflare relaying is paused until it can be; check sd_cf_account_id and sd_cf_analytics_token.')
            :format(failure or 'no reading yet'))
    end
end

---Acts on the current state: prints what changed and, when relaying has just stopped, runs the
---onBlocked handlers so issued credentials are revoked.
local function evaluate()
    local state = stateNow()
    local allowed = RELAYING[state] == true

    announce(state)

    if wasAllowed and not allowed then
        for _, fn in ipairs(blockedHandlers) do pcall(fn) end
    end
    wasAllowed = allowed
end

---True when the cap is switched on and both analytics convars are set.
---@return boolean
function turncap.configured()
    if capBytes <= 0 then return false end
    local account, token = analyticsConvars()
    return account ~= '' and token ~= ''
end

---True when Cloudflare relay credentials may be handed out now: on a fresh reading under the cap,
---or always when Turn.MonthlyCapGB is 0. Without the analytics convars, never.
---@return boolean
function turncap.allowed()
    return RELAYING[stateNow()] == true
end

---@return { state: string, usedBytes: number|nil, capBytes: number, readAt: integer|nil, reason: string|nil }
function turncap.status()
    return { state = stateNow(), usedBytes = usedBytes, capBytes = capBytes, readAt = readAt, reason = failure }
end

---The lifetime to mint Cloudflare credentials with: the configured one, held to two hours while
---the cap is on.
---@param seconds integer configured lifetime (Turn.TtlSeconds)
---@return integer
function turncap.credentialTtl(seconds)
    if capBytes <= 0 then return seconds end
    return math.min(seconds, MAX_TTL_S)
end

---Registers a function to run each time relaying goes from allowed to blocked.
---@param fn fun()
function turncap.onBlocked(fn)
    blockedHandlers[#blockedHandlers + 1] = fn
end

---Reads usage once (blocking the calling thread) when the cap is configured, then acts on the
---state, so analytics convars cleared at runtime stop relaying at the next check.
function turncap.check()
    if turncap.configured() then
        local bytes, err = fetchUsage()
        if bytes then
            usedBytes, readAt, failure = bytes, os.time(), nil
        else
            failure = err
        end
    end

    evaluate()
end

---Checks usage now and every five minutes after. The loop runs even while unconfigured, so
---convars set from the console later take effect without a restart.
function turncap.start()
    CreateThread(function()
        while true do
            turncap.check()
            Wait(POLL_MS)
        end
    end)
end

---The boot warning for a server with Cloudflare TURN keys whose relay stays off because the cap
---cannot read usage, or nil.
---@param cloudflareOn boolean whether Cloudflare TURN provisioning is configured
---@return string|nil
function turncap.bootWarning(cloudflareOn)
    if not cloudflareOn or capBytes <= 0 or turncap.configured() then return nil end
    return '^1[sd-phone]^0 Cloudflare TURN relaying is off: the usage cap that keeps it inside Cloudflare\'s free 1,000 GB needs sd_cf_account_id + sd_cf_analytics_token (Account Analytics: Read). Set them (see the docs), or set Turn.MonthlyCapGB = 0 in configs/phone.lua to relay without a cap.'
end

---@return string one line describing the cap right now
local function statusLine()
    local s = turncap.status()
    if s.state == 'off' then return '^3[sd-phone]^0 TURN cap: off (Turn.MonthlyCapGB = 0), Cloudflare relaying is not capped.' end
    if s.state == 'unconfigured' then return turncap.bootWarning(true) end

    local used = s.usedBytes and gb(s.usedBytes) or '?'
    local why = s.reason and (' Last error: %s.'):format(s.reason) or ''
    return ('^2[sd-phone]^0 TURN cap: %s, %s GB of %d GB used in the last 31 days.%s'):format(s.state, used, capGb(), why)
end

if CreateThread then turncap.start() end

if RegisterCommand then
    RegisterCommand('sdphone:turn', function(source)
        if source ~= 0 then return end
        CreateThread(function()
            turncap.check()
            print(statusLine())
        end)
    end, true)
end

return turncap
