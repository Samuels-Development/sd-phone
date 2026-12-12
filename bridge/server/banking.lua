---@type table Framework detection (bridge.shared.framework): name ('qb'|'esx') + live core handle.
local framework = require 'bridge.shared.framework'
---@type table Money bridge (bridge.server.money): framework personal-account operations.
local money     = require 'bridge.server.money'
---@type table Player bridge (bridge.server.player): citizenid/identifier lookups from src.
---
---Identity here is ALWAYS read with getRealIdentifier, never getIdentifier: under unique phones
---(configs/uniqueandsim.lua) that one is rewrapped to return the acting SIM identity, and the
---resources called below key their records by citizenid.
local player    = require 'bridge.server.player'
---@type table|nil AI Core helpers (bridge.server.aicore); nil on every other framework.
local aicore    = framework.aicore and require 'bridge.server.aicore' or nil

---@type table Banking module; the table returned at end of file. Multi-banking adapter: reads and
---moves a player's personal bank balance through a dedicated provider path where one exists, else
---the framework bank account.
local banking = {}

-- Dedicated-path export shapes:
--   wasabi_banking : AddMoney/RemoveMoney(accountType, accountID, amount, source), GetAccountBalance(accountID, accountType), Transaction(identifier, reason, amount, type, account)
--   omes_banking   : AddBankMoney/RemoveBankMoney/GetBankBalance(source, amount, desc)
--   prism_banking  : AddBankingTransaction(source, type, amount, spendType, tax, name, desc)
--   tgg-banking    : GetPersonalAccountByPlayerId(source).balance (read only)
---@type string[] Banking resources, in detection-priority order.
local KNOWN = {
    'wasabi_banking', 'omes_banking', 'prism_banking', 'tgg-banking', 'okokBanking',
    'Renewed-Banking', 'qb-banking', 'esx_banking', 'qs-banking', 'fd_banking',
    'new_banking', 'ps-banking',
}

---@type table<string, boolean> Resources that store the personal balance in their own tables.
local OWN_TABLE = {
    okokBanking = true, ['tgg-banking'] = true,
    prism_banking = true, fd_banking = true,
}

---@type boolean, string|nil Detection-ran flag + cached provider name (nil = framework account).
local resolved, providerName = false, nil

---The active banking resource, resolved lazily and cached on first use. Nil when none is
---started; every operation then uses the framework bank account directly.
---@return string|nil
local function provider()
    if not resolved then
        for _, name in ipairs(KNOWN) do
            if GetResourceState(name) == 'started' then providerName = name; break end
        end
        resolved = true
        print(('^2[sd-phone:banking]^0 banking provider: ^3%s^0'):format(providerName or 'framework account'))
    end
    return providerName
end

-- `banking.name` reads through the lazy resolver.
setmetatable(banking, { __index = function(_, k) if k == 'name' then return provider() end end })

---True when the player's bank balance is the framework account; false for OWN_TABLE resources.
---@return boolean
function banking.balanceIsFramework()
    local name = provider()
    return not (name and OWN_TABLE[name])
end

---Runs a provider export call. False when the call errored or the provider returned false.
---@param fn function
---@return boolean
local function try(fn)
    local ok, res = pcall(fn)
    return ok and res ~= false
end

---The player's current bank balance. Read-only. Own-table providers are read through their
---exports; any miss, type surprise, or error falls through to the framework bank account.
---@param src number
---@return number
function banking.getBalance(src)
    local name = banking.name
    if name == 'wasabi_banking' then
        local id = player.getRealIdentifier(src)
        if id then
            local ok, bal = pcall(function() return exports.wasabi_banking:GetAccountBalance(id, 'bank') end)
            if ok and type(bal) == 'number' then return bal end
        end
    elseif name == 'omes_banking' then
        local ok, bal = pcall(function() return exports['omes_banking']:GetBankBalance(src) end)
        if ok and type(bal) == 'number' then return bal end
    elseif name == 'tgg-banking' then
        local ok, acc = pcall(function() return exports['tgg-banking']:GetPersonalAccountByPlayerId(src) end)
        if ok and type(acc) == 'table' and type(acc.balance) == 'number' then return acc.balance end
    elseif name == 'prism_banking' then
        local ok, accs = pcall(function() return exports['prism_banking']:GetBankAccounts(src) end)
        if ok and type(accs) == 'table' then
            for _, a in pairs(accs) do
                if type(a) == 'table' and type(a.balance) == 'number' then return a.balance end
            end
        end
    end
    return money.get(src, 'bank')
