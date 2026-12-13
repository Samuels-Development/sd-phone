---@type table Authoritative call-routing handlers (server.calls.actions).
local actions = require 'server.calls.actions'
---@type table Player bridge (bridge.server.player): server-id to citizenid resolution for the exports.
local player  = require 'bridge.server.player'
---@type table Shared server helpers (server.util): response envelopes + trim.
local util    = require 'server.util'
local ok, fail, trim = util.ok, util.fail, util.trim
---@type table Boot reporter (server.boot): deferred setup warnings.
local boot    = require 'server.boot'
---@type table sd-phone config root (configs/config.lua): Phone.WarnAboutTurn.
local config  = require 'configs.config'
---@type table Shared ICE provisioning (server.voice.ice): whether any TURN relay is configured.
local ice     = require 'server.voice.ice'
---@type table Cloudflare TURN usage cap (server.voice.turncap): its boot warning.
local turncap = require 'server.voice.turncap'

-- TURN is optional: video calls connect directly over STUN whenever both players' networks allow it.
-- The relay only carries the pairs that cannot (carrier-grade NAT, hotspots, strict networks), and
-- without it those calls read as a bug rather than a setup gap: call connects, self-view works, the
-- peer's pane stays black. Hence a reminder, not an error.
local hasTurn = ice.cloudflareConfigured() or GetConvar('sd_phone_turn_url', '') ~= ''
if config.Phone.WarnAboutTurn ~= false and not hasTurn then
    boot.warn('^3[sd-phone]^0 no TURN relay set (optional): video calls connect directly for most players, but players on strict networks (carrier-grade NAT, hotspots) will see a black picture.')
    boot.warn('^3[sd-phone]^0 to cover them, set sd_cf_turn_token_id + sd_cf_turn_api_token (free tier, see the docs), or set WarnAboutTurn = false in configs/phone.lua to hide this.')
end

-- A fixed username and password is handed to every player's browser, where it can be copied and
-- used from anywhere to push traffic through the owner's relay.
if ice.fixedRelayShared() then
    boot.warn('^3[sd-phone]^0 sd_phone_turn_username/credential is one TURN login shared by every player and can be copied out of the game. Use sd_phone_turn_secret (coturn static-auth-secret) instead.')
end

-- Cloudflare has no hard cap of its own, so a relay with nothing reading its usage can bill past
-- the free allowance.
local capWarning = turncap.bootWarning(ice.cloudflareConfigured())
if capWarning then boot.warn(capWarning) end

-- Authoritative call callbacks: thin delegates into server.calls.actions.
lib.callback.register('sd-phone:server:call:dial', function(src, payload) return actions.dial(src, payload) end)
lib.callback.register('sd-phone:server:call:accept', function(src, payload) return actions.accept(src, payload) end)
lib.callback.register('sd-phone:server:call:decline', function(src, payload) return actions.decline(src, payload) end)
lib.callback.register('sd-phone:server:call:hangup', function(src, payload) return actions.hangup(src, payload) end)
lib.callback.register('sd-phone:server:call:add', function(src, payload) return actions.addCall(src, payload) end)
lib.callback.register('sd-phone:server:call:current', function(src) return actions.current(src) end)

---Speakerphone toggle from the call UI (fire-and-forget): joins nearby players into the call
---channel while on, drops them when off.
RegisterNetEvent('sd-phone:server:call:speaker', function(on)
    actions.setSpeaker(source, on == true)
end)

-- Video calling: the ICE config is request/response; the rest are one-way signaling relays.
lib.callback.register('sd-phone:server:call:video:config', function(src) return actions.iceConfig(src) end)
RegisterNetEvent('sd-phone:server:call:video:request', function() actions.videoRequest(source) end)
RegisterNetEvent('sd-phone:server:call:video:accept',  function() actions.videoAccept(source) end)
RegisterNetEvent('sd-phone:server:call:video:stop',    function() actions.videoStop(source) end)
RegisterNetEvent('sd-phone:server:call:video:signal',  function(payload) actions.videoSignal(source, payload) end)

---Ends any call a player was in when they disconnect.
AddEventHandler('playerDropped', function()
    actions.onDrop(source)
end)

