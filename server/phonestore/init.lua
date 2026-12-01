---@type table sd-phone config root (configs/config.lua).
local config = require 'configs.config'
---@type table Server util (server.util): the ok / fail envelopes.
local util = require 'server.util'
---@type table Player bridge (bridge.server.player): the caller's character id.
local player = require 'bridge.server.player'
---@type table Banking bridge (bridge.server.banking): the bank balance and a charge to it.
local bank = require 'bridge.server.banking'
---@type table Money bridge (bridge.server.money): the cash in the buyer's pockets and a charge to it.
local money = require 'bridge.server.money'
---@type table Wallet actions (server.banking.actions): the purchase in the Wallet app's history.
local wallet = require 'server.banking.actions'
---@type table Inventory bridge (bridge.server.inventory): room for the phone, and handing it over.
local inventory = require 'bridge.server.inventory'
---@type table Phone kinds (shared.phonefold): whether an item folds and which design it is.
local phonefold = require 'shared.phonefold'

-- The phone store: the case stores' clerks also sell the phone items themselves
-- (configs/phonestore.lua). The client only ever names an item; what it costs, whether it is sold
-- and whether the buyer stands at a store are all decided here.

---@type table Phone store config (config.PhoneStore): the switch and the prices.
local CFG <const> = config.PhoneStore or {}
---@type table Cases config (config.Cases): the stores the clerks stand at.
local CASES <const> = config.Cases or {}
---@type boolean The phone store rides on the case stores, so it is off when they are.
local ENABLED <const> = CFG.Enabled ~= false and CASES.Enabled ~= false
---@type number Metres from a clerk within which a phone can be bought (the case stores' own reach).
local RADIUS <const> = math.max(2.0, tonumber(CASES.Radius) or 8.0)

---@type string[] What a phone can be paid from, in the order the store offers them.
local ACCOUNTS <const> = {}
---@type table<string, boolean> The same, by name.
local PAYS <const> = {}
for _, name in ipairs(type(CFG.Accounts) == 'table' and CFG.Accounts or { CFG.Account or 'bank' }) do
    if (name == 'bank' or name == 'cash') and not PAYS[name] then
        ACCOUNTS[#ACCOUNTS + 1] = name
        PAYS[name] = true
    end
end
if #ACCOUNTS == 0 then
    ACCOUNTS[1] = 'bank'
    PAYS.bank = true
end

---@type integer, integer A character's purchases are budgeted: this many inside this many ms.
local BUY_PER_WINDOW <const>, BUY_WINDOW <const> = 6, 10000
---@type table<string, boolean> Characters with a purchase in flight. A charge can yield (ox accounts,
---banking resources), and a second request arriving in that gap must not be weighed against the
---same balance and the same free space.
local buying <const> = {}

---@type table[] Every phone on sale, in configs/phone.lua Items order: { item, label, color, kind, price }
local CATALOG <const> = {}
---@type table<string, table> Item name -> its CATALOG entry.
local BY_ITEM <const> = {}

---What a phone item is called when its entry gives no label of its own.
---@param entry table a configs/phone.lua Items entry
---@param kind string 'classic' | 'slate' | 'fold' | 'slatefold'
---@return string label
local function labelOf(entry, kind)
    if entry.label then return entry.label end
    local word = tostring(entry.color or 'phone'):gsub('_', ' '):gsub('^%l', string.upper)
    if kind == 'fold' then return ('Foldable %s Phone'):format(word) end
    if kind == 'slate' then return ('%s Slate Phone'):format(word) end
    if kind == 'slatefold' then return ('Foldable %s Slate Phone'):format(word) end
    return word .. ' Phone'
end

if ENABLED then
    local prices, single = CFG.Prices or {}, CFG.Items or {}
    for _, entry in ipairs((config.Phone or {}).Items or {}) do
        if entry.item and entry.color then
            local slate = phonefold.look(entry) == 'slate'
            local fold = entry.fold == true
            local kind = slate and (fold and 'slatefold' or 'slate') or (fold and 'fold' or 'classic')
            local price = single[entry.item]
            if price == nil then price = prices[kind] end
            price = tonumber(price)
            if price and price >= 0 and not BY_ITEM[entry.item] then
                local row = { item = entry.item, label = labelOf(entry, kind), color = entry.color, kind = kind, price = math.floor(price) }
                CATALOG[#CATALOG + 1] = row
                BY_ITEM[entry.item] = row
            end
        end
    end
end

---The store a player is standing at.
---@param src number player server id
---@return table? shop the configs/cases.lua Stores entry, or nil away from all of them
local function storeOf(src)
    local ped = GetPlayerPed(src)
    if not ped or ped == 0 then return nil end
    local here = GetEntityCoords(ped)
    for _, shop in ipairs(CASES.Stores or {}) do
        local at = shop.coords
        if at and #(here - vector3(at.x, at.y, at.z)) <= RADIUS then return shop end
    end
    return nil
end

---What a player has in one of the accounts a phone is paid from.
---@param src number player server id
---@param account string 'bank' or 'cash'
---@return number
local function has(src, account)
    if account == 'cash' then return math.floor(tonumber(money.get(src, 'cash')) or 0) end
    return bank.getBalance(src) or 0
end

---Takes a phone's price out of an account. False when it did not leave.
---@param src number player server id
---@param account string 'bank' or 'cash'
---@param amount integer
---@return boolean
local function charge(src, account, amount)
    if account == 'cash' then
        return has(src, 'cash') >= amount and money.remove(src, 'cash', amount, 'phone-store') and true or false
    end
    return bank.removeMoney(src, amount, 'phone-store')
end

---Puts a price back where it was taken from, when the phone could not be handed over.
---@param src number player server id
---@param account string 'bank' or 'cash'
---@param amount integer
local function refund(src, account, amount)
    if account == 'cash' then
        money.add(src, 'cash', amount, 'phone-store-refund')
    else
        bank.addMoney(src, amount, 'phone-store-refund')
    end
end

---What the store's page opens with: the catalogue, what a phone can be paid from and what the
---caller has in each.
---@param src number player server id
---@return table envelope { store, balance, cash, accounts, phones }
lib.callback.register('sd-phone:server:phonestore:state', function(src)
    if not ENABLED or #CATALOG == 0 then return util.fail('phonestore.disabled', 'No phones are sold here') end
    if not player.getIdentifier(src) then return util.fail('common.playerNotFound', 'Player not found') end
    local shop = storeOf(src)
    if not shop then return util.fail('phonestore.notAtStore', 'You need to be at a phone store') end
    return util.ok({
        store    = shop.name or false,
        balance  = has(src, 'bank'),
        cash     = has(src, 'cash'),
        accounts = ACCOUNTS,
        phones   = CATALOG,
    })
end)

---Charges for one phone and hands it over; the price goes back when the item cannot be given.
---@param src number player server id
---@param cid string the buyer's character id
---@param row table the phone's CATALOG entry
---@param account string 'bank' or 'cash', already checked against what the store takes
---@return table envelope { balance, cash, account, item, label, price }
local function sell(src, cid, row, account)
    if not inventory.canCarry(src, row.item, 1) then return util.fail('phonestore.noRoom', 'You have no room to carry that') end
    if row.price > 0 and not charge(src, account, row.price) then
        if account == 'cash' then return util.fail('phonestore.insufficientCash', 'Not enough cash on you') end
        return util.fail('phonestore.insufficientFunds', 'Not enough money in the bank')
    end
    if inventory.add(src, row.item, 1) ~= true then
        if row.price > 0 then refund(src, account, row.price) end
        return util.fail('phonestore.noRoom', 'You have no room to carry that')
    end

    if row.price > 0 and account == 'bank' then
        wallet.addExternal(cid, { label = row.label, amount = -row.price, category = 'shopping' })
    end
    return util.ok({
        balance = has(src, 'bank'),
        cash    = has(src, 'cash'),
        account = account,
        item    = row.item,
        label   = row.label,
        price   = row.price,
    })
end

---Buys one phone from the bank or with cash and puts the item in the buyer's pockets. Everything
---that decides the sale is the server's: the item has to be in the catalogue, its price is the
---catalogue's, the way of paying has to be one the store takes, and the buyer has to stand at a store.
---@param src number player server id
---@param payload any { item, account? }: `account` is 'bank' or 'cash', the first one offered when left out
---@return table envelope { balance, cash, account, item, label, price }
lib.callback.register('sd-phone:server:phonestore:buy', function(src, payload)
    if not ENABLED then return util.fail('phonestore.disabled', 'No phones are sold here') end
    local cid = player.getIdentifier(src)
    if not cid then return util.fail('common.playerNotFound', 'Player not found') end
    if not storeOf(src) then return util.fail('phonestore.notAtStore', 'You need to be at a phone store') end

    local row = type(payload) == 'table' and type(payload.item) == 'string' and BY_ITEM[payload.item] or nil
    if not row then return util.fail('phonestore.notSold', 'That phone is not sold here') end
    local account = payload.account == nil and ACCOUNTS[1] or payload.account
    if type(account) ~= 'string' or not PAYS[account] then return util.fail('phonestore.noAccount', 'You cannot pay that way here') end
    if buying[cid] then return util.fail('phonestore.busy', 'Still working on your last purchase') end
    if not util.rateLimit(cid, 'phonestore:buy', BUY_WINDOW, BUY_PER_WINDOW) then
        return util.fail('phonestore.tooFast', 'Slow down a little')
    end

    buying[cid] = true
    local ok, res = pcall(sell, src, cid, row, account)
    buying[cid] = nil
    if not ok then error(res, 0) end
    return res
end)
