---@type table sd-phone config root (configs/config.lua).
local config = require 'configs.config'
---@type table Notify bridge (bridge.client.notify): refusals shown outside the store page.
local notify = require 'bridge.client.notify'
---@type table Locale (bridge.shared.locale): the labels drawn in the world.
local locale = require 'bridge.shared.locale'

---@type table Phone store module; the table returned at end of file. The clerks of the case stores
---(client.casestore) also sell the phone items themselves: a page listing every phone on sale with
---its inventory picture and price. What is sold, for how much and whether the buyer is at a store
---are the server's to say (server.phonestore).
local phonestore = {}

---@type table Phone store config (config.PhoneStore).
local CFG <const> = config.PhoneStore or {}
---@type boolean The phone store rides on the case stores, so it is off when they are.
phonestore.ENABLED = CFG.Enabled ~= false and (config.Cases or {}).Enabled ~= false

---@type boolean whether the page is up
local open = false
---@type boolean whether an open is waiting on the server
local opening = false

---Opens the phone store's page. The server refuses away from every store.
function phonestore.open()
    if not phonestore.ENABLED or open or opening then return end
    opening = true

    if exports[GetCurrentResourceName()]:isOpen() then exports[GetCurrentResourceName()]:close() end
    local res = lib.callback.await('sd-phone:server:phonestore:state', false)
    opening = false
    if type(res) ~= 'table' or res.success ~= true or type(res.data) ~= 'table' then
        notify.show(type(res) == 'table' and res.message or locale.t('phonestore.closed', 'The phone store is closed right now'), 'error')
        return
    end

    open = true
    SetNuiFocus(true, true)
    SetNuiFocusKeepInput(false)
    SendNUIMessage({ action = 'sd-phone:phonestore:open', data = res.data })
end

---Closes the page.
---@param tellPage boolean|nil whether the page still needs telling (it does not when it asked)
function phonestore.close(tellPage)
    if not open then return end
    open = false
    SetNuiFocus(false, false)
    if tellPage then SendNUIMessage({ action = 'sd-phone:phonestore:close' }) end
end

---Whether the phone store's page is up on this client.
---@return boolean
function phonestore.isOpen()
    return open
end

---NUI callback: buys the phone the page names.
---@param data table { item, account }
---@param cb fun(res: table)
RegisterNUICallback('sd-phone:phonestore:buy', function(data, cb)
    if not open then
        cb({ success = false })
        return
    end
    data = type(data) == 'table' and data or {}
    cb(lib.callback.await('sd-phone:server:phonestore:buy', false, { item = data.item, account = data.account }) or { success = false })
end)

---NUI callback: the page was left.
RegisterNUICallback('sd-phone:phonestore:close', function(_, cb)
    phonestore.close(false)
    cb({ ok = true })
end)

---Public export: opens the phone store for a script that has its own way in -
---exports['sd-phone']:openPhoneStore(). Nothing is sold away from every store.
exports('openPhoneStore', function()
    CreateThread(phonestore.open)
end)

---Public export: closes the phone store's page if this player has it open -
---exports['sd-phone']:closePhoneStore().
---@return boolean closed false when it was not open
exports('closePhoneStore', function()
    if not open then return false end
    phonestore.close(true)
    return true
end)

AddEventHandler('onResourceStop', function(resource)
    if resource == GetCurrentResourceName() and open then SetNuiFocus(false, false) end
end)

return phonestore
