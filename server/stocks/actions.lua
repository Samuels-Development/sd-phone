---@type table sd-phone config root (configs/config.lua).
local config = require 'configs.config'
---@type table Stocks persistence layer (server.stocks.store): wallet/holdings/price rows.
local store  = require 'server.stocks.store'
---@type table Shared price simulation (server.stocks.engine): live prices, impact, snapshots.
local engine = require 'server.stocks.engine'
---@type table Banking bridge (bridge.server.banking): personal bank balance reads/moves.
local bank   = require 'bridge.server.banking'
---@type table Player bridge (bridge.server.player): citizenid lookups from a server id.
local player = require 'bridge.server.player'
---@type table Watcher registry (server.watchers): players with the app open.
local watchers = require('server.watchers').of('stocks')

---@type table Stocks config (config.Stocks): fees, trade bounds, market knobs, asset list.
local ST = config.Stocks
---@type table Actions module; the table returned at end of file. Every handler returns the
---{ success, message?, data? } envelope. Trades run against a SEPARATE brokerage wallet
---(deposit/withdraw moves money between the bank and the wallet); buys/sells only ever touch
---the wallet, never the bank directly. Everything is server-authoritative - amount, price and
---balances are all re-checked here.
local actions = {}

---Stable per-character key (framework citizenid) every wallet/holding row is scoped to.
---Resolved from `src` only.
---@param src integer player server id
---@return string|nil citizenid, nil when the player isn't loaded
local function cidOf(src) return player.getIdentifier(src) end

local util = require 'server.util'
local wholeDollars = util.wholeAmount

---Seed cash for a wallet being created for `cid`. StartingCash is one grant per CHARACTER: under
---unique phones every SIM opens a wallet of its own, and seeding each of them let a character mint
---the grant again per SIM and withdraw it to the bank. Without unique phones the wallet being
---created is the character's own row, which is the claim.
---@param src integer player server id
---@param cid string the wallet's identity (getIdentifier)
---@return number
local function startingCash(src, cid)
    local amount = tonumber(ST.StartingCash) or 0
    if amount <= 0 then return 0 end
    local realCid = player.getRealIdentifier(src)
    if not realCid then return 0 end
    if realCid == cid then return amount end
    return store.claimStartingCash(realCid) and amount or 0
end

---The caller's brokerage cash, creating their wallet on first use (startingCash seeds it).
---@param src integer player server id
---@param cid string the wallet's identity (getIdentifier)
---@return number cash
local function walletCash(src, cid)
    return store.ensureWallet(cid, function() return startingCash(src, cid) end)
end

---@type integer Rolling window the trade budget is measured over, in ms.
local TRADE_WINDOW = 10000
---@type integer Buys plus sells one character may settle per window. The gate above only serialises
---calls; with a zero fee at MinTrade a buy/sell round trip is free and each leg is four DB writes.
local TRADE_MAX = 10

---@type table<string, boolean> Citizenids with a wallet-mutating call currently in flight.
local tradeBusy = {}

---Runs a handler body while holding the caller's per-character trade gate, releasing it on every
---path; errors are re-raised.
---@param cid string citizenid whose wallet the body mutates
---@param fn fun(): table handler body returning the response envelope
---@return table result response envelope, or the busy rejection
local function withTradeGate(cid, fn)
    if tradeBusy[cid] then return { success = false, messageKey = 'stocks.pleaseWait', message = 'Please wait' } end
    tradeBusy[cid] = true
    local ok, result = pcall(fn)
    tradeBusy[cid] = nil
    if not ok then error(result, 0) end
    return result
end

---@type integer How long a trade's price push waits so a burst of trades costs one broadcast, in ms.
local PUSH_COALESCE = 1000
---@type boolean True while a coalesced price push is already scheduled.
local pushQueued = false

