---@type table sd-phone config root (configs/config.lua): Phone.Items and Phone.RequireItem.
local config = require 'configs.config'
---@type table Inventory bridge (bridge.server.inventory): one read for every phone item.
local inv = require 'bridge.server.inventory'
---@type table Phone kinds (shared.phonefold): whether a phone item folds and which design it is.
local phonefold = require 'shared.phonefold'

---@type table Phone ownership module; the table returned at end of file. Which phone a player opens,
---and whether they have one at all: the keybind, the item, the exports and every compat shim ask here.
local phoneowner = {}

---@type table[] configs/phone.lua Items: the phone items, in config order.
local ITEMS <const> = (config.Phone or {}).Items or {}

---@type boolean Whether opening the phone needs a phone item (configs/phone.lua RequireItem).
---An older config without the setting needs one, as every config did before it existed.
phoneowner.requireItem = (config.Phone or {}).RequireItem ~= false

---@type string[] Every configured phone item name once, in config order: the list a single
---inventory read asks about, instead of one search per item.
phoneowner.names = {}
do
    local seen = {}
    for _, entry in ipairs(ITEMS) do
        if type(entry.item) == 'string' and not seen[entry.item] then
            seen[entry.item] = true
            phoneowner.names[#phoneowner.names + 1] = entry.item
        end
    end
end

---The phone a player without a phone item opens while RequireItem is off: the first in Items, or a
---plain black classic when Items is empty.
---@return string color
---@return boolean fold
---@return string look
local function defaultPhone()
    local first = ITEMS[1]
    if not first then return 'black', false, 'classic' end
    return first.color, phonefold.entry(first), phonefold.look(first)
end

---The phone a player opens: the one they used last among those they carry (that colour and kind,
---then that colour of any kind), else the first they carry. With RequireItem off, a player who
---carries none still gets the default phone, with no item behind it.
---@param source integer player server id
---@param preferred string|nil last-used frame colour hint
---@param preferFold boolean|nil whether the last-used phone was a foldable
---@param preferLook string|nil the design of the last-used phone
---@return string|nil color frame colour to open with, nil when the player has no phone
---@return boolean fold whether that phone is a foldable
---@return string look the design of that phone
---@return string? item that phone's item name, nil for the default phone
function phoneowner.resolve(source, preferred, preferFold, preferLook)
    local held = #phoneowner.names > 0 and inv.countMany(source, phoneowner.names) or {}
    if preferred then
        local other
        for _, entry in ipairs(ITEMS) do
            if entry.color == preferred and (held[entry.item] or 0) > 0 then
                if (preferFold == nil or phonefold.entry(entry) == preferFold)
                    and (preferLook == nil or phonefold.look(entry) == preferLook) then
                    return entry.color, phonefold.entry(entry), phonefold.look(entry), entry.item
                end
                other = other or entry
            end
        end
        if other then return other.color, phonefold.entry(other), phonefold.look(other), other.item end
    end
    for _, entry in ipairs(ITEMS) do
        if (held[entry.item] or 0) > 0 then
            return entry.color, phonefold.entry(entry), phonefold.look(entry), entry.item
        end
    end
    if phoneowner.requireItem then return nil, false, 'classic', nil end
    local color, fold, look = defaultPhone()
    return color, fold, look, nil
end

return phoneowner
