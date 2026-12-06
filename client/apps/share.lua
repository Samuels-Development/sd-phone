---The reusable ShareSheet's "who's nearby" query. Thin forward into server/share, which reads
---player distances server-side.
RegisterNUICallback('sd-phone:share:nearby', function(_, cb)
    cb(lib.callback.await('sd-phone:server:share:nearby', false) or { success = false, data = { targets = {} } })
end)

---Server push: an incoming AirShare request; relays it to the NUI's accept/decline popup and,
---when the phone is closed, surfaces a notification.
---@param data table { kind, fromName, ... } request from server/share/core.lua
RegisterNetEvent('sd-phone:client:airshare:request', function(data)
    SendNUIMessage({ action = 'sd-phone:airshare', data = data })

    local ok, open = pcall(function() return exports['sd-phone']:isOpen() end)
    if ok and not open then
        -- (an image another resource shares names itself: "12 Grove St - floor plan")
        local what = (data and data.kind == 'image' and type(data.title) == 'string' and data.title)
            or ('a %s'):format((data and data.kind == 'voice') and 'voice memo' or (data and data.kind == 'image') and 'photo' or 'contact')
        SendNUIMessage({ action = 'sd-phone:notification', data = {
            app   = 'phone',
            title = 'AirShare',
            body  = ('%s wants to share %s. Open your phone to respond.'):format((data and data.fromName) or 'Someone', what),
        } })
    end
end)

---Server push: a pending AirShare ended without this player's answer (it expired, or its sender
---left); takes its accept/decline popup off the phone.
---@param id string request id from server/share/core.lua
RegisterNetEvent('sd-phone:client:airshare:closed', function(id)
    SendNUIMessage({ action = 'sd-phone:airshare:closed', data = { id = id } })
end)

---Accept or decline a pending AirShare. Thin forward into server/share.
RegisterNUICallback('sd-phone:airshare:respond', function(payload, cb)
    cb(lib.callback.await('sd-phone:server:airshare:respond', false, payload) or { success = false })
end)
