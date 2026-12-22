---@type table Voice backend (bridge.client.voice): one API over pma-voice and SaltyChat.
local voice = require 'bridge.client.voice'

---Maps a frequency (1.0-999.9) to an integer radio channel: 12.5 -> 125. Anything below the 1.0
---floor returns channel 0. The bridge stringifies it for backends that name channels.
---@param freq number|string|nil user-facing frequency
---@return integer channel radio channel (0 = leave the radio)
local function freqToChannel(freq)
    local f = tonumber(freq) or 0
    if f < 1.0 then return 0 end
    if f > 999.9 then f = 999.9 end
    return lib.math.round(f * 10)
end

-- Live session state, seeded from the player's saved prefs on first read. `standby` = left the
-- channel from the Dynamic Island but still shown in red for a quick rejoin.
---@type table Session radio state: { on: boolean, freq: number, volume: integer, standby: boolean }.
local state  = { on = false, freq = 1.0, volume = 50, standby = false }
---@type boolean True once the saved prefs were fetched (or the fetch failed).
local seeded = false

---Broadcasts on/off + standby + frequency to the NUI.
local function pushStatus()
    SendNUIMessage({ action = 'sd-phone:radio:status', data = { on = state.on, freq = state.freq, standby = state.standby } })
end

---Applies the session state to the voice backend (volume + channel; channel 0 when off),
---announces the channel to the server, and pushes the status to the NUI.
local function applyVoice()
    local channel = state.on and freqToChannel(state.freq) or 0
    voice.setRadioVolume(state.volume)
    voice.setRadioChannel(channel)
    TriggerServerEvent('sd-phone:server:radio:presence', channel)
    pushStatus()
end

---Fetches the saved frequency/volume once per session; the flag is set before the await and a
---failed fetch keeps the defaults.
local function seedFromServer()
    if seeded then return end
    seeded = true
    local res = lib.callback.await('sd-phone:server:radio:get', false)
    if res and res.success and res.data then
        state.freq   = tonumber(res.data.frequency) or state.freq
        state.volume = tonumber(res.data.volume) or state.volume
    end
end

---React -> Lua: current radio state when the app opens. Seeds saved prefs on first read, clears
---standby, and re-announces the channel for a fresh head-count.
RegisterNUICallback('sd-phone:radio:get', function(_, cb)
    seedFromServer()
    if state.standby then
        state.standby = false
        pushStatus()
    end
    TriggerServerEvent('sd-phone:server:radio:presence', state.on and freqToChannel(state.freq) or 0)
    cb({ success = true, data = { on = state.on, freq = state.freq, volume = state.volume } })
end)

---React -> Lua: quick-leave from the Dynamic Island - drops the voice channel, keeps the
---frequency, and marks standby.
RegisterNUICallback('sd-phone:radio:leave', function(_, cb)
    state.on = false
    state.standby = true
    applyVoice()
    cb({ success = true })
end)

---React -> Lua: power/tune/volume changes from the app. Clamps frequency and volume, gates
---restricted bands through the server's canTune callback, clears standby, and persists.
RegisterNUICallback('sd-phone:radio:set', function(payload, cb)
    payload = payload or {}

    local newFreq = state.freq
    if payload.freq ~= nil then
        local f = tonumber(payload.freq) or state.freq
        if f < 1.0 then f = 1.0 elseif f > 999.9 then f = 999.9 end
        newFreq = lib.math.round(f, 1)
    end
    local newOn = state.on
    if payload.on ~= nil then newOn = payload.on == true end

    if newOn and (payload.on == true or payload.freq ~= nil) then
        local res = lib.callback.await('sd-phone:server:radio:canTune', false, newFreq)
        if res and res.allowed == false then
            cb({ success = false, denied = true, message = res.message,
                 data = { on = state.on, freq = state.freq, volume = state.volume } })
            return
        end
    end

    state.freq    = newFreq
    state.on      = newOn
    state.standby = false
    if payload.volume ~= nil then
        local v = math.floor(tonumber(payload.volume) or state.volume)
        if v < 0 then v = 0 elseif v > 100 then v = 100 end
        state.volume = v
    end

    applyVoice()
    lib.callback('sd-phone:server:radio:save', false, function() end, { frequency = state.freq, volume = state.volume })

    cb({ success = true, data = { on = state.on, freq = state.freq, volume = state.volume } })
end)

---@type fun(nuiAction: string, serverEvent: string) NUI->server pass-through registrar (client.nui).
local proxy = require 'client.nui'

-- Saved-channel CRUD proxies into the Radio server module.
proxy('sd-phone:radio:saved:list',   'sd-phone:server:radio:saved:list')
proxy('sd-phone:radio:saved:add',    'sd-phone:server:radio:saved:add')
proxy('sd-phone:radio:saved:update', 'sd-phone:server:radio:saved:update')
proxy('sd-phone:radio:saved:remove', 'sd-phone:server:radio:saved:remove')

-- Forwards the backend's local transmit announcement to the NUI on-air indicator. Which event
-- that is, and how to read it, is the bridge's problem.
voice.onRadioTransmit(function(active)
    SendNUIMessage({ action = 'sd-phone:radio:onair', data = { active = active } })
end)

---Forwards the server-pushed channel head-count into the NUI.
---@param data table head-count payload
RegisterNetEvent('sd-phone:client:radio:count', function(data)
    SendNUIMessage({ action = 'sd-phone:radio:count', data = data })
end)

---Server kick off a restricted band: leaves the channel locally, clears standby, and forwards
---the denial to the app.
---@param data table denial payload for the app's message
RegisterNetEvent('sd-phone:client:radio:forceoff', function(data)
    state.on = false
    state.standby = false
    voice.setRadioChannel(0)
    SendNUIMessage({ action = 'sd-phone:radio:forceoff', data = data })
    pushStatus()
end)

---Character logout (client/main.lua): the session belongs to the character, so it is dropped
---whole. Leaving the channel here is what stops a switch from one character to another keeping
---the first one's frequency - a restricted police or EMS band included, which the server only
---re-checks when a tune is asked for. The next character's saved prefs are fetched afresh.
AddEventHandler('sd-phone:client:characterUnloaded', function()
    local wasOn = state.on
    state.on, state.standby = false, false
    state.freq, state.volume = 1.0, 50
    seeded = false
    voice.setRadioChannel(0)
    if wasOn then TriggerServerEvent('sd-phone:server:radio:presence', 0) end
    pushStatus()
end)
