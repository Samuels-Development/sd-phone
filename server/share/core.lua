---@type table sd-phone config root (configs/config.lua).
local config = require 'configs.config'
---@type table Player bridge (bridge.server.player): citizenid/name/phone-number lookups.
local player = require 'bridge.server.player'
---@type table Settings persistence (server.settings.store): citizenid -> phone-number + My Card lookups.
local settings = require 'server.settings.store'
---@type table Contacts persistence (server.contacts.store): the viewer's saved names for a number.
local contacts = require 'server.contacts.store'
---@type table Shared server helpers (server.util): per-citizenid cooldown + payload size guard.
local util = require 'server.util'

---@type table Core module; the table returned at end of file.
local core = {}

---@type table<number, boolean> Set of srcs whose phone is currently open (out in hand). Tracked
---in memory from the client's open/close hooks; positions are never cached - they're read live
---at query time.
local openPhones = {}

---Tracks a player's phone-open state, self-reported by the owning client.
---@param src number player server id
---@param open boolean whether the phone is now open
function core.setOpen(src, open)
    if open then openPhones[src] = true else openPhones[src] = nil end
end

-- AirShare request handshake: delivery runs only after the recipient accepts; requests expire after 60s.
---@type table<string, table> Pending requests: [id] = { kind, fromSrc, target, payload, expires,
---label?, onSettled? }.
local requests  = {}
---@type integer Seconds a request waits for its answer.
local REQUEST_TTL = 60
---@type table<string, fun(targetSrc: number, payload: table): boolean> Delivery handler per kind.
local handlers  = {}
---@type integer Next request id ordinal.
local nextReqId = 1
---@type integer Minimum gap between accepted requests from one character (ms). A share is a
---deliberate tap on a picked recipient, so seconds apart; this only bites a scripted flood.
local REQUEST_COOLDOWN = 2000
---@type integer Pending requests one player may have open as sender, and as recipient. Answering
---is a single tap and unanswered entries expire after 60s, so five is far past normal use.
local MAX_PENDING = 5
---@type integer Encoded ceiling on a held payload. A note with a full set of sketches is the
---biggest legitimate share and lands around 1 MB; anything past this is not a real share.
local MAX_PAYLOAD_BYTES = 4 * 1024 * 1024

---Registers the delivery handler for a share kind (e.g. 'contact', 'voice'). A handler may return
---a second value: a recipient-facing reason for the refusal, shown to them verbatim. Handlers
---that return a bare boolean still work and fall back to a generic message.
---@param kind string share kind
---@param fn fun(targetSrc: number, payload: table): boolean, string? true on success, else a reason
function core.registerHandler(kind, fn) handlers[kind] = fn end

---Human noun for a share kind, used in the sender-facing accept/decline notifications. Falls
---back to 'contact' for the contact kind and anything unrecognised. A request opened by another
---resource names its own (`label`: 'floor plan', '3 photos'), already bounded by the export.
---@param kind string share kind
---@param label? string the request's own noun, when it carries one
---@return string label
local function kindLabel(kind, label)
    if type(label) == 'string' and label ~= '' then return label end
    if kind == 'voice' then return 'voice memo' end
    if kind == 'note'  then return 'note' end
    if kind == 'pin'   then return 'map pin' end
    if kind == 'music-track'    then return 'song' end
    if kind == 'music-playlist' then return 'playlist' end
    if kind == 'document' then return 'document' end
    if kind == 'photo'    then return 'photo' end
    if kind == 'signature-request' then return 'signature request' end
    if kind == 'id-card' then return 'ID card' end
    if kind == 'photogram-profile' then return 'Photogram profile' end
    return 'contact'
end

