---@type table sd-phone config root (configs/config.lua).
local config   = require 'configs.config'
---@type table Player bridge (bridge.server.player): citizenid/name lookups.
local player   = require 'bridge.server.player'
---@type table Contacts persistence layer (server.contacts.store): contact/call-log/block-list row CRUD.
local store    = require 'server.contacts.store'
---@type table Settings persistence (server.settings.store): phone numbers, number-owner lookups, My Card.
local settings = require 'server.settings.store'
---@type table AirShare core (server.share.core): nearby-share request handshake + delivery routing.
local share    = require 'server.share.core'
---@type table Badge engine (server.badges.init): server-authoritative unread badge pushes.
local badges   = require 'server.badges.init'
---@type table Media trust boundary: contact and My Card photos must come from the caller's gallery.
local mediaGuard = require 'server.media.guard'

---@type table Contacts config (config.Contacts): caps for contacts, recents, and field lengths.
local cfg = config.Contacts or require 'configs.contacts'

---@type table Actions module; the table returned at end of file.
local actions = {}

local util = require 'server.util'
local ok, fail, trim, isTruthy, initialsFor = util.ok, util.fail, util.trim, util.truthy, util.initialsFor


local colorFor = util.colorFor

---@type table<string, boolean> Call directions accepted by logCall; anything else falls back to outgoing.
local VALID_DIRECTIONS = { incoming = true, outgoing = true, missed = true }

---@type integer Minimum gap between accepted recents writes, per character. One real call ends
---once, so a second entry inside this window is a script, not a player.
local LOG_CALL_GAP_MS = 1000

---@type integer Minimum gap between accepted block-list writes, per character.
local BLOCK_GAP_MS = 500

---@type integer Hard cap on one character's block list. Blocking every number a player ever met
---would not come close; a loop fills it in seconds.
local MAX_BLOCKED = 300




---Validates and normalises an add/update payload into stored fields: phone stored as bare
---digits, a nameless contact falls back to the typed number, lengths capped.
---@param cid string caller's framework character id
---@param payload any client-supplied contact fields
---@param currentAvatar string|nil avatar already stored on the contact being edited
---@return { name: string, phone: string, email: string|nil, address: string|nil, avatar: string|nil }|nil fields
---@return table? refusal keyed refusal envelope when fields is nil
local function validate(cid, payload, currentAvatar)
    if type(payload) ~= 'table' then payload = {} end
    local name    = trim(payload.name)
    local typed   = trim(payload.phone)
    local phone   = (typed:gsub('%D', ''))
    local email   = trim(payload.email)
    local address = trim(payload.address)
    local avatar  = mediaGuard.photoOrCurrent(cid, payload.avatar, currentAvatar)

    if name == '' and phone == '' then
        return nil, fail('contacts.nameNumberRequired', 'A name or number is required')
    end
    if name == '' then name = typed end
    if #name > cfg.MaxNameLength then
        return nil, fail('contacts.nameMustCharactersFewer', 'Name must be {n} characters or fewer',
            { n = cfg.MaxNameLength })
    end
    if #phone > cfg.MaxPhoneLength then
        return nil, fail('contacts.numberMustCharactersFewer', 'Number must be {n} characters or fewer',
            { n = cfg.MaxPhoneLength })
    end
    if #email > cfg.MaxEmailLength then
        return nil, fail('contacts.emailMustCharactersFewer', 'Email must be {n} characters or fewer',
            { n = cfg.MaxEmailLength })
    end
    if #address > cfg.MaxAddressLength then
        return nil, fail('contacts.addressMustCharactersFewer', 'Address must be {n} characters or fewer',
            { n = cfg.MaxAddressLength })
    end

    return {
        name    = name,
        phone   = phone,
        email   = email   ~= '' and email   or nil,
        address = address ~= '' and address or nil,
        avatar  = avatar,
    }
end


---Reshape a stored contact row into the React `Contact` shape.
---@param row table
---@return table
local function serializeContact(row)
    return {
        id       = row.id,
        name     = row.name,
        phone    = row.phone,
        email    = row.email,
        address  = row.address,
        color    = row.color,
        avatar   = row.avatar,
        initials = initialsFor(row.name),
        favorite = isTruthy(row.favorite),
    }