end

---@type table<number, { amount: number, minus: boolean, expires: number }[]> Phone-initiated
---movements awaiting their framework echo, so the generic Wallet logger can skip them.
local expected = {}

---Registers a movement about to hit the player's bank account.
---@param src number
---@param amount number
---@param minus boolean
local function expect(src, amount, minus)
    local list = expected[src]
    if not list then list = {} expected[src] = list end
    list[#list + 1] = { amount = math.floor(tonumber(amount) or 0), minus = minus, expires = GetGameTimer() + 3000 }
end

---Withdraws a registration made by `expect` when the announced movement never happened.
---@param src number
---@param amount number
---@param minus boolean
local function unexpect(src, amount, minus)
    local list = expected[src]
    if not list then return end
    local want = math.floor(tonumber(amount) or 0)
    for i = #list, 1, -1 do
        if list[i].amount == want and list[i].minus == minus then
            table.remove(list, i)
            return
        end
    end
end

---Consumes one matching expected movement; false means the change came from another script.
---@param src number
---@param amount number
---@param minus boolean
---@return boolean consumed
function banking.consumeExpected(src, amount, minus)
    local list = expected[src]
    if not list then return false end
    local now = GetGameTimer()
    for i = #list, 1, -1 do
        if list[i].expires < now then
            table.remove(list, i)
        elseif list[i].amount == amount and list[i].minus == minus then
            table.remove(list, i)
            return true
        end
    end
    return false
end

---Credit the player's bank account, falling back to the framework account when no provider path
---handles it. True when a path was taken without error; false when the framework fallback could not
---resolve the player or (ESX) the balance did not move.
---@param src number
---@param amount number
---@param reason? string
---@return boolean added
function banking.addMoney(src, amount, reason)
    amount = math.floor(tonumber(amount) or 0)
    if amount <= 0 then return false end

    expect(src, amount, false)
    local name = banking.name
    if name == 'wasabi_banking' then
        local id = player.getRealIdentifier(src)
        local viaProvider = id ~= nil and try(function() return exports.wasabi_banking:AddMoney('bank', id, amount, src) end)
        if viaProvider then
            try(function() return exports.wasabi_banking:Transaction(id, reason or 'Phone transfer', amount, 'deposit', 'personal') end)
            return true
        end
    elseif name == 'omes_banking' then
        if try(function() exports['omes_banking']:AddBankMoney(src, amount, reason or 'Phone transfer') end) then return true end
    elseif name == 'prism_banking' then
        if try(function() exports['prism_banking']:AddBankingTransaction(src, 'deposit', amount, 'phone', false, reason or 'Phone transfer', reason or '') end) then return true end
    end
    if money.add(src, 'bank', amount, reason) == false then
        unexpect(src, amount, false)
        return false
    end
    return true
end

---Debit the player's bank account, re-reading the balance to confirm the money moved. True only
---when it left the account; callers must not credit anyone on a false.
---@param src number
---@param amount number
---@param reason? string
---@return boolean removed
function banking.removeMoney(src, amount, reason)
    amount = math.floor(tonumber(amount) or 0)
    if amount <= 0 then return false end

    local before = banking.getBalance(src) or 0
    if before < amount then return false end

    expect(src, amount, true)

    local name = banking.name
    local viaProvider = false
    if name == 'wasabi_banking' then
        local id = player.getRealIdentifier(src)
        viaProvider = id ~= nil and try(function() return exports.wasabi_banking:RemoveMoney('bank', id, amount, src) end)
        if viaProvider then
            try(function() return exports.wasabi_banking:Transaction(id, reason or 'Phone transfer', amount, 'sent', 'personal') end)
        end
    elseif name == 'omes_banking' then
        viaProvider = try(function() exports['omes_banking']:RemoveBankMoney(src, amount, reason or 'Phone transfer') end)
    elseif name == 'prism_banking' then
        viaProvider = try(function() exports['prism_banking']:AddBankingTransaction(src, 'withdraw', amount, 'phone', false, reason or 'Phone transfer', reason or '') end)
    end

    if not viaProvider then
        if money.remove(src, 'bank', amount, reason) then return true end
        unexpect(src, amount, true)
        return false
    end

    if (banking.getBalance(src) or 0) >= before then
        unexpect(src, amount, true)
        return false
    end
    return true
end

---ESX offline credit. The raw write races ESX's own save of a session that is loading or dropping,
---so it runs under es_extended's WithPlayerPersistence export when that exists (it serialises with
---session load and player saves, and hands over the live xPlayer when one is connected); without
---it, a player found online is credited through xPlayer and only a missing one gets the raw write.
---@param identifier string
---@param amount number
---@return boolean ok
local function esxAddOffline(identifier, amount)
    local function write(xPlayer)
        if xPlayer then
            local acc = xPlayer.getAccount('bank')
            local before = acc and tonumber(acc.money)
            if not before then return false end
            pcall(xPlayer.addAccountMoney, 'bank', amount, 'Phone transfer')
            local after = xPlayer.getAccount('bank')
            return (after and tonumber(after.money) or before) > before
        end
        local ok, affected = pcall(function()
            return MySQL.update.await(
                "UPDATE users SET accounts = JSON_SET(accounts, '$.bank', JSON_EXTRACT(accounts, '$.bank') + ?) WHERE identifier = ?",
                { amount, identifier })
        end)
        return ok and (tonumber(affected) or 0) > 0
    end

    local ok, res = pcall(function()
        return exports.es_extended:WithPlayerPersistence(identifier, write)
    end)
    if ok then return res == true end
    if not tostring(res):find('No such export', 1, true) then return false end

    return write(framework.core.GetPlayerFromIdentifier(identifier))