---How `subjectSrc` reads on `viewerSrc`'s phone, per config.Share.DisplayName. 'character' is
---the bare character name. The other modes follow the share picker: the viewer's own saved
---contact for that number first, then ('card' only) the name the subject set on their My Card,
---then the number itself, and the character name only for a phone with no number at all - a
---share must never reveal who is behind a number the sender chose to hide. A configs/share.lua
---from before the key existed reads as 'card'.
---@param viewerSrc number player whose screen shows the name
---@param subjectSrc number player being named
---@param viewerContacts? table[] the viewer's saved contacts, when the caller already has them
---@return string label
local function nameFor(viewerSrc, subjectSrc, viewerContacts)
    local mode = config.Share.DisplayName or 'card'
    if mode == 'character' then return player.getName(subjectSrc) end

    local subjectCid = player.getIdentifier(subjectSrc)
    local number = subjectCid and settings.getPhoneNumber(subjectCid)
    local numberDigits = number and util.digits(number) or ''

    if numberDigits ~= '' then
        if not viewerContacts then
            local viewerCid = player.getIdentifier(viewerSrc)
            viewerContacts = viewerCid and contacts.listContacts(viewerCid) or {}
        end
        for _, row in ipairs(viewerContacts) do
            if util.digits(row.phone) == numberDigits then return row.name end
        end
    end

    if mode ~= 'number' then
        local cardName = subjectCid and util.trim(settings.getCard(subjectCid).name or '') or ''
        if cardName ~= '' then return cardName end
    end
    if numberDigits ~= '' then return util.formatNumber(number) end
    return player.getName(subjectSrc)
end

---Tells whoever opened a request through an export how it ended, exactly once: 'accepted',
---'declined', 'failed' (accepted but not saved), 'expired' or 'cancelled' (a player left). The
---callback is another resource's function reference, so a stopped caller can only cost a console
---line here, never the respond path that settled it.
---@param req table the pending request
---@param outcome string how it ended
local function settle(req, outcome)
    local fn = req.onSettled
    if not fn then return end
    req.onSettled = nil
    local ok, err = pcall(fn, outcome)
    if not ok then print(('^3[sd-phone:share]^0 a share result callback failed: %s'):format(tostring(err))) end
end

---Ends a request its recipient never answered: forgets it, tells an export's caller how it ended,
---and closes the recipient's prompt. The prompt otherwise stays on their phone, and a tap on it
---only meets a request that is already gone.
---@param id string request id
---@param req table the pending request
---@param outcome string 'expired' or 'cancelled'
local function drop(id, req, outcome)
    requests[id] = nil
    settle(req, outcome)
    TriggerClientEvent('sd-phone:client:airshare:closed', req.target, id)
end

---Drops every expired pending request, tallying what survives for the pair about to be checked
---in the same walk so the caps never cost a second pass over the table.
---@param fromSrc number sender server id to count open requests for
---@param target number recipient server id to count inbound requests for
---@return integer sent still-pending requests opened by `fromSrc`
---@return integer inbound still-pending requests addressed to `target`
local function pruneExpired(fromSrc, target)
    local now = os.time()
    local sent, inbound = 0, 0
    for id, req in pairs(requests) do
        if now > req.expires then
            drop(id, req, 'expired')
        else
            if req.fromSrc == fromSrc then sent = sent + 1 end
            if req.target == target then inbound = inbound + 1 end
        end
    end
    return sent, inbound
end