end

actions.serializeContact = serializeContact

---Reshapes a stored call row into the React call-log shape; the raw epoch is handed back as
---`calledAt`.
---@param row table
---@return table
local function serializeCall(row)
    return {
        id        = row.id,
        number    = row.number,
        name      = row.name,
        direction = row.direction,
        duration  = tonumber(row.duration) or 0,
        calledAt  = tonumber(row.called_at) or 0,
    }
end

---Returns full phone state for one player: every contact, the recent-calls log, their phone
---number, character name, and the editable My Card overrides. Read-only.
---@param source number
---@return table
function actions.list(source)
    local cid = player.getIdentifier(source)
    if not cid then return fail('contacts.playerNotFound', 'Player not found') end

    local contactRows = store.listContacts(cid)
    local contacts = {}
    for i = 1, #contactRows do contacts[i] = serializeContact(contactRows[i]) end

    local callRows = store.listCalls(cid, cfg.MaxRecents)
    local recents = {}
    for i = 1, #callRows do recents[i] = serializeCall(callRows[i]) end

    return ok({
        contacts = contacts,
        recents  = recents,
        myNumber = settings.ensurePhoneNumber(cid),
        myName   = player.getName(source),
        card     = settings.getCard(cid),
    })
end

---Persists the player's editable "My Card" (name / photo / email / address), scoped to their
---own citizenid. The phone number is never set here.
---@param source number
---@param payload { name?: string, avatar?: string, email?: string, address?: string }
---@return table
function actions.saveCard(source, payload)
    local cid = player.getIdentifier(source)
    if not cid then return fail('contacts.playerNotFound', 'Player not found') end
    payload = type(payload) == 'table' and payload or {}
    payload.avatar = mediaGuard.photoOrCurrent(cid, payload.avatar, settings.getCard(cid).avatar)
    settings.setCard(cid, payload)
    return ok(settings.getCard(cid))
end

---Creates a contact for the caller. The number must be in service, not the caller's own, and
---not already saved; inserts stop at config.Contacts.MaxContactsPerPlayer. A number typed the way
---a format displays it is saved as the stored number (settings.resolveNumber), so the contact
---still names that player on their incoming calls and texts.
---@param source number
---@param payload table
---@return table
function actions.add(source, payload)
    local cid = player.getIdentifier(source)
    if not cid then return fail('contacts.playerNotFound', 'Player not found') end

    local fields, refusal = validate(cid, payload)
    if not fields then return refusal end

    local newDigits = (tostring(fields.phone):gsub('%D', ''))
    if newDigits == '' then
        return fail('contacts.enterPhoneNumber', 'Enter a phone number')
    end
    local stored, holder = settings.resolveNumber(newDigits)
    if not holder then
        return fail('contacts.numberIsnTService', 'That number isn\'t in service')
    end
    if stored ~= newDigits then fields.phone, newDigits = stored, stored end

    local ownNumber = settings.getPhoneNumber(cid)
    if ownNumber and (tostring(ownNumber):gsub('%D', '')) == newDigits then
        return fail('contacts.canTAddOwnNumber', 'You can\'t add your own number')
    end
    for _, row in ipairs(store.listContacts(cid)) do
        if (tostring(row.phone):gsub('%D', '')) == newDigits then
            return fail('contacts.alreadyHaveContactWithNumber', 'You already have a contact with this number')
        end
    end

    if store.countContacts(cid) >= cfg.MaxContactsPerPlayer then
        return fail('contacts.storeAtMostContacts', 'You can store at most {n} contacts', { n = cfg.MaxContactsPerPlayer })
    end

    local id = store.newId()
    local record = {
        name    = fields.name,
        phone   = fields.phone,
        email   = fields.email,
        address = fields.address,
        avatar  = fields.avatar,
        color   = colorFor(fields.name),
    }
    if not store.insertContact(id, cid, record) then
        return fail('contacts.failedSaveContact', 'Failed to save contact')
    end

    -- First-party hook: one server-local event per saved contact; the payload carries a citizenid.
    TriggerEvent('sd-phone:server:contacts:added', {
        source = source, citizenid = cid, id = id,
        name = record.name, phone = record.phone, shared = false,
    })
    return ok(serializeContact(store.getContact(id, cid)))
