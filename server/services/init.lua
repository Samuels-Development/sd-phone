---@type table Boot reporter (server.boot): one console summary instead of per-module prints.
local boot = require 'server.boot'

---@type table Services prefs store (server.services.store): per-(character, job) toggle rows.
local store     = require 'server.services.store'
---@type table Company inbox store (server.services.msgstore): shared (job, customer) message rows.
local msgstore  = require 'server.services.msgstore'
---@type table Saved-jobs store (server.services.jobstore): multijob list, job offers, pending fires.
local jobstore  = require 'server.services.jobstore'
---@type table Business-invoices store (server.services.invoicestore): the phone_service_invoices rows.
local invoicestore = require 'server.services.invoicestore'
---@type table Authoritative Services handlers (server.services.actions): directory, money, roster, inbox.
local actions   = require 'server.services.actions'
---@type table Jobs-tab handlers (server.services.jobs): saved-job list/switch/remove + offer accept/decline.
local jobs      = require 'server.services.jobs'
---@type table Business-invoices handlers (server.services.invoices): create/list/cancel/received/pay.
local invoices  = require 'server.services.invoices'
---@type table Framework detection (bridge.shared.framework): name is 'qb' or 'esx'.
local framework = require 'bridge.shared.framework'
---@type table Shared server helpers (server.util): the { success, message? } envelope constructors.
local util      = require 'server.util'

-- Schema bootstrap for the prefs, inbox, and saved-jobs tables.
CreateThread(function()
    local ok, err = pcall(function()
        store.ensureSchema()
        msgstore.ensureSchema()
        jobstore.ensureSchema()
        invoicestore.ensureSchema()
    end)
    if not ok then
        boot.schemaFailed('services', err)
        return
    end
    boot.schemaReady()

    -- Players already loaded when the resource (re)starts never fire the load event again.
    for _, id in ipairs(GetPlayers()) do
        local ok, rerr = pcall(actions.reconcileJobs, tonumber(id))
        if not ok then print(('^1[sd-phone:services]^0 reconcile of player %s failed: %s'):format(id, tostring(rerr))) end
    end
end)

-- Reconciles phone-managed offline job changes when a player loads in (actions.reconcileJobs).
-- framework.qb covers QBox as well, which fires the same QBCore load event.
if framework.qb then
    AddEventHandler('QBCore:Server:PlayerLoaded', function(pl)
        local src = pl and pl.PlayerData and pl.PlayerData.source
        if src then SetTimeout(1500, function() actions.reconcileJobs(src) end) end
    end)
elseif framework.name == 'esx' then
    AddEventHandler('esx:playerLoaded', function(playerId)
        if playerId then SetTimeout(1500, function() actions.reconcileJobs(playerId) end) end
    end)
elseif framework.name == 'ox' then
    AddEventHandler('ox:playerLoaded', function(playerId)
        if playerId then SetTimeout(1500, function() actions.reconcileJobs(playerId) end) end
    end)
elseif framework.name == 'nd' then
    AddEventHandler('ND:characterLoaded', function(character)
        local src = character and character.source
        if src then SetTimeout(1500, function() actions.reconcileJobs(src) end) end
    end)
end

---Refreshes a disconnecting player's company rosters.
AddEventHandler('playerDropped', function()
    actions.onPlayerDropped(source)
end)

