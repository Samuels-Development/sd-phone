---@type table sd-phone config root (configs/config.lua): Photos.MaxPhotosPerPlayer.
local config = require 'configs.config'
---@type table AirShare core (server.share.core): the request handshake, phone-open state, proximity.
local core = require 'server.share.core'
---@type table Photos persistence (server.photos.store): the gallery rows an accepted share writes.
local store = require 'server.photos.store'
---@type table Media uploader (server.photos.uploader): whether this server can host media at all.
local uploader = require 'server.photos.uploader'
---@type table Player bridge (bridge.server.player): the recipient's citizenid.
local player = require 'bridge.server.player'
---@type table Shared server helpers (server.util): bounded strings, the finite-number guard.
local util = require 'server.util'
---@type table Callable check (shared.callable): the result callback is a function reference.
local callable = require 'shared.callable'

-- AirShare of hosted images on behalf of another resource: a realtor's tablet sending a house's floor
-- plan and photos to the phone of the client beside them, say. The images are already on a CDN (the
-- caller hosts them, or uploads through exports['sd-phone']:uploadMedia first), so nothing here
-- touches media bytes: the recipient sees sd-phone's own accept/decline prompt with a preview, the
-- sender gets sd-phone's own "X accepted / declined" notices, and an accept writes each URL into
-- the recipient's gallery. Every rule of a player's own share still applies - the recipient must be
-- in range with their phone out, the sender's cooldown and both pending caps - since the request
-- goes through the same core; the export adds only the checks on what another resource hands in.

---@type table Image module; the table returned at end of file (the tests load it directly).
local image = {}

---@type integer Most images one share may carry.
local MAX_URLS <const> = 10
---@type integer Longest URL accepted, matching the gallery's own column cap (server/photos/actions.lua).
local MAX_URL_BYTES <const> = 512
---@type integer Byte caps on the prompt's texts: the title, the sender's name, the app chip, the noun.
local TITLE_MAX <const>, NAME_MAX <const>, APP_MAX <const>, LABEL_MAX <const> = 96, 48, 32, 48

---@type table<string, string> core refusal keys -> the stable codes the export answers with
local CODES <const> = {
    ['share.invalidRecipient']           = 'invalid-target',
    ['share.unknownShareType']           = 'unavailable',
    ['share.recipientNoLongerNearby']    = 'not-nearby',
    ['share.slowDownMoment']             = 'rate-limited',
    ['share.tooManyPendingShares']       = 'too-many-pending',
    ['share.recipientHasTooManyPending'] = 'target-busy',
    ['share.tooLargeShare']              = 'too-large',
}

---A URL a gallery may hold and a prompt may show: HTTPS with a host, within the column cap, and
---nothing that could leave a src attribute or a log line (whitespace, quotes, angle brackets,
---backslashes, control characters).
---@param url any
---@return boolean
function image.validUrl(url)
    if type(url) ~= 'string' or #url > MAX_URL_BYTES then return false end
    if not url:find('^https://[%w%-]+%.[%w%.%-]+[:/]') then return false end
    if url:find('[%s"\'<>\\`]') or url:find('%c') then return false end
    return true
end

---A display string from another resource: trimmed, control characters flattened to spaces,
---capped in bytes on a whole UTF-8 codepoint. Nil when nothing is left.
---@param v any
---@param max integer
---@return string|nil
local function text(v, max)
    if type(v) ~= 'string' then return nil end
    return util.limitedString((v:gsub('%c', ' ')), max)
end