---Opens an AirShare request to a nearby, phone-open player. The kind must have a registered
---handler and the target must pass canShareTo; the payload is held server-side until answered.
---@param src number sender server id
---@param target any client-supplied recipient server id
---@param kind string share kind
---@param payload table kind-specific share data, handed to the handler on accept
---@param opts? { pocketed?: boolean, detail?: string, allowSelf?: boolean, label?: string, fromName?: string, title?: string, app?: string, preview?: string, count?: integer, onSettled?: fun(outcome: string) }
---pocketed: the target's phone may be put away; detail: a short line the recipient's prompt shows
---alongside the kind (e.g. a handle). The rest only come from server code (server/share/image.lua's
---export validates them first): allowSelf lets a player share to themself (a one-player test of
---another resource's share); label names the kind in the sender's notices; fromName, title, app,
---preview and count are shown on the recipient's prompt; onSettled hears how it ended (settle).
---Every request expires on its own timer: nothing else looks at an unanswered request until the
---next share, so its prompt would otherwise stay on the recipient's phone and its caller would wait
---for the next prune.
---@return boolean ok
---@return table? refusal keyed refusal envelope when ok is false
---@return string? id the request's id when ok
function core.request(src, target, kind, payload, opts)
    target = tonumber(target)
    if not target then return false, util.fail('share.invalidRecipient', 'Invalid recipient') end
    -- Sharing to yourself needs no second player, so it is the one path with no proximity cost
    -- at all; the picker never offers it either. Only a server export may ask for it.
    if target == src and not (opts and opts.allowSelf == true) then
        return false, util.fail('share.invalidRecipient', 'Invalid recipient')
    end
    if not handlers[kind] then return false, util.fail('share.unknownShareType', 'Unknown share type') end
    if not core.canShareTo(src, target, opts and opts.pocketed == true) then
        return false, util.fail('share.recipientNoLongerNearby', 'Recipient is no longer nearby')
    end

    -- Gated only once the request would otherwise be accepted, so a recipient who walked away
    -- never costs the sender their next attempt.
    if not util.cooldown(player.getIdentifier(src), 'airshare', REQUEST_COOLDOWN) then
        return false, util.fail('share.slowDownMoment', 'Slow down a moment')
    end
    local sent, inbound = pruneExpired(src, target)
    if sent >= MAX_PENDING then return false, util.fail('share.tooManyPendingShares', 'Too many pending shares') end
    if inbound >= MAX_PENDING then
        return false, util.fail('share.recipientHasTooManyPending', 'Recipient has too many pending shares')
    end
    if not util.encodedSize(payload, MAX_PAYLOAD_BYTES) then
        return false, util.fail('share.tooLargeShare', 'That is too large to share')
    end

    local id = ('as%d'):format(nextReqId)
    nextReqId = nextReqId + 1
    local req = {
        kind = kind, fromSrc = src, target = target, payload = payload, expires = os.time() + REQUEST_TTL,
        label = opts and opts.label or nil, onSettled = opts and opts.onSettled or nil,
    }
    requests[id] = req

    SetTimeout((REQUEST_TTL + 1) * 1000, function()
        if requests[id] == req then drop(id, req, 'expired') end
    end)

    TriggerClientEvent('sd-phone:client:airshare:request', target, {
        id = id, kind = kind, fromName = opts and opts.fromName or nameFor(target, src),
        detail = opts and type(opts.detail) == 'string' and opts.detail:sub(1, 64) or nil,
        title = opts and opts.title or nil, app = opts and opts.app or nil,
        preview = opts and opts.preview or nil, count = opts and opts.count or nil,
    })
    return true, nil, id
end

---Recipient's accept/decline; only the request's addressed target may answer. The request is
---consumed either way, on accept the per-kind handler delivers, and the sender is notified.
---A handler that errors (a failed database write, say) counts as could-not-save: both players get
---the usual notices and an export's caller hears 'failed', instead of the error ending the respond.
---@param src number responder server id
---@param id any client-supplied request id
---@param accept boolean whether the share was accepted
---@return table result { success, message? }
function core.respond(src, id, accept)
    local req = requests[id]
    if not req or req.target ~= src then return { success = false } end
    requests[id] = nil
    if os.time() > req.expires then
        settle(req, 'expired')
        return { success = false, messageKey = 'share.requestExpired', message = 'Request expired' }
    end

    local who, what = nameFor(req.fromSrc, src), kindLabel(req.kind, req.label)

    if not accept then
        settle(req, 'declined')
        TriggerClientEvent('sd-phone:client:notify', req.fromSrc, {
            app = 'phone', title = 'AirShare',
            bodyKey = 'share.declinedYourShare', body = ('%s declined your %s.'):format(who, what),
            bodyVars = { name = who, kind = what },
        })
        return { success = true }
    end

    local handler = handlers[req.kind]
    local delivered, reason
    if handler then
        local ok, d, r = pcall(handler, src, req.payload)
        if ok then
            delivered, reason = d, r
        else
            print(('^1[sd-phone:share]^0 the %s share handler failed: %s'):format(tostring(req.kind), tostring(d)))
        end
    end

    if delivered == true then
        settle(req, 'accepted')
        TriggerClientEvent('sd-phone:client:notify', req.fromSrc, {
            app = 'phone', title = 'AirShare',
            bodyKey = 'share.acceptedYourShare', body = ('%s accepted your %s.'):format(who, what),
            bodyVars = { name = who, kind = what },
        })
        return { success = true }
    end

    -- Refused AFTER an accept (recipient's contacts full, duplicate, ...). Both sides otherwise
    -- just watch the prompt disappear: the recipient's client fires the respond callback and
    -- drops the card without reading the result, and the sender was only ever told on success.
    -- The recipient gets the handler's specific reason; the sender only needs to know it missed.
    settle(req, 'failed')
    local recipientNotice = {
        app = 'phone', title = 'AirShare',
        bodyKey = 'share.couldNotSaveSharedItem', body = ('That %s could not be saved.'):format(what),
        bodyVars = { kind = what },
    }
    -- Handler-provided reasons are custom content, not the generic kind template.
    if reason then
        recipientNotice.body, recipientNotice.bodyKey, recipientNotice.bodyVars = reason, nil, nil
    end
    TriggerClientEvent('sd-phone:client:notify', src, recipientNotice)
    TriggerClientEvent('sd-phone:client:notify', req.fromSrc, {
        app = 'phone', title = 'AirShare',
        bodyKey = 'share.couldNotSaveYourShare', body = ('%s could not save your %s.'):format(who, what),
        bodyVars = { name = who, kind = what },
    })
    return { success = false, message = reason }
end

---Forgets a departing player: their open flag and every pending request they sent or were
---addressed to.
---@param src number player server id
function core.clear(src)
    openPhones[src] = nil
    for id, req in pairs(requests) do
        if req.fromSrc == src or req.target == src then drop(id, req, 'cancelled') end
    end
end

---Whether a player's phone is out right now, as their own client last reported it. Read-only.
---@param src number player server id
---@return boolean open
function core.isOpen(src)
    return openPhones[src] == true
end

---Live ped coords for a player, nil when they have no ped (disconnecting / not spawned).
---@param src number player server id
---@return vector3|nil coords
local function coordsOf(src)
    local ped = GetPlayerPed(src)
    if not ped or ped == 0 then return nil end
    return GetEntityCoords(ped)
end

---Players (other than `src`) with their phone open, within config.Share.Range, nearest first,
---capped at config.Share.MaxTargets. Each is named the way config.Share.DisplayName says, exactly
---as the share prompt names them, so the picker never shows the character behind a number the
---server chose to hide; the number rides along for the picker's own contact match. Read-only.
---@param src number player server id
---@return { id: number, name: string, number?: string }[] targets
function core.nearby(src)
    local origin = coordsOf(src)
    if not origin then return {} end

    local range = config.Share.Range
    local found = {}
    for tgt in pairs(openPhones) do
        if tgt ~= src then
            local c = coordsOf(tgt)
            if c then
                local dist = #(origin - c)
                if dist <= range then
                    found[#found + 1] = { id = tgt, dist = dist }
                end
            end
        end
    end

    table.sort(found, function(a, b) return a.dist < b.dist end)

    local viewerCid = player.getIdentifier(src)
    local viewerContacts = viewerCid and contacts.listContacts(viewerCid) or {}
    local out = {}
    for i = 1, math.min(#found, config.Share.MaxTargets) do
        local cid = player.getIdentifier(found[i].id)
        out[#out + 1] = {
            id     = found[i].id,
            name   = nameFor(src, found[i].id, viewerContacts),
            number = cid and settings.getPhoneNumber(cid) or nil,
        }
    end
    return out
end

---Guard for opening a share request: true only if `target` is a phone-open player within
---config.Share.Range of `src`, measured from live server-side coords.
---@param src number sender server id
---@param target number recipient server id
---@param pocketed? boolean true lets a target whose phone is put away through
---@return boolean allowed
function core.canShareTo(src, target, pocketed)
    if not openPhones[target] and not pocketed then return false end
    local o, c = coordsOf(src), coordsOf(target)
    if not o or not c then return false end
    return #(o - c) <= config.Share.Range
end

return core
