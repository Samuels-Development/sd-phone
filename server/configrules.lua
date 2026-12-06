---@type table sd-phone config root (configs/config.lua).
local config = require 'configs.config'

---With RequireItem off a player may carry no phone item at all, so what lives on a phone item cannot
---work: unique phones switch off, and phone cases stay with the character instead of on the item.
local function settleRequireItem()
    if config.Phone.RequireItem ~= false then return end
    if config.Sim.Enabled then
        print('^3[sd-phone]^0 Unique phones are off: they need phone items, and configs/phone.lua has RequireItem = false.')
    end
    config.Sim.Enabled = false
    config.Cases.AsItems = false
end

---Turn and StunServers moved from configs/voice.lua to configs/phone.lua in 1.1.4. An older voice.lua
---that still has them keeps working: its values win, so updating changes nothing, and the console says
---once where they belong now.
local function settleTurn()
    local moved = {}
    for _, key in ipairs({ 'Turn', 'StunServers' }) do
        if config.Voice[key] ~= nil then
            config.Phone[key] = config.Voice[key]
            moved[#moved + 1] = key
        end
    end
    if moved[1] then
        print(('^3[sd-phone]^0 %s in configs/voice.lua still apply, but they belong in configs/phone.lua now: move them there.')
            :format(table.concat(moved, ' and ')))
    end
end

---Settings that switch others off, or that moved between files, settled once on the server before any
---module reads them. This lives here and not in configs/config.lua because owners keep their configs
---folder when they update, and an older config.lua would skip it without a word. The client reads none
---of these settings.
settleRequireItem()
settleTurn()

return config