---Checks and normalises the export's options. Nil and a code when they are unusable.
---@param opts any { url?: string, urls?: string[], title?: string, fromName?: string, app?: string, label?: string }
---@return table|nil clean { urls, title, fromName, app, label }
---@return string|nil code why not
function image.options(opts)
    if type(opts) ~= 'table' then return nil, 'invalid' end

    local list = opts.urls
    if list == nil and opts.url ~= nil then list = { opts.url } end
    if type(list) ~= 'table' or #list < 1 or #list > MAX_URLS then return nil, 'invalid-url' end

    local urls, seen = {}, {}
    for i = 1, #list do
        local url = list[i]
        if not image.validUrl(url) then return nil, 'invalid-url' end
        if not seen[url] then
            seen[url] = true
            urls[#urls + 1] = url
        end
    end

    local n = #urls
    return {
        urls     = urls,
        title    = text(opts.title, TITLE_MAX),
        fromName = text(opts.fromName, NAME_MAX),
        app      = text(opts.app, APP_MAX),
        label    = text(opts.label, LABEL_MAX) or (n == 1 and 'photo' or ('%d photos'):format(n)),
    }
end

---A connected player's server id, from whatever another resource handed in.
---@param v any
---@return integer|nil
local function playerId(v)
    local n = tonumber(v)
    if not n or not util.finite(n) or n % 1 ~= 0 or n < 1 then return nil end
    n = math.tointeger(n)
    if not n or not GetPlayerName(n) then return nil end
    return n
end

---Saves an accepted image share into the recipient's gallery and pushes each new photo live.
---Images they already hold are skipped; refused only when nothing new was saved.
---@param targetSrc number recipient server id
---@param payload { urls: string[] } stored share payload
---@return boolean delivered
---@return string? reason shown to the recipient when refused
function image.deliver(targetSrc, payload)
    local cid = player.getIdentifier(targetSrc)
    if not cid then return false end
    local urls = type(payload) == 'table' and payload.urls or nil
    if type(urls) ~= 'table' or #urls == 0 then return false end

    local saved, held = 0, 0
    for i = 1, math.min(#urls, MAX_URLS) do
        local url = urls[i]
        if image.validUrl(url) then
            if store.hasUrl(cid, url) then
                held = held + 1
            else
                local id = store.newId()
                if store.insertPhoto(id, cid, url, true) then
                    saved = saved + 1
                    TriggerClientEvent('sd-phone:client:photos:added', targetSrc, {
                        id = id, url = url, favorite = false, createdAt = os.date('!%Y-%m-%d %H:%M:%S'),
                    })
                end
            end
        end
    end

    if saved == 0 then
        if held > 0 then return false, 'Already in your gallery' end
        return false
    end
    store.pruneOldest(cid, (config.Photos or {}).MaxPhotosPerPlayer)
    return true
end

---Opens an image AirShare from `src` to `target` (see the export below for the contract).
---@param src any sender server id
---@param target any recipient server id
---@param opts any share options
---@param cb any result callback
---@return table result { success: true, id } | { success: false, code, message? }
function image.share(src, target, opts, cb)
    local from, to = playerId(src), playerId(target)
    if not from then return { success = false, code = 'invalid-source' } end
    if not to then return { success = false, code = 'invalid-target' } end
    local clean, code = image.options(opts)
    if not clean then return { success = false, code = code } end

    local ok, refusal, id = core.request(from, to, 'image', { urls = clean.urls }, {
        pocketed  = type(opts) == 'table' and opts.pocketed == true,
        allowSelf = type(opts) == 'table' and opts.allowSelf == true,
        label     = clean.label,
        fromName  = clean.fromName,
        title     = clean.title,
        app       = clean.app,
        preview   = clean.urls[1],
        count     = #clean.urls,
        onSettled = callable.is(cb) and cb or nil,
    })
    if not ok then
        local key = type(refusal) == 'table' and refusal.messageKey or nil
        return { success = false, code = CODES[key] or 'refused', message = type(refusal) == 'table' and refusal.message or nil }
    end
    return { success = true, id = id }
end

core.registerHandler('image', image.deliver)

---Public export: exports['sd-phone']:airshareImage(source, target, opts, cb). Offers hosted images
---to a nearby player through sd-phone's own AirShare: the recipient's accept/decline prompt (with a
---preview of the first image), the sender's "X accepted / declined your <label>" notices, and on
---accept every image written into the recipient's gallery.
---  opts.url | opts.urls  one HTTPS URL, or up to 10 (already hosted: see uploadMedia)
---  opts.title            what the prompt says is shared ("12 Grove St - floor plan")
---  opts.fromName         who the prompt says it is from (default: the sender as their phone names them)
---  opts.app              a small line over it ("Dynasty 8")
---  opts.label            the noun in the sender's notices ("floor plan"; default "photo" / "N photos")
---  opts.pocketed         true: the recipient's phone may be put away (they answer when they open it)
---  opts.allowSelf        true: source may equal target (a one-player test)
---Returns at once: { success = true, id } once the prompt is out, or { success = false, code } with
---code one of invalid-source, invalid-target, invalid, invalid-url, not-nearby, rate-limited,
---too-many-pending, target-busy, too-large, refused. When the prompt went out, `cb(outcome)` is
---called exactly once later with 'accepted', 'declined', 'failed' (accepted, nothing new saved),
---'expired' (60 s unanswered) or 'cancelled' (either player left).
exports('airshareImage', image.share)

---Public export: exports['sd-phone']:isPhoneOpen(source). Whether a player has their phone out
---right now, as AirShare's share sheet counts it. Read-only.
---@param source number player server id
---@return boolean
exports('isPhoneOpen', function(source)
    local src = tonumber(source)
    return src ~= nil and core.isOpen(src)
end)

---Public export: exports['sd-phone']:mediaConfigured(). Whether this server has a media host set
---(the token behind uploadMedia), so a caller can say "no image host" up front instead of after a
---failed upload. Read-only; never reveals the token.
---@return boolean
exports('mediaConfigured', function()
    return uploader.configured() == true
end)

return image