---@type table Framework detection (bridge.shared.framework): which unload event to listen for.
local framework = require 'bridge.shared.framework'
---@type string|nil The framework's server event for a character logging out without disconnecting.
local UNLOAD_EVENT = framework.qb and 'QBCore:Server:OnPlayerUnload'
    or ({ esx = 'esx:playerLogout', ox = 'ox:playerLogout', nd = 'ND:characterUnloaded' })[framework.name]

-- A character logout fires no playerDropped, so without this a player who switches character
-- mid-ring stays in the call and everyone they were ringing keeps ringing.
if UNLOAD_EVENT then
    AddEventHandler(UNLOAD_EVENT, function(src)
        src = tonumber(src)
        if src then actions.onDrop(src) end
    end)
end

---@type integer Bound on how many export-supplied recipients are scanned.
local MAX_MEMBER_SCAN = 64
---@type integer Cap on an export-supplied group-call display name.
local MAX_DISPLAY_NAME = 40

---A player's live call snapshot from actions.current, unwrapped to the data table or nil when
---they aren't in a call or pending ring.
---@param source any acting player's server id
---@return table|nil
local function currentFor(source)
    if type(source) ~= 'number' then return nil end
    local res = actions.current(source)
    if type(res) == 'table' and res.success then return res.data end
    return nil
end

---Starts a 1:1 call on a player's behalf from another resource. Delegates to actions.dial with
---the full player-originated validation and returns the dial envelope.
---@param source number acting caller's server id
---@param number string|number the number to dial
---@return table
exports('startCall', function(source, number)
    if type(source) ~= 'number' then return fail('calls.invalidSource', 'Invalid source') end
    return actions.dial(source, { number = number })
end)

---Rings several players at once on a caller's behalf from another resource. Server ids resolve
---to citizenids, the scan is bounded, and the display name is trimmed and capped.
---@param source number acting caller's server id
---@param targetSources number[] recipient server ids
---@param displayName string what the caller sees they're calling (e.g. 'Police')
---@param displayNumber? string|number
---@return table
exports('startGroupCall', function(source, targetSources, displayName, displayNumber)
    if type(source) ~= 'number' then return fail('calls.invalidSource', 'Invalid source') end
    if type(targetSources) ~= 'table' then return fail('calls.noRecipients', 'No recipients') end

    local name = trim(displayName)
    if name == '' then return fail('calls.noDisplayName', 'No display name') end
    if #name > MAX_DISPLAY_NAME then name = name:sub(1, MAX_DISPLAY_NAME) end

    local targets = {}
    for i = 1, math.min(#targetSources, MAX_MEMBER_SCAN) do
        local tsrc = tonumber(targetSources[i])
        local tcid = tsrc and player.getIdentifier(tsrc)
        if tcid then targets[#targets + 1] = { src = tsrc, cid = tcid } end
    end
    if #targets == 0 then return fail('calls.noOneAvailableRightNow', 'No one is available right now') end

    return actions.callGroup(source, targets, name, displayNumber)
end)

---Reads a player's live call from their own perspective: { channel, phase, number, name,
---elapsed }, or nil when they aren't in a call or pending ring. Read-only.
---@param source number player server id
---@return table|nil
exports('getCurrentCall', function(source)
    return currentFor(source)
end)

---Whether a player is currently in a call or pending ring. Boolean shorthand over
---getCurrentCall.
---@param source number player server id
---@return boolean
exports('isInCall', function(source)
    return currentFor(source) ~= nil
end)

---Ends whatever call a player is in, on their behalf. Resolves the player's own channel and
---hangs up through actions.hangup. Idempotent.
---@param source number player server id
---@return table { success: boolean, message?: string }
exports('endCallFor', function(source)
    if type(source) ~= 'number' then return fail('calls.invalidSource', 'Invalid source') end
    local call = currentFor(source)
    if not call then return ok() end
    return actions.hangup(source, { channel = call.channel })
end)

RegisterNetEvent('sd-phone:server:call:record:start', function() actions.recordStart(source) end)
RegisterNetEvent('sd-phone:server:call:record:stop',  function() actions.recordStop(source) end)