---Pushes a fresh price snapshot to the players with Stocks open. Ticks carry symbol/price/%
---change only. Scoped to watchers: a trade used to wake every client on the server. Coalesced: a
---trade loop used to serialise a 30-asset payload to every watcher per leg.
local function broadcastPrices()
    if pushQueued or not watchers.any() then return end
    pushQueued = true
    SetTimeout(PUSH_COALESCE, function()
        pushQueued = false
        if watchers.any() then watchers.push('sd-phone:client:stocks:prices', { assets = engine.ticks() }) end
    end)
end

---Full market + the caller's positions + brokerage cash, for the app's main screen. Creates the
---wallet row (seeded with ST.StartingCash) on first open; read-only otherwise.
---@param src integer player server id
---@return table result { success, data = { assets, cash } }
function actions.market(src)
    local cid = cidOf(src)
    if not cid then return { success = false } end

    local cash = walletCash(src, cid)

    local holdings = {}
    for _, h in ipairs(store.listHoldings(cid)) do
        holdings[h.symbol] = { quantity = tonumber(h.quantity) or 0, avgCost = tonumber(h.avg_cost) or 0 }
    end

    local snap = {}
    for _, s in ipairs(engine.snapshot()) do snap[s.symbol] = s end

    local assets = {}
    for _, a in ipairs(ST.Assets) do
        local s   = snap[a.symbol] or { price = a.basePrice, changePct = 0, history = { a.basePrice } }
        local pos = holdings[a.symbol]
        assets[#assets + 1] = {
            symbol    = a.symbol,
            name      = a.name,
            kind      = a.kind,
            color     = a.color,
            price     = s.price,
            changePct = s.changePct,
            history   = s.history,
            units     = pos and pos.quantity or 0,
            avgCost   = pos and pos.avgCost or 0,
        }
    end

    return { success = true, data = { assets = assets, cash = cash } }
end

---Moves whole dollars from the bank into the brokerage wallet. The amount is coerced + bounded
---server-side and the bank balance is pre-checked; runs under the trade gate.
---@param src integer player server id
---@param payload any client-supplied { amount: number }; normalized to a table
---@return table result { success, message? } or { success, data = { cash, bank } }
function actions.deposit(src, payload)
    local cid = cidOf(src)
    if not cid then return { success = false } end
    payload = type(payload) == 'table' and payload or {}
    return withTradeGate(cid, function()
        local amount = wholeDollars(payload.amount)
        if amount < (ST.MinTrade or 1)         then return { success = false, messageKey = 'stocks.enterValidAmount', message = 'Enter a valid amount' } end
        if amount > (ST.MaxTrade or math.huge) then return { success = false, messageKey = 'stocks.amountTooLarge', message = 'Amount is too large' } end

        local bal = bank.getBalance(src) or 0
        if bal < amount then return { success = false, messageKey = 'stocks.insufficientBankFunds', message = 'Insufficient bank funds' } end

        if not bank.removeMoney(src, amount, 'Brokerage deposit') then
            return { success = false, messageKey = 'stocks.couldNotTakeFromAccount', message = 'Could not take that from your account' }
        end
        local saved, cash = pcall(function()
            local total = walletCash(src, cid) + amount
            store.setWallet(cid, total)
            return total
        end)
        if not saved then
            bank.addMoney(src, amount, 'Brokerage deposit refund')
            return { success = false, messageKey = 'stocks.couldNotReachAccount', message = 'Could not reach your account' }
        end

        return { success = true, data = { cash = cash, bank = bank.getBalance(src) or (bal - amount) } }
    end)
end

