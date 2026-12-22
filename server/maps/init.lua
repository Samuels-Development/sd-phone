---@type table Boot reporter (server.boot): one console summary instead of per-module prints.
local boot = require 'server.boot'

---@type table Maps persistence layer (server.maps.store): one JSON row per citizenid.
local store   = require 'server.maps.store'
---@type table Authoritative Maps handlers (server.maps.actions): sanitize + cap + scope.
local actions = require 'server.maps.actions'
---@type table AirShare core (server.share.core): per-kind delivery handler registry.
local share   = require 'server.share.core'

-- Delivery handler for accepted pin AirShares.
share.registerHandler('pin', actions.deliverShare)

---Bootstraps the pins schema once at boot.
CreateThread(function()
    local ok, err = pcall(store.ensureSchema)
    if not ok then
        boot.schemaFailed('maps', err)
        return
    end
    boot.schemaReady()
end)

-- NUI callbacks: thin delegates into server.maps.actions.
lib.callback.register('sd-phone:server:maps:list', function(src)
    return actions.list(src)
end)

lib.callback.register('sd-phone:server:maps:save', function(src, payload)
    return actions.save(src, payload)
end)

lib.callback.register('sd-phone:server:maps:sharePin', function(src, payload)
    payload = type(payload) == 'table' and payload or {}
    return actions.requestShare(src, payload.target, payload)
end)

---/mapcal - map calibration helper: teleports the admin through the calibration spots and arms the
---Maps capture banner. Registered HERE, restricted, because the restricted flag is only enforced
---on a server command: as a client command any player could type it and teleport anywhere (out
---of cuffs, a cell or a scene). Needs the command.mapcal ace.
RegisterCommand('mapcal', function(src)
    if src == 0 then return end
    TriggerClientEvent('sd-phone:client:maps:calibrateNext', src)
end, true)
