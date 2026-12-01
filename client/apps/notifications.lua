---@type {enabled: fun(id: string): boolean} App id registry (client.appids): apps configs/apps.lua switched off.
local appIds = require 'client.appids'

---Shows one iOS-style banner in the React app; drops anything without a table payload and a string
---title, and any non-emergency banner for an app disabled in configs/apps.lua. The NUI applies
---`requireInstalledApp` against the active device's installed-app list.
---@param data table notification payload: app, image, title (required), body, time, appId, emergency, requireInstalledApp
local function push(data)
    if type(data) ~= 'table' or type(data.title) ~= 'string' then return end
    local target = data.appId or data.app
    if target and not data.emergency and not appIds.enabled(target) then return end
    SendNUIMessage({ action = 'sd-phone:notification', data = data })
end

---Landing point for every server banner; shape-checked by push. Banners sent through sd-phone's own
---fan-out arrive `gated`: the server already checked this player carries a phone. Another resource
---triggering this event directly skips that gate, so its banners still ask once before showing.
---Emergency alerts reach players with no phone either way.
---@param data table notification payload
RegisterNetEvent('sd-phone:client:notify', function(data)
    if type(data) == 'table' and not data.emergency and not data.gated
        and not lib.callback.await('sd-phone:server:carriesPhone', false) then
        return
    end
    push(data)
end)

---Client-side direct banner for scripts on this machine:
---exports['sd-phone']:showNotification({ title = '...', body = '...' }).
exports('showNotification', push)

-- Home-screen badges: server-computed unread counts; snapshot on phone open, pushes on change.

---Server push: a fresh badge snapshot (counts changed); relay it unchanged.
---@param snap table per-app unread counts
RegisterNetEvent('sd-phone:client:badges', function(snap)
    SendNUIMessage({ action = 'sd-phone:badges', data = snap })
end)

---Server push: one app's count changed; relay it as a patch the store merges over the rest.
---@param patch table single-entry { [appId] = count }
RegisterNetEvent('sd-phone:client:badgePatch', function(patch)
    SendNUIMessage({ action = 'sd-phone:badges:patch', data = patch })
end)

---React to server: badge snapshot fetched on phone open, with a zeroed fallback.
RegisterNUICallback('sd-phone:badges:get', function(_, cb)
    local snap = lib.callback.await('sd-phone:server:badges:get', false)
    cb(snap or { messages = 0, phone = 0 })
end)

---React to server: the Phone app opened - acknowledges missed calls.
RegisterNUICallback('sd-phone:calls:seen', function(_, cb)
    local result = lib.callback.await('sd-phone:server:calls:seen', false)
    cb(result or { success = false })
end)

---/phonenotif [app] - fires a sample banner; the optional first arg picks the app icon.
RegisterCommand('phonenotif', function(_, args)
    local app = args[1] or 'messages'
    push({
        app   = app,
        title = 'Notification',
        body  = 'This is a test notification 👋  Tap to open, or swipe up to dismiss.',
        time  = 'now',
        appId = app,
    })
end, false)