end

---Sends an AirShare request to share this contact card with a nearby player. The card fields
---are validated at request time; delivery happens only if the recipient accepts.
---@param source number
---@param target number recipient server id (client-supplied, coerced + range-checked in share.request)
---@param payload table contact fields { name, phone, email, address, avatar }
---@param opts? { pocketed?: boolean } server-side callers only; see share.request
---@return table
function actions.requestShare(source, target, payload, opts)
    local cid = player.getIdentifier(source)
    if not cid then return fail('contacts.playerNotFound', 'Player not found') end

    local fields, refusal = validate(cid, payload)
    if not fields then return refusal end

    local okSent, requestRefusal = share.request(source, target, 'contact', fields, opts)
    if not okSent then return requestRefusal or fail('contacts.couldNotSendRequest', 'Could not send request') end
    return ok()
end

---Delivers an accepted contact share into the recipient's contacts, re-applying add's guards
---for the recipient. The refusals a player can act on carry a reason, which AirShare shows them.
---@param targetSrc number
---@param fields table validated contact fields
---@return boolean delivered
---@return string? reason recipient-facing refusal, nil when delivered or not worth explaining
function actions.deliverShare(targetSrc, fields)
    local tcid = player.getIdentifier(targetSrc)
    if not tcid then return false end
    if store.countContacts(tcid) >= cfg.MaxContactsPerPlayer then
        return false, ('Your contacts are full. You can save %d.'):format(cfg.MaxContactsPerPlayer)
    end

    local newDigits = (tostring(fields.phone):gsub('%D', ''))
    if newDigits == '' then return false end
    local stored, holder = settings.resolveNumber(newDigits)
    if not holder then return false end
    if stored ~= newDigits then fields.phone, newDigits = stored, stored end
    local ownNumber = settings.getPhoneNumber(tcid)
    if ownNumber and (tostring(ownNumber):gsub('%D', '')) == newDigits then
        return false, 'That is your own number.'
    end
    for _, row in ipairs(store.listContacts(tcid)) do
        if (tostring(row.phone):gsub('%D', '')) == newDigits then
            return false, 'You already have that contact saved.'
        end
    end

    local id = store.newId()
    local record = {
        name    = fields.name,
        phone   = fields.phone,
        email   = fields.email,
        address = fields.address,
        avatar  = fields.avatar,
        color   = colorFor(fields.name),
    }
    if not store.insertContact(id, tcid, record) then return false end

    -- First-party hook: server-local event for the delivered share; the payload carries the
    -- RECIPIENT's citizenid and source.
    TriggerEvent('sd-phone:server:contacts:added', {
        source = targetSrc, citizenid = tcid, id = id,
        name = record.name, phone = record.phone, shared = true,
    })
    TriggerClientEvent('sd-phone:client:contacts:shared', targetSrc, serializeContact(store.getContact(id, tcid)))
    return true
end

---Edits an existing contact. The id must be a string and the row must belong to the caller;
---fields re-run the same validation as add. A number typed the way a format displays it is
---saved as the stored number, as on add.
---@param source number
---@param payload { id?: string }
---@return table
function actions.update(source, payload)
    if type(payload) ~= 'table' then payload = {} end
    local cid = player.getIdentifier(source)
    if not cid then return fail('contacts.playerNotFound', 'Player not found') end

    local id = type(payload.id) == 'string' and payload.id or ''
    if id == '' then return fail('contacts.contactIdRequired', 'Contact id is required') end
    local existing = store.getContact(id, cid)
    if not existing then return fail('contacts.contactNotFound', 'Contact not found') end

    local fields, refusal = validate(cid, payload, existing.avatar)
    if not fields then return refusal end

    local typed = (tostring(fields.phone or ''):gsub('%D', ''))
    if typed ~= '' then
        local stored, holder = settings.resolveNumber(typed)
        if holder and stored ~= typed then fields.phone = stored end
    end

    if not store.updateContact(id, cid, fields) then
        return fail('contacts.failedUpdateContact', 'Failed to update contact')
    end

    return ok(serializeContact(store.getContact(id, cid)))