end

---Best-effort credit to an offline character's framework bank account via a parameterized DB
---write against each framework's default schema (AI Core: its AddOfflineMoney export). True only
---when the credit landed.
---@param citizenid string
---@param amount number
---@return boolean ok
function banking.addOffline(citizenid, amount)
    if aicore then
        local charId = aicore.charId(citizenid)
        if not charId then return false end
        local result = aicore.await('AddOfflineMoney', charId, 'bank', math.floor(amount), 'Phone transfer')
        return aicore.succeeded(result)
    end
    if framework.qb then
        local ok, affected = pcall(function()
            return MySQL.update.await(
                "UPDATE players SET money = JSON_SET(money, '$.bank', JSON_EXTRACT(money, '$.bank') + ?) WHERE citizenid = ?",
                { amount, citizenid })
        end)
        return ok and (tonumber(affected) or 0) > 0
    elseif framework.name == 'esx' then
        return esxAddOffline(citizenid, amount)
    elseif framework.name == 'ox' then
        -- ox_core keeps balances in its own `accounts` table rather than on the character row;
        -- the character's default account is the one the phone treats as their bank.
        local ok, affected = pcall(function()
            return MySQL.update.await(
                'UPDATE accounts SET balance = balance + ? WHERE owner = ? AND isDefault = 1',
                { amount, tonumber(citizenid) })
        end)
        return ok and (tonumber(affected) or 0) > 0
    elseif framework.name == 'nd' then
        -- charid is an INT column, so the identifier has to go back to a number: passed as the
        -- string the phone carries it as, the row never matches and the credit silently vanishes.
        local ok, affected = pcall(function()
            return MySQL.update.await(
                'UPDATE nd_characters SET bank = bank + ? WHERE charid = ?',
                { amount, tonumber(citizenid) })
        end)
        return ok and (tonumber(affected) or 0) > 0
    end
    return false
end

---Best-effort: mirrors a phone transfer into the active banking resource's own transaction log.
---Failures are swallowed; providers without a personal-log export are skipped.
---@param src number
---@param label string
---@param amount number positive magnitude
---@param isCredit boolean
function banking.logToResource(src, label, amount, isCredit)
    local name = banking.name
    if name == 'esx_banking' then
        try(function() exports['esx_banking']:logTransaction(src, label, isCredit and 'DEPOSIT' or 'WITHDRAW', amount) end)
    elseif name == 'qb-banking' then
        local cid = player.getRealIdentifier(src)
        try(function() exports['qb-banking']:CreateBankStatement(src, cid, amount, label, isCredit and 'deposit' or 'withdraw', 'player') end)
    elseif name == 'okokBanking' then
        local cid = player.getRealIdentifier(src)
        try(function() exports['okokBanking']:AddTransaction(cid, { type = isCredit and 'deposit' or 'withdraw', amount = amount, reason = label }, src) end)
    elseif name == 'omes_banking' then
        try(function() exports['omes_banking']:LogCustomTransaction(src, isCredit and 'deposit' or 'withdraw', amount, label) end)
    end
end

return banking