---Moves whole dollars from the brokerage wallet back to the bank. The wallet floor is enforced
---against a freshly-read balance; runs under the trade gate.
---@param src integer player server id
---@param payload any client-supplied { amount: number }; normalized to a table
---@return table result { success, message? } or { success, data = { cash, bank } }
function actions.withdraw(src, payload)
    local cid = cidOf(src)
    if not cid then return { success = false } end
    payload = type(payload) == 'table' and payload or {}
    return withTradeGate(cid, function()
        local amount = wholeDollars(payload.amount)
        if amount < (ST.MinTrade or 1) then return { success = false, messageKey = 'stocks.enterValidAmount', message = 'Enter a valid amount' } end

        local cash = walletCash(src, cid)
        if cash < amount then return { success = false, messageKey = 'stocks.insufficientBrokerageCash', message = 'Insufficient brokerage cash' } end

        cash = cash - amount
        store.setWallet(cid, cash)
        if not bank.addMoney(src, amount, 'Brokerage withdrawal') then
            store.setWallet(cid, cash + amount)
            return { success = false, messageKey = 'stocks.couldNotReachAccount', message = 'Could not reach your account' }
        end

        return { success = true, data = { cash = cash, bank = bank.getBalance(src) or 0 } }
    end)
end

---Buys `amount` dollars' worth of `symbol` (fee charged on top) from the brokerage wallet at the
---live server price. Moves the shared price, broadcasts it, and runs under the trade gate.
---@param src integer player server id
---@param payload any client-supplied { symbol: string, amount: number }; normalized to a table
---@return table result { success, message? } or { success, data = { cash, units, avgCost } }
function actions.buy(src, payload)
    local cid = cidOf(src)
    if not cid then return { success = false } end
    payload = type(payload) == 'table' and payload or {}
    return withTradeGate(cid, function()
        local symbol = tostring(payload.symbol or '')
        if not engine.meta(symbol) then return { success = false, messageKey = 'stocks.unknownAsset', message = 'Unknown asset' } end
        if not util.rateLimit(cid, 'stocks:trade', TRADE_WINDOW, TRADE_MAX) then
            return { success = false, messageKey = 'stocks.slowDown', message = 'Slow down' }
        end

        local amount = wholeDollars(payload.amount)
        if amount < (ST.MinTrade or 1)         then return { success = false, messageKey = 'stocks.enterValidAmount', message = 'Enter a valid amount' } end
        if amount > (ST.MaxTrade or math.huge) then return { success = false, messageKey = 'stocks.amountTooLarge', message = 'Amount is too large' } end

        local price = engine.priceOf(symbol)
        if not price or price <= 0 then return { success = false, messageKey = 'stocks.noPriceAvailable', message = 'No price available' } end

        local fee       = lib.math.round(amount * (ST.Commission or 0))
        local totalCost = amount + fee

        local cash = walletCash(src, cid)
        if cash < totalCost then return { success = false, messageKey = 'stocks.insufficientBrokerageCash', message = 'Insufficient brokerage cash' } end

        local existing = store.getHolding(cid, symbol)

        -- The order moves the market before it fills, so it buys at the price it created, not the
        -- one it quoted. Filling pre-impact let a buy/sell round trip pocket its own impact.
        local fill = engine.applyImpact(symbol, amount, true) or price
        if fill <= 0 then return { success = false, messageKey = 'stocks.noPriceAvailable', message = 'No price available' } end

        local units  = amount / fill
        local oldQty = existing and tonumber(existing.quantity) or 0
        local oldAvg = existing and tonumber(existing.avg_cost) or 0
        local newQty = oldQty + units
        local newAvg = newQty > 0 and (((oldQty * oldAvg) + amount) / newQty) or fill

        cash = cash - totalCost
        store.setWallet(cid, cash)
        store.upsertHolding(cid, symbol, newQty, newAvg)

        broadcastPrices()

        return { success = true, data = { cash = cash, units = newQty, avgCost = newAvg } }
    end)
end