end

---Deletes a contact, scoped to its owner. The row is read first and the removal hook carries
---the contact's number.
---@param source number
---@param payload { id?: string }
---@return table
function actions.delete(source, payload)
    if type(payload) ~= 'table' then payload = {} end
    local cid = player.getIdentifier(source)
    if not cid then return fail('contacts.playerNotFound', 'Player not found') end

    local id = type(payload.id) == 'string' and payload.id or ''
    local row = store.getContact(id, cid)
    if not row or not store.deleteContact(id, cid) then return fail('contacts.contactNotFound', 'Contact not found') end

    -- First-party hook: one server-local event per deleted contact; the payload carries a citizenid.
    TriggerEvent('sd-phone:server:contacts:removed', {
        source = source, citizenid = cid, id = id, phone = row.phone, removed = 1,
    })
    return ok({ id = id })
end

---Removes every contact matching a number from a player's list, matched digits-vs-digits.
---A number that matches nothing still succeeds with removed = 0.
---@param source number acting player's server id
---@param number string|number phone number, any format
---@return table
function actions.removeByNumber(source, number)
    local cid = player.getIdentifier(source)
    if not cid then return fail('contacts.playerNotFound', 'Player not found') end

    local digits = (tostring(number or ''):gsub('%D', ''))
    if digits == '' then return fail('contacts.numberRequired', 'A number is required') end

    local removed = 0
    for _, row in ipairs(store.listContacts(cid)) do
        if (tostring(row.phone):gsub('%D', '')) == digits and store.deleteContact(row.id, cid) then
            removed = removed + 1
        end
    end

    if removed > 0 then
        TriggerClientEvent('sd-phone:client:contacts:removed', source, { phone = digits })
        -- First-party hook: one server-local event per matched-number wipe.
        TriggerEvent('sd-phone:server:contacts:removed', {
            source = source, citizenid = cid, phone = digits, removed = removed,
        })
    end

    return ok({ removed = removed })
end

---Sets or clears a contact's favourite flag, scoped to its owner; non-boolean payload values
---clear it.
---@param source number
---@param payload { id?: string, favorite?: boolean }
---@return table
function actions.favorite(source, payload)
    if type(payload) ~= 'table' then payload = {} end
    local cid = player.getIdentifier(source)
    if not cid then return fail('contacts.playerNotFound', 'Player not found') end

    local id = type(payload.id) == 'string' and payload.id or ''
    if not store.getContact(id, cid) then return fail('contacts.contactNotFound', 'Contact not found') end

    local fav = payload.favorite == true
    if not store.setFavorite(id, cid, fav) then return fail('contacts.failedUpdateFavourite', 'Failed to update favourite') end
    return ok({ id = id, favorite = fav })
end

---Appends a call to the caller's recents log and prunes to the cap; every field is
---re-validated here. A missed call lights the home-screen Phone badge.
---@param source number
---@param payload { number?: string, name?: string, direction?: string, duration?: number }
---@return table
function actions.logCall(source, payload)
    if type(payload) ~= 'table' then payload = {} end
    local cid = player.getIdentifier(source)
    if not cid then return fail('contacts.playerNotFound', 'Player not found') end

    if not util.cooldown(cid, 'contacts:logCall', LOG_CALL_GAP_MS) then return fail('contacts.slowDown', 'Slow down') end

    local number = trim(payload.number)
    if number == '' then return fail('contacts.numberRequired', 'A number is required') end
    if #number > cfg.MaxPhoneLength then
        return fail('contacts.numberMustCharactersFewer', 'Number must be {n} characters or fewer', { n = cfg.MaxPhoneLength })
    end

    local direction = VALID_DIRECTIONS[payload.direction] and payload.direction or 'outgoing'
    local name = trim(payload.name):sub(1, cfg.MaxNameLength)

    local duration = tonumber(payload.duration) or 0
    if duration ~= duration or duration == math.huge or duration == -math.huge then duration = 0 end
    duration = lib.math.clamp(math.floor(duration), 0, 2147483647)

    local id = store.newId()
    local call = {
        number    = number,
        name      = name ~= '' and name or nil,
        direction = direction,
        duration  = duration,
        calledAt  = os.time(),
    }
    if not store.insertCall(id, cid, call) then return fail('contacts.failedLogCall', 'Failed to log call') end
    store.pruneCalls(cid, cfg.MaxRecents)

    -- One indexed missed-call count, not the seven-store snapshot: a logged call can only move
    -- the Phone badge.
    if direction == 'missed' then badges.pushApp(source, 'phone') end

    return ok(serializeCall({
        id        = id,
        number    = call.number,
        name      = call.name,
        direction = call.direction,
        duration  = call.duration,
        called_at = call.calledAt,
    }))