-- Authoritative NUI-facing callbacks: thin delegates into server.services.actions.
lib.callback.register('sd-phone:server:services:directory', function(src) return actions.directory(src) end)
lib.callback.register('sd-phone:server:services:setDuty', function(src, payload) return actions.setDuty(src, payload) end)
lib.callback.register('sd-phone:server:services:setJobCalls', function(src, payload) return actions.setJobCalls(src, payload) end)
lib.callback.register('sd-phone:server:services:setJobMessages', function(src, payload) return actions.setJobMessages(src, payload) end)
lib.callback.register('sd-phone:server:services:deposit', function(src, payload) return actions.deposit(src, payload) end)
lib.callback.register('sd-phone:server:services:withdraw', function(src, payload) return actions.withdraw(src, payload) end)
lib.callback.register('sd-phone:server:services:hire', function(src, payload) return actions.hire(src, payload) end)
lib.callback.register('sd-phone:server:services:fire', function(src, payload) return actions.fire(src, payload) end)
lib.callback.register('sd-phone:server:services:promote', function(src, payload) return actions.promote(src, payload) end)
lib.callback.register('sd-phone:server:services:demote', function(src, payload) return actions.demote(src, payload) end)
lib.callback.register('sd-phone:server:services:quit', function(src) return actions.quit(src) end)
lib.callback.register('sd-phone:server:services:callCompany', function(src, payload) return actions.callCompany(src, payload) end)
lib.callback.register('sd-phone:server:services:inbox', function(src) return actions.inbox(src) end)
lib.callback.register('sd-phone:server:services:markRead', function(src, payload) return actions.markThreadRead(src, payload) end)
lib.callback.register('sd-phone:server:services:messageCompany', function(src, payload) return actions.messageCompany(src, payload) end)
lib.callback.register('sd-phone:server:services:replyCompany', function(src, payload) return actions.replyCompany(src, payload) end)

-- Jobs tab (multi-job) callbacks: thin delegates into server.services.jobs.
lib.callback.register('sd-phone:server:services:listJobs', function(src) return jobs.list(src) end)
lib.callback.register('sd-phone:server:services:switchJob', function(src, payload) return jobs.switch(src, payload) end)
lib.callback.register('sd-phone:server:services:removeJob', function(src, payload) return jobs.remove(src, payload) end)
lib.callback.register('sd-phone:server:services:acceptInvite', function(src, payload) return jobs.accept(src, payload) end)
lib.callback.register('sd-phone:server:services:declineInvite', function(src, payload) return jobs.decline(src, payload) end)

-- Business invoicing callbacks: thin delegates into server.services.invoices.
lib.callback.register('sd-phone:server:services:invoices:list', function(src) return invoices.list(src) end)
lib.callback.register('sd-phone:server:services:invoices:create', function(src, payload) return invoices.create(src, payload) end)
lib.callback.register('sd-phone:server:services:invoices:cancel', function(src, payload) return invoices.cancel(src, payload) end)
lib.callback.register('sd-phone:server:services:invoices:received', function(src) return invoices.received(src) end)
lib.callback.register('sd-phone:server:services:invoices:pay', function(src, payload) return invoices.pay(src, payload) end)

-- Person-to-person invoicing (the Wallet's Invoices tab): same engine, job NULL.
lib.callback.register('sd-phone:server:banking:invoices:create', function(src, payload) return invoices.personalCreate(src, payload) end)
lib.callback.register('sd-phone:server:banking:invoices:sent', function(src) return invoices.personalSent(src) end)
lib.callback.register('sd-phone:server:banking:invoices:cancel', function(src, payload) return invoices.personalCancel(src, payload) end)

---Public export: exports['sd-phone']:getCompanyDirectory(). Returns the configured company
---directory rows in config order, as a fresh array each call.
---@return table[] companies
exports('getCompanyDirectory', function()
    return actions.companyList()
end)

---Public export: exports['sd-phone']:messageCompany(source, payload). Sends a customer message
---{ job, kind?, body, mediaUrl?, wpCode?, wpSub? } to a company; returns { success, message? }.
---@param source number acting player's server id (the sender's identity resolves from it)
---@param payload table
---@return { success: boolean, message?: string }
exports('messageCompany', function(source, payload)
    if type(source) ~= 'number' then return util.fail('services.playerNotFound', 'Player not found') end
    local result = actions.messageCompany(source, payload)
    return { success = result.success == true, message = result.message }
end)

---Public export: exports['sd-phone']:fireEmployee(citizenid, job). Fires a character from a job
---the way the Services app does and drops it from their phone job list; no permission checks.
---@param citizenid string framework character id (citizenid on QBCore/QBox, identifier on ESX)
---@param jobName string framework job name
---@return boolean fired false when they hold no such job, or an online fire was refused
exports('fireEmployee', function(citizenid, jobName)
    if type(citizenid) ~= 'string' or citizenid == '' then return false end
    if type(jobName) ~= 'string' or jobName == '' then return false end
    return actions.fireEmployee(citizenid, jobName)
end)