---Sells `amount` dollars' worth of `symbol` (or the whole position when `payload.all`) at the
---live server price, crediting the net proceeds. Moves the shared price and runs under the trade gate.
---@param src integer player server id
---@param payload any client-supplied { symbol: string, amount?: number, all?: boolean }; normalized to a table
---@return table result { success, message? } or { success, data = { cash, units } }
function actions.sell(src, payload)
    local cid = cidOf(src)
    if not cid then return { success = false } end
    payload = type(payload) == 'table' and payload or {}
    return withTradeGate(cid, function()
        local symbol = tostring(payload.symbol or '')
        if not engine.meta(symbol) then return { success = false, messageKey = 'stocks.unknownAsset', message = 'Unknown asset' } end
        if not util.rateLimit(cid, 'stocks:trade', TRADE_WINDOW, TRADE_MAX) then
            return { success = false, messageKey = 'stocks.slowDown', message = 'Slow down' }
        end

        local existing = store.getHolding(cid, symbol)
        local heldQty  = existing and tonumber(existing.quantity) or 0
        if heldQty <= 0 then return { success = false, messageKey = 'stocks.donTOwnAny', message = "You don't own any" } end

        local price = engine.priceOf(symbol)
        if not price or price <= 0 then return { success = false, messageKey = 'stocks.noPriceAvailable', message = 'No price available' } end

        local unitsToSell
        if payload.all then
            unitsToSell = heldQty
        else
            local amount = wholeDollars(payload.amount)
            if amount < (ST.MinTrade or 1) then return { success = false, messageKey = 'stocks.enterValidAmount', message = 'Enter a valid amount' } end
            unitsToSell = math.min(amount / price, heldQty)
        end
        if unitsToSell <= 0 then return { success = false, messageKey = 'stocks.nothingSell', message = 'Nothing to sell' } end

        -- Same rule as the buy: the sale moves the price down before it fills. The order's own
        -- notional at the quoted price sizes the impact, exactly as it did when applied afterwards.
        local fill = engine.applyImpact(symbol, unitsToSell * price, false) or price
        if fill <= 0 then return { success = false, messageKey = 'stocks.noPriceAvailable', message = 'No price available' } end

        local gross = unitsToSell * fill
        local fee   = lib.math.round(gross * (ST.Commission or 0))
        local net   = lib.math.round(gross - fee)

        local remaining = heldQty - unitsToSell
        if remaining <= 1e-8 then
            store.deleteHolding(cid, symbol)
            remaining = 0
        else
            store.upsertHolding(cid, symbol, remaining, existing and tonumber(existing.avg_cost) or 0)
        end

        local cash = walletCash(src, cid) + net
        store.setWallet(cid, cash)

        broadcastPrices()

        return { success = true, data = { cash = cash, units = remaining } }
    end)
end

---Public ownership for an asset: the market float plus the top player holders, each as a share
---of the fixed total supply. Citizenids feed only the caller's `isYou` flag. Read-only.
---@param src integer player server id
---@param payload any client-supplied { symbol: string }; normalized to a table, symbol whitelist-checked here
---@return table result { success, data = { holders, investorCount, supply, topPlayerPct, whaleThreshold } }
function actions.holders(src, payload)
    local cid = cidOf(src)
    if not cid then return { success = false } end
    payload = type(payload) == 'table' and payload or {}
    local symbol = tostring(payload.symbol or '')
    if not engine.meta(symbol) then return { success = false, messageKey = 'stocks.unknownAsset', message = 'Unknown asset' } end

    local supply = engine.supplyOf(symbol)
    local stats  = store.holderStats(symbol)
    local held   = math.min(stats.total, supply)
    local float  = math.max(0, supply - held)

    local holders = {
        { units = float, pct = supply > 0 and float / supply or 0, isYou = false, isMarket = true },
    }
    local topPlayerPct = 0
    for _, r in ipairs(store.topHolders(symbol, 5)) do
        local q   = tonumber(r.quantity) or 0
        local pct = supply > 0 and (q / supply) or 0
        if pct > topPlayerPct then topPlayerPct = pct end
        holders[#holders + 1] = { units = q, pct = pct, isYou = r.citizenid == cid, isMarket = false }
    end

    return { success = true, data = {
        holders        = holders,
        investorCount  = stats.holders,
        supply         = supply,
        topPlayerPct   = topPlayerPct,
        whaleThreshold = ST.WhaleThreshold or 0.1,
    } }
end

return actions