end

---Deletes one recents entry, scoped to its owner.
---@param source number
---@param payload { id?: string }
---@return table
function actions.deleteRecent(source, payload)
    if type(payload) ~= 'table' then payload = {} end
    local cid = player.getIdentifier(source)
    if not cid then return fail('contacts.playerNotFound', 'Player not found') end

    local id = type(payload.id) == 'string' and payload.id or ''
    if not store.deleteCall(id, cid) then return fail('contacts.callNotFound', 'Call not found') end
    return ok({ id = id })
end

---Wipe the caller's recents log. Scoped to their own citizenid; idempotent.
---@param source number
---@return table
function actions.clearRecents(source)
    local cid = player.getIdentifier(source)
    if not cid then return fail('contacts.playerNotFound', 'Player not found') end

    store.clearCalls(cid)
    return ok()
end

---Marks missed calls acknowledged and clears the home-screen Phone badge. Persisted via the
---`seen` column; idempotent.
---@param source number
---@return table
function actions.markCallsSeen(source)
    local cid = player.getIdentifier(source)
    if not cid then return fail('contacts.playerNotFound', 'Player not found') end

    store.markMissedSeen(cid)
    badges.pushApp(source, 'phone')
    return ok()
end

---Blocks a caller (by number) for the requesting player. The store normalises to bare digits
---and silently no-ops on garbage input.
---@param source number
---@param payload { number?: string }
---@return table
function actions.block(source, payload)
    if type(payload) ~= 'table' then payload = {} end
    local cid = player.getIdentifier(source)
    if not cid then return fail('contacts.playerNotFound', 'Player not found') end
    if not util.cooldown(cid, 'contacts:block', BLOCK_GAP_MS) then return fail('contacts.slowDown', 'Slow down') end
    if store.blockedCount(cid) >= MAX_BLOCKED then
        return fail('contacts.blockAtMostNumbers', 'You can block at most {n} numbers', { n = MAX_BLOCKED })
    end
    store.blockNumber(cid, payload.number)
    return ok({ blocked = true })
end

---Unblock a caller. Scoped to the requesting player's own block list; idempotent.
---@param source number
---@param payload { number?: string }
---@return table
function actions.unblock(source, payload)
    if type(payload) ~= 'table' then payload = {} end
    local cid = player.getIdentifier(source)
    if not cid then return fail('contacts.playerNotFound', 'Player not found') end
    if not util.cooldown(cid, 'contacts:block', BLOCK_GAP_MS) then return fail('contacts.slowDown', 'Slow down') end
    store.unblockNumber(cid, payload.number)
    return ok({ blocked = false })
end

---The requesting player's own block list, for the Blocked Contacts page. Read-only, and capped
---at the same ceiling the block action enforces so the list can never outgrow what they could
---have added.
---@param source number
---@return table
function actions.blockedList(source)
    local cid = player.getIdentifier(source)
    if not cid then return fail('contacts.playerNotFound', 'Player not found') end
    return ok({ blocked = store.listBlocked(cid, MAX_BLOCKED) })
end

---Whether a number is currently blocked by the requesting player. Read-only, scoped to their
---own block list.
---@param source number
---@param payload { number?: string }
---@return table
function actions.isBlocked(source, payload)
    if type(payload) ~= 'table' then payload = {} end
    local cid = player.getIdentifier(source)
    if not cid then return fail('contacts.playerNotFound', 'Player not found') end
    return ok({ blocked = store.isBlocked(cid, payload.number) })
end

return actions
