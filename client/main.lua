---@type table Companion-device bus (client.companion): NUI callback registry + push mirror for a
---sibling device resource (sd-tablet). Required FIRST - it shadows RegisterNUICallback and
---SendNUIMessage, so it has to be installed before any module that uses them loads.
local companion = require 'client.companion'
---@type table Optional prop screen (client.propscreen): the phone UI as a DUI on the held prop
---(configs/phone.lua PropScreen, off by default = inert). Required right after the companion bus
---so its push mirror / focus guard wrap that one.
local propScreen = require 'client.propscreen'
---@type table sd-phone config root (configs/config.lua).
local config = require 'configs.config'
---@type table Locale bridge (bridge.shared.locale): which catalogues this install ships.
local locale = require 'bridge.shared.locale'
---@type table Notify bridge (bridge.client.notify): backend-agnostic on-screen toasts.
local notify = require 'bridge.client.notify'
---@type table Player-state bridge (bridge.client.playerstate): restrained / incapacitated reads.
local playerstate = require 'bridge.client.playerstate'

-- Apps disabled in configs/apps.lua never reach the NUI, so neither the home screen nor the
-- App Store can show them. Built once - the catalog is static per boot.
---@type integer Apps seeded onto page one of a brand-new phone; 0 fills the page. The home screen
---clamps it to the grid, so an oversized value cannot invent slots.
local FIRST_PAGE_APPS = math.max(0, math.floor(tonumber(config.Apps.FirstPageApps) or 12))

---@type table[] Enabled app entries, config order preserved.
local ENABLED_APPS = {}
---@type string[] Dock ids with disabled apps dropped.
local ENABLED_DOCK = {}
do
    local ids = {}
    for _, app in ipairs(config.Apps.Apps or {}) do
        if app.enabled ~= false then
            ENABLED_APPS[#ENABLED_APPS + 1] = app
            if app.id then ids[app.id] = true end
        end
    end
    for _, id in ipairs(config.Apps.Dock or {}) do
        if ids[id] then ENABLED_DOCK[#ENABLED_DOCK + 1] = id end
    end
end

-- The catalog above is what this SERVER has; what this PLAYER may see also depends on the job they
-- are holding, which only the server knows. Asked on every open rather than cached, so switching
-- job on a multijob server puts the right terminal on the home screen with no event to miss.
---@return table[] apps
---@return string[] dock
local function visibleApps()
    local hidden = lib.callback.await('sd-phone:server:apps:hidden', false)
    if type(hidden) ~= 'table' or #hidden == 0 then return ENABLED_APPS, ENABLED_DOCK end

    local drop = {}
    for i = 1, #hidden do drop[hidden[i]] = true end

    local apps, dock = {}, {}
    for i = 1, #ENABLED_APPS do
        local app = ENABLED_APPS[i]
        if not drop[app.id] then apps[#apps + 1] = app end
    end
    for i = 1, #ENABLED_DOCK do
        if not drop[ENABLED_DOCK[i]] then dock[#dock + 1] = ENABLED_DOCK[i] end
    end
    return apps, dock
end
-- Number display config for the NUI. Format keys are stringified deliberately: a Lua table whose
-- integer keys run contiguously from 1 encodes as a JSON ARRAY, which would land in the UI
-- off-by-one, so this guarantees an object either way.
---@type { formats: table<string, string>, length: integer, custom?: { min: integer, max: integer } }
local NUMBER_FORMAT = {}
do
    local cfg = type(config.Phone.Number) == 'table' and config.Phone.Number or {}
    local formats = {}
    for length, pattern in pairs(type(cfg.Formats) == 'table' and cfg.Formats or {}) do
        if type(pattern) == 'string' and pattern ~= '' then formats[tostring(length)] = pattern end
    end
    NUMBER_FORMAT = { formats = formats, length = math.floor(tonumber(cfg.Length) or 10) }
    -- The hand-assigned range, held to the same 2..15 rule as server.util so the admin panel and
    -- the server refuse the same lengths; a bad range is dropped here as it is there.
    if type(cfg.Custom) == 'table' then
        local min = math.floor(tonumber(cfg.Custom.MinLength) or 0)
        local max = math.floor(tonumber(cfg.Custom.MaxLength) or 0)
        if min >= 2 and max <= 15 and min <= max then NUMBER_FORMAT.custom = { min = min, max = max } end
    end
end

-- Which URL sources the Music library accepts (configs/music.lua). Blanket YouTube is opt-in, so
-- the default here has to be `false` for a server whose config predates this file. Hosts are
-- lowercased once so the UI can compare them against a parsed hostname directly; video ids are
-- NOT, because YouTube ids are case-sensitive and folding them would let 'AbC' match 'abc'.
---@type { youtube: boolean, hosts: string[], videos: string[] }
local MUSIC_SOURCES = {}

---@type string[] Casino games this server offers, in lobby order. A game missing from
---configs/casino.lua Games counts as on, so an older config keeps every game.
local CASINO_GAMES = {}
for _, id in ipairs({ 'blackjack', 'holdem', 'crash', 'baccarat', 'roulette', 'slots' }) do
    if (((config.Casino or {}).Games or {})[id]) ~= false then
        CASINO_GAMES[#CASINO_GAMES + 1] = id
    end
end
do
    local cfg = type(config.Music) == 'table' and config.Music or {}
    local hosts = {}
    for _, host in ipairs(type(cfg.AllowedHosts) == 'table' and cfg.AllowedHosts or {}) do
        if type(host) == 'string' and host ~= '' then hosts[#hosts + 1] = host:lower() end
    end
    local videos = {}
    for _, video in ipairs(type(cfg.AllowedVideos) == 'table' and cfg.AllowedVideos or {}) do
        if type(video) == 'string' and video ~= '' then videos[#videos + 1] = video end
    end
    -- Curated tracks accept either a bare URL string or { url, title, artist }, so both are
    -- normalised to the table form here and the UI only ever sees one shape.
    local tracks = {}
    for _, entry in ipairs(type(cfg.AllowedTracks) == 'table' and cfg.AllowedTracks or {}) do
        local url = type(entry) == 'string' and entry or (type(entry) == 'table' and entry.url)
        if type(url) == 'string' and url ~= '' then
            tracks[#tracks + 1] = {
                url    = url,
                title  = type(entry) == 'table' and entry.title or nil,
                artist = type(entry) == 'table' and entry.artist or nil,
            }
        end
    end
    MUSIC_SOURCES = {
        youtube  = cfg.AllowYouTube == true,
        anyAudio = cfg.AllowAnyAudioLink == true,
        hosts    = hosts,
        videos   = videos,
        tracks   = tracks,
    }
end

---@type table Weather bridge (bridge.client.weather): live weather + synced world-time reads.
local weatherBridge = require 'bridge.client.weather'
---@type table Custom third-party app registry (client.customapps): add/remove/message + lifecycle.
local customApps = require 'client.customapps'
---@type table The camera lent to a custom app's resource (client.camerause).
local cameraUse = require 'client.camerause'
---@type table Hold pose and hand prop (client.pose): owns which clip is held and re-asserts it.
local pose = require 'client.pose'
---@type table Scripted phone camera (client.phonecam): owns the frame-a-shot movement lock.
local phonecam = require 'client.phonecam'
---@type table Cell service (client.service): live signal level, bars + capability gating.
local service = require 'client.service'
---@type table Wi-Fi (client.wifi): joined network, nearby scan + capability gating.
local wifiClient = require 'client.wifi'
---@type table Bluetooth (client.bluetooth): the radio switch + connected devices, mirrored server-side.
local bluetoothClient = require 'client.bluetooth'
---@type table Game-clock sampler (client.gameclock): pushes GetClock* to the UI while open.
local gameclock = require 'client.gameclock'

-- Loaded for side effects: each app module registers its own NUI callbacks, net events and
-- server proxies.
require 'client.apps.groups'
require 'client.apps.health'
require 'client.apps.medical'
require 'client.apps.mail'
require 'client.apps.messages'
require 'client.apps.camera'
require 'client.apps.photos'
require 'client.apps.birdy'
require 'client.apps.accounts'
require 'client.apps.contacts'
require 'client.apps.appstore'
require 'client.apps.calls'
require 'client.apps.gifs'
require 'client.apps.garages'
require 'client.apps.darkchat'
require 'client.apps.marketplace'
require 'client.apps.pages'
require 'client.apps.weazelnews'
require 'client.apps.banking'
require 'client.apps.services'
require 'client.apps.voicememos'
require 'client.apps.callrec'
require 'client.apps.voicemail'
require 'client.apps.music'
require 'client.lockscreenwidgets'
require 'client.apps.share'
require 'client.apps.notifications'
require 'client.apps.notes'
require 'client.apps.search'
require 'client.apps.calendar'
require 'client.apps.documents'
require 'client.apps.homes'
require 'client.apps.maps'
require 'client.apps.compass'
require 'client.apps.findfriends'
require 'client.apps.cherry'
require 'client.apps.photogram'
require 'client.apps.vibez'
require 'client.apps.voice'
require 'client.apps.streaks'
require 'client.apps.id'
require 'client.apps.mdt'
require 'client.apps.cctv'
require 'client.cctvplace'
require 'client.apps.bodycam'
require 'client.apps.racing'
require 'client.apps.ryde'
require 'client.apps.radio'
require 'client.apps.clock'
require 'client.apps.casino'
require 'client.apps.cookie'
require 'client.apps.stocks'
require 'client.apps.cases'
require 'client.casestore'
require 'client.apps.games'
require 'client.apps.settings'
require 'client.apps.sim'
require 'client.admin'
require 'client.payphone'
require 'client.celltowerblips'
require 'client.media'
require 'client.callring'

---@type table Phone visibility state: open/locked flags and the cosmetic battery percentage.
local phoneState = {
    open       = false,  -- true while the NUI is focused on the phone
    locked     = true,   -- true while the lockscreen is shown
    battery    = config.StatusBar.BatteryStart, -- cosmetic, drains while open only when StatusBar.BatteryDrain is on
}

---@type boolean True while another resource has disabled the phone.
local phoneDisabled = false

---@type { hasSim: boolean, number: string|nil, device: boolean|nil, profile: string|nil }|nil
---Last SIM snapshot from the server; nil while unique phones are off (stock behaviour). `device`
---marks DeviceIdentity mode (phone opens without a SIM, "No Service" instead of a No-SIM wall);
---`profile` is the device identity the UI namespaces per-phone state under in that mode.
local currentSimState = nil

---@type string Current frame colour; always one of FRAME_COLORS.
local currentFrameColor = config.Phone.DefaultColor or 'black'
---@type boolean Whether the phone in use is a foldable: its item says so, and the server passes it
---on with every open (shared/phonefold.lua).
local currentFold = false
---@type string The design of the phone in use: its item says so too.
local currentLook = 'classic'

---Records what kind of phone is in use, as the server said when it was opened.
---@param fold any whether it is a foldable
---@param look any its design
local function setPhoneKind(fold, look)
    currentFold = fold == true
    currentLook = type(look) == 'string' and look or 'classic'
    require('client.cases').setLook(currentLook)
end
---@type table<string, boolean> Whitelist of valid frame colours (client.framecolors).
local FRAME_COLORS = require 'client.framecolors'

---@type integer Wall-clock ms of the session start (re-stamped on character load); the Health app's
---"time awake" anchor. Seeded at script load as a fallback for opens before the character resolves.
local SESSION_START_MS = GetCloudTimeAsInt() * 1000

---@return boolean true while the phone NUI is open
function phoneState.isOpen() return phoneState.open end

---@return boolean true while the lockscreen is shown (re-armed on every open)
function phoneState.isLocked() return phoneState.locked end

---Debug breadcrumb. Two ways to turn it on, because they answer different questions: config.Debug
---is the resource's own switch and prints at info so it shows with no further setup, while
---`setr ox:printlevel:sd-phone debug` turns the same output on live, without editing a config and
---restarting.
---@param ... any values to print
local function debugPrint(...)
    if config.Debug then return lib.print.info(...) end
    lib.print.debug(...)
end

---@type fun()|nil Weather snapshot push into the NUI (assigned with the weather feed below).
local pushWeather

---@type fun()|nil Phone close (assigned further down).
local ClosePhone

---@type table Remote phone-prop copies (client.remoteprops): welds the local copy of every other
---player's phone onto their ped, driven by the replicated `sdPhone` statebag.
local remoteprops = require 'client.remoteprops'
---@type boolean Lockscreen torch state; persists after the UI closes.
local flashlightOn = false
---@type boolean True while the Camera app's native cell-cam owns the pose and controls.
local cameraActive = false
---@type string Which surface owns the cell-cam while active: 'camera' or 'video' (video call).
local cameraSurface = 'camera'
---@type boolean True while a video call has the view, which hides the HUD and radar every frame.
local videoView = false
---@type boolean True while the Camera app has handed the mouse to the game to aim the lens.
local cameraCursorFree = false
---@type boolean True while a call is live; holds the pose up after the phone is put away.
local callActive = false
---@type boolean True while the call screen has been minimised away for another app, which is the
---one live-call case that drops out of the ear pose.
local callMinimised = false
---@type boolean True while a UI text field is focused.
local typingInPhone = false
---@type boolean True while the focused field is digit-only (PIN pads, dialers): keep-input
---stays on so the player can move, and the digit weapon binds are suppressed instead.
local typingNumeric = false
---@type boolean True while the hold-to-look keybind has released the cursor for camera control.
local lookMode = false

---Returns whether the live cell-cam has to freeze the game, i.e. its own surface has movement
---turned off. An absent config key reads as on, so servers on an older configs/phone.lua still
---get the fix.
---@return boolean
local function cameraFrozen()
    if not cameraActive then return false end
    if cameraSurface == 'video' then return config.Phone.AllowMovementInVideoCall == false end
    return config.Phone.AllowMovementInCamera == false
end

---@type string|nil The last hold value sent up, encoded, so an unchanged one is not sent again.
local sentHold

---Sends the hold value to the server, which writes the replicated bag.
---@param value string|table|false
local function sendHold(value)
    local encoded = json.encode(value)
    if encoded == sentHold then return end
    sentHold = encoded
    TriggerServerEvent('sd-phone:server:statebags:hold', value)
end

---Broadcasts the hold state via the replicated `sdPhone` player statebag: frame colour while
---holding, false otherwise. No-op when cross-player visibility is off.
local function broadcastHoldState()
    if not config.Phone.PropVisibleToOthers then return end
    if not pose.shouldHold() then
        sendHold(false)
        return
    end
    -- Widened from a bare colour so watchers weld the unfolded body too. A holder who is shut
    -- still broadcasts the plain string, which is what every older reader understands, and so
    -- does one whose fold never changes the prop, so watchers have no re-weld to do.
    -- A case rides along as `k` and the phone's design and trims as `s`. Readers that predate them
    -- only look at `c` and `f`.
    -- A foldable says so as `h`, so watchers weld the hinged body even while it is shut.
    local unfolded = pose.isFolded() and pose.foldChangesProp()
    local cases = require 'client.cases'
    local case, style = cases.broadcast(currentFrameColor), cases.style()
    local hinged = currentFold and config.Phone.Foldable == true
    sendHold((unfolded or case or style or hinged)
        and { c = currentFrameColor, f = unfolded or nil, k = case, s = style, h = hinged or nil }
        or currentFrameColor)
end

-- The case or the phone's style changed (put on, taken off, picked in Settings): re-dress the phone
-- in hand and tell watchers.
AddEventHandler('sd-phone:client:cases:changed', function()
    pose.reweld()
    broadcastHoldState()
    SendNUIMessage({ action = 'sd-phone:phoneLook', data = { look = currentLook } })
end)

---Pushes the current state into the pose module, which starts or stops the held clip to match,
---then broadcasts the result.
local function updatePose()
    pose.refresh({
        open   = phoneState.open,
        torch  = flashlightOn,
        camera = cameraActive,
        color  = currentFrameColor,
        fold   = currentFold,
        call   = callActive,
        callUi = not callMinimised,
    })
    broadcastHoldState()
end

-- The four control sets the phone suppresses, as data. They are handed to ox_lib's
-- lib.disableControls, which keeps ONE refcounted set and re-asserts all of it in a single call per
-- frame - so the thread below toggles a group when the state changes rather than reissuing the same
-- two dozen DisableControlAction calls every frame regardless of whether anything moved. The Camera
-- app, a video call and the scripted lens add their own keys to the same set, and that thread is the
-- one that applies it.

---@type integer[] INPUT_FRONTEND_PAUSE and its alternate; held whenever the phone is on screen.
local CONTROLS_PAUSE <const> = { 199, 200 }

---@type integer[] Combat, melee, weapon-wheel, cover, chat - and the scroll-wheel fall-throughs
---under keep-input, because the phone owns the wheel and vehicle radio cycling must not react.
local CONTROLS_MOVEMENT <const> = {
    24, 25, 37, 106, 245, 246, 257, 263, 264, 140, 141, 142, 143,
    14, 15, 16, 17, 81, 82, 83, 84, 85, 99, 100,
}

---@type integer[] Mouse-look. Dropped while the Camera app aims the lens, or it would be immovable.
local CONTROLS_LOOK <const> = { 1, 2 }

---@type integer[] The number row, which GTA binds to weapon slots while a digit field is focused.
local CONTROLS_DIGITS <const> = { 157, 158, 159, 160, 161, 162, 163, 164, 165, 166 }

---@type integer[] INPUT_JUMP. Left alone while the phone is unlocked so the player can still jump
---with it in hand, but held while the lockscreen is up: Space starts the unlock there, the same as
---Enter, and under keep-input that press would otherwise also jump the ped.
local CONTROLS_JUMP <const> = { 22 }

---@type table<table, true> Groups currently added to lib.disableControls.
local appliedControls = {}

---Adds or removes a group exactly once per state change. Add/Remove are refcounted, so an
---unbalanced pair would leave a control disabled for the rest of the session.
---@param group integer[]
---@param wanted boolean
local function setControlGroup(group, wanted)
    if wanted == (appliedControls[group] or false) then return end
    appliedControls[group] = wanted or nil
    if wanted then
        lib.disableControls:Add(group)
    else
        lib.disableControls:Remove(group)
    end
end

---@type boolean True while the per-frame input thread is running.
local inputThreadRunning = false
---@type integer Frames the pause group stays held after the phone closes, or the closing keypress
---opens the escape menu.
local PAUSE_TAIL <const> = 15

---Whether a camera surface is still up: the Camera app's viewfinder, a video call or the scripted
---lens. Each adds its own keys to the shared set, so the input thread keeps applying it for them
---even once the phone has been put away.
---@return boolean
local function surfaceUp()
    return cameraActive or videoView or phonecam.active()
end

---Runs THE per-frame input thread: the only caller of lib.disableControls() and the only place the
---HUD is hidden for a video call. While the phone is open it holds the pause control down, and with
---AllowMovement on also suppresses combat, mouse-look, weapon-wheel and chat; while a camera surface
---is up it keeps applying the keys that surface added, phone open or not.
---
---The mouse-look group is dropped while the Camera app's Alt toggle has the lens, because
---suppressing it there makes the lens immovable. DisablePlayerFiring is not a control, so it stays
---a native and stays inside the frame loop.
---
---The pause group is held for PAUSE_TAIL frames past the close. A reopen during that hold, or a
---surface still up, keeps the thread running rather than letting it die with the flag about to
---clear, which would leave an open phone suppressing nothing; nothing yields between the break and
---the flag clearing, so an open can never be refused by a thread on its way out.
local function startInputThread()
    if inputThreadRunning then return end
    inputThreadRunning = true
    CreateThread(function()
        local tail = 0
        while true do
            if phoneState.open then
                tail = PAUSE_TAIL
                setControlGroup(CONTROLS_PAUSE, true)

                ---@type boolean Whether the movement suppression applies this frame.
                local suppress = false
                if config.Phone.AllowMovement then
                    if IsPauseMenuActive() then
                        if ClosePhone then ClosePhone() end
                    else
                        suppress = (not typingInPhone or typingNumeric) and not cameraFrozen()
                    end
                end

                setControlGroup(CONTROLS_MOVEMENT, suppress)
                setControlGroup(CONTROLS_LOOK, suppress and not lookMode and not cameraCursorFree)
                setControlGroup(CONTROLS_DIGITS, suppress and typingNumeric)
                setControlGroup(CONTROLS_JUMP, phoneState.locked)

                if suppress then DisablePlayerFiring(cache.playerId, true) end
            else
                setControlGroup(CONTROLS_MOVEMENT, false)
                setControlGroup(CONTROLS_LOOK, false)
                setControlGroup(CONTROLS_DIGITS, false)
                setControlGroup(CONTROLS_JUMP, false)

                local held = tail > 0
                if held then tail = tail - 1 end
                setControlGroup(CONTROLS_PAUSE, held)
                if not held and not surfaceUp() then break end
            end

            if videoView then HideHudAndRadarThisFrame() end
            lib.disableControls()
            Wait(0)
        end
        inputThreadRunning = false
    end)
end

---Sets keep-input from the typing and camera flags. No-op unless the phone is open with
---AllowMovement on.
local function syncKeepInput()
    if phoneState.open and config.Phone.AllowMovement then
        SetNuiFocusKeepInput((not typingInPhone or typingNumeric) and not cameraFrozen())
    end
end

---Enters look mode: releases the NUI cursor so the mouse rotates the camera while the phone stays
---on screen. Only fires with the phone open in movement mode and not typing or in a frozen camera
---view. This is how a walking player aims the lens during a video call.
local function enterLookMode()
    if lookMode or not phoneState.open or not config.Phone.AllowMovement then return end
    if typingInPhone or cameraFrozen() then return end
    lookMode = true
    SetNuiFocus(false, false)
end

---Exits look mode: restores the NUI cursor and keep-input. No-op unless currently looking.
local function exitLookMode()
    if not lookMode then return end
    lookMode = false
    -- Never grab the cursor back while the Camera app has deliberately released it, or its own
    -- cursorOn flag desyncs and the viewfinder's key relays go dead.
    if phoneState.open and not cameraCursorFree then
        SetNuiFocus(true, true)
        syncKeepInput()
    end
end

---Tracks the Camera app's cell-cam state, then re-syncs the pose and keep-input. Payload coerced
---to a strict boolean. A surface coming up starts the input thread, which applies the keys it added
---and hides the HUD for a video call, whether or not the phone is open.
---@param on any truthy while the cell-cam view is live
---@param surface string|nil which surface owns it: 'video' for the video call, otherwise the Camera app
AddEventHandler('sd-phone:client:cameraMode', function(on, surface)
    cameraActive  = on and true or false
    cameraSurface = surface == 'video' and 'video' or 'camera'
    if cameraSurface == 'video' then videoView = cameraActive end
    if not cameraActive then cameraCursorFree = false end
    updatePose()
    syncKeepInput()
    if cameraActive then startInputThread() end
end)

---Tracks whether a call is live and whether its screen has been minimised away, then re-syncs the
---pose so the phone stays in hand once the UI is put away. Routed through updatePose rather than
---straight into the pose module so the prop statebag other players read is broadcast with it.
---@param on any truthy from the first ring-out until the call ends
---@param minimised any truthy while the call screen has been left for another app
AddEventHandler('sd-phone:client:callPose', function(on, minimised)
    callActive    = on and true or false
    callMinimised = minimised and true or false
    updatePose()
end)

---Tracks whether the Camera app is holding the NUI cursor or has handed the mouse to the game to
---aim the lens, and re-asserts keep-input since SetNuiFocus is what moved.
---@param on any truthy while the NUI cursor is showing
AddEventHandler('sd-phone:client:cameraCursor', function(on)
    cameraCursorFree = not (on and true or false)
    syncKeepInput()
end)


---The message explaining why the phone cannot be opened right now, or nil when it can. Each
---locale.t call is spelled out in full because the i18n generator scans this file for literal
---keys; handing it a key through a variable would drop these strings from every catalogue.
---@return string|nil message nil when the phone is allowed
local function blockedReason()
    local ped = cache.ped
    if config.Phone.BlockWhileDead and IsEntityDead(ped) then
        return locale.t('phone.blocked_dead', 'You can\'t use your phone right now.')
    end
    if config.Phone.BlockWhileDowned and playerstate.isDowned() then
        return locale.t('phone.blocked_downed', 'You can\'t use your phone while you are down.')
    end
    if config.Phone.BlockWhileCuffed and playerstate.isCuffed() then
        return locale.t('phone.blocked_cuffed', 'You can\'t use your phone while restrained.')
    end
    if config.Phone.BlockWhileSwimming and IsPedSwimming(ped) then
        return locale.t('phone.blocked_swim', 'You can\'t use your phone while swimming.')
    end
    return nil
end

---Whether the player is restrained or incapacitated. Only these two states take an ALREADY-OPEN
---phone away; being dead or swimming keeps its long-standing behaviour of refusing the open and
---otherwise leaving an open phone alone.
---@return boolean
local function seizesOpenPhone()
    if config.Phone.BlockWhileCuffed and playerstate.isCuffed() then return true end
    if config.Phone.BlockWhileDowned and playerstate.isDowned() then return true end
    return false
end

---True while an open or a reveal is waiting on the server, so repeated presses cannot stack opens.
local opening, revealing = false, false
---Bumped by every close and logout: an open still waiting on the server when it changes stands down.
local openGen = 0

---Drops any open still waiting on the server, so it does not pop the phone back up afterwards.
local function cancelPendingOpen()
    openGen = openGen + 1
end

---Reveals the phone NUI onto the lockscreen, loads installed apps, focuses the NUI, and pushes a
---weather snapshot plus the session-start timestamp. Refuses while dead, downed, restrained,
---swimming, or disabled. Does NOT check item ownership: only OpenPhone and the server's own
---item-use event may call it.
local function RevealPhone()
    if phoneState.open or revealing then return end

    if phoneDisabled then
        notify.show({ description = locale.t('phone.blocked_dead', 'You can\'t use your phone right now.'), type = 'error' })
        return
    end

    -- visibleApps is a server round trip: a second press landing inside it used to run a second
    -- reveal on top of the first, and a close or logout inside it was undone when it came back.
    revealing = true
    local gen = openGen
    local fetched, visibleAppList, visibleDock = pcall(visibleApps)
    revealing = false
    if not fetched then
        print(('[sd-phone] visible apps lookup failed: %s'):format(tostring(visibleAppList)))
        return
    end
    if phoneState.open or gen ~= openGen or phoneDisabled then return end
    -- Same question for the other catalog: the built-in apps were just filtered server-side, so the
    -- third-party ones re-ask about their own gates on the same open.
    customApps.refreshGates()

    local blocked = blockedReason()
    if blocked then
        notify.show({ description = blocked, type = 'error' })
        return
    end

    -- One device at a time: a companion holding the screen gives it up here, so focus, the
    -- cell-cam and pma-voice only ever have one owner.
    if companion.companionOpen then TriggerEvent('sd-phone:client:companion:close') end

    phoneState.open   = true
    phoneState.locked = true
    companion.phoneOpen = true
    gameclock.push()

    updatePose()

    TriggerEvent('sd-phone:client:openState', true)
    TriggerServerEvent('sd-phone:server:phone:setOpen', true)

    SetNuiFocus(true, true)
    if config.Phone.AllowMovement then
        typingInPhone = false
        typingNumeric = false
        SetNuiFocusKeepInput(true)
    end
    startInputThread()
    SendNUIMessage({
        action = 'sd-phone:open',
        data   = {
            locale    = config.Locale,
            locales   = locale.available(),
            forceLtr  = config.ForceLeftToRight == true,
            locked    = phoneState.locked,
            battery   = phoneState.battery,
            frameColor = currentFrameColor,
            phoneLook = currentLook,
            shellFollowsPhone = (config.Shells or {}).FollowPhone ~= false,
            carrier   = config.StatusBar.Carrier,
            signal    = service.active() and service.bars() or config.StatusBar.SignalBars,
            showWifi  = config.StatusBar.ShowWifi,
            wifiConfigured = wifiClient.configured(),
            bluetoothConfigured = bluetoothClient.configured(),
            use24h    = config.Lockscreen.Use24Hour,
            showDate  = config.Lockscreen.ShowDate,
            dock      = visibleDock,
            apps      = visibleAppList,
            firstPageApps = FIRST_PAGE_APPS,
            mailDomain = config.Mail.Domain,
            number    = NUMBER_FORMAT,
            music     = MUSIC_SOURCES,
            casino    = { games = CASINO_GAMES },
            bootScreen = config.Phone.BootScreen ~= false,
            wallpaper = {
                lock = config.Lockscreen.Wallpaper,
                home = config.Apps.Wallpaper,
            },
            sim = currentSimState and {
                enabled = true,
                hasSim  = currentSimState.hasSim == true,
                number  = currentSimState.number,
                device  = currentSimState.device == true,
                profile = currentSimState.profile,
            } or { enabled = false },
        },
    })

    pushWeather()

    SendNUIMessage({
        action = 'sd-phone:session',
        data   = { startMs = SESSION_START_MS },
    })

    debugPrint('phone opened')

    -- Installed apps + saved home layout need a server round-trip. Fetch them AFTER the phone is
    -- on screen (the home screen sits behind the lockscreen anyway) and push them in as a
    -- follow-up, so the round-trip never gates the reveal. The NUI paints instantly from its own
    -- fallbacks and reconciles when this lands.
    CreateThread(PushInstalledApps)
end

---The data profile a SIM snapshot acts as: the device or character identity, or the SIM number
---under DataOwner 'sim'. Nil without unique phones, where every phone shares one profile.
---@param simState table|nil a currentSimState snapshot
---@return string|nil
local function appsProfileOf(simState)
    return simState and (simState.profile or simState.number) or nil
end

---Fetches the acting profile's installed apps + home layout and pushes them into the NUI of
---whichever device is on screen. Runs as the open follow-up, after a SIM push that switched the
---acting phone, and after a cloud-backup restore replaces the profile data. The answer is dropped
---when the profile changed during the round-trip, since it belongs to the phone left behind.
function PushInstalledApps()
    local profile = appsProfileOf(currentSimState)
    local installedRes = lib.callback.await('sd-phone:server:apps:list', false)
    -- Re-checked after the round-trip: the device may have been put away while the server
    -- answered, and a push into a screen nobody is looking at reopens it on stale apps.
    if not (phoneState.open or companion.companionOpen) then return end
    if profile ~= appsProfileOf(currentSimState) then return end
    SendNUIMessage({
        action = 'sd-phone:apps',
        data   = {
            profile       = installedRes and installedRes.data and installedRes.data.profile or nil,
            installedApps = (installedRes and installedRes.success and installedRes.data and installedRes.data.installed) or {},
            homeLayout    = (installedRes and installedRes.success and installedRes.data and installedRes.data.layout) or nil,
        },
    })
end

---Closes the phone NUI, announces the close, releases NUI focus, and drops the pose unless the
---flashlight keeps it. Idempotent.
function ClosePhone()
    cancelPendingOpen()
    if not phoneState.open then return end

    phoneState.open = false
    companion.phoneOpen = false
    TriggerServerEvent('sd-phone:server:phone:setOpen', false)
    SetNuiFocus(false, false)
    -- Announced AFTER the focus drop, never before. Same-resource handlers run synchronously, and
    -- the payphone booth and the admin panel both answer this event by re-claiming focus when
    -- their own UI is still on screen. Announced first, that claim was undone by the very next
    -- line, and the player was left looking at a live overlay the cursor could no longer reach.
    TriggerEvent('sd-phone:client:openState', false)
    typingInPhone = false
    typingNumeric = false
    lookMode = false
    SendNUIMessage({ action = 'sd-phone:close' })

    updatePose()

    debugPrint('phone closed')
end

---Opens the phone for a player who carries a phone item. Every open path runs through here (the
---keybind, the exports, the compat shims, the call island) except the server's item-use event,
---which has already proven ownership. The server resolves ownership and the frame colour, which is
---whitelist-checked against FRAME_COLORS; under unique phones it answers with a table carrying the
---SIM snapshot instead.
---@param silent boolean|nil true to refuse without the "no phone" toast (automatic opens)
---@return boolean opened whether the phone is on screen afterwards
local function OpenPhone(silent)
    if phoneState.open then return true end
    if opening then return false end

    opening = true
    local gen = openGen
    local called, res, fold, look = pcall(lib.callback.await, 'sd-phone:server:phone:resolveOpen', false, currentFrameColor, currentFold, currentLook)
    opening = false
    if not called then
        print(('[sd-phone] phone open lookup failed: %s'):format(tostring(res)))
        return false
    end
    -- Closed, logged out or already opened elsewhere while the server answered.
    if phoneState.open then return true end
    if gen ~= openGen then return false end
    if not res then
        if not silent then
            notify.show({ description = locale.t('phone.noPhone', 'You don\'t have a phone.'), type = 'error' })
        end
        return false
    end
    local color = res
    if type(res) == 'table' then
        color = res.color
        if res.pending then
            currentSimState = currentSimState or { hasSim = true, number = nil }
        else
            currentSimState = { hasSim = res.hasSim == true, number = res.number }
        end
    else
        currentSimState = nil
    end
    if FRAME_COLORS[color] then currentFrameColor = color end
    setPhoneKind(fold, look)
    RevealPhone()
    return phoneState.open
end

---Keybind toggle: closes when open, otherwise opens through the ownership gate.
local function TogglePhone()
    if phoneState.open then ClosePhone() return end
    OpenPhone()
end

-- Prop screen: ESC / vehicle / full-screen hand-offs close and reopen through the normal paths.
propScreen.bind(ClosePhone, OpenPhone)

-- Keybind wiring. lib.addKeybind registers the +/- command pair and the mapping together, refuses
-- to fire while the pause menu is up, and clears both halves out of the chat suggestion list. It
-- invokes the handlers as METHODS, so each is handed the keybind table as a first argument; all of
-- these take none, so it falls away.
lib.addKeybind({
    name        = 'sdphone_toggle',
    description = 'Toggle Phone',
    defaultKey  = config.Phone.Keybind,
    onPressed   = TogglePhone,
})

-- Optional chat command (configs/phone.lua Command), the same toggle as the keybind and through the
-- same ownership gate.
if type(config.Phone.Command) == 'string' and config.Phone.Command ~= '' then
    RegisterCommand(config.Phone.Command, function() TogglePhone() end, false)
    TriggerEvent('chat:addSuggestion', '/' .. config.Phone.Command, locale.t('phone.commandHelp', 'Open or close your phone'))
end

-- Hold-to-look: press frees the mouse for camera rotation, release restores the cursor.
lib.addKeybind({
    name        = 'sdphone_look',
    description = 'Phone: Hold to look around',
    defaultKey  = config.Phone.LookKeybind,
    onPressed   = enterLookMode,
    onReleased  = exitLookMode,
})

-- Both selfie-lens keybinds below serve two surfaces: the Camera app's viewfinder and a video
-- call. Each pushes its state to the one that is actually up, because the Camera app stays MOUNTED
-- in the switcher deck once backgrounded and its listeners with it, so a single shared action would
-- have a parked viewfinder quietly re-labelling its hints off a call it has no part in.
---@param action string action name minus its surface prefix ('lock' or 'faceCam')
---@param on boolean state the lens ended up in
local function pushLensState(action, on)
    local surface = cameraSurface == 'video' and 'video' or 'camera'
    SendNUIMessage({ action = ('sd-phone:%s:%s'):format(surface, action), data = { on = on } })
end

-- Angle lock: stops the body turning with the selfie lens, so the shot can swing around the player
-- for something other than head-on. Walking is untouched. toggleLock returns nil on the outward
-- lens, which frames the world and gains nothing from it.
-- The surface's own hint carries the lock state, so it flips to "Unlock Angle" rather than a
-- toast interrupting the shot.
lib.addKeybind({
    name        = 'sdphone_camlock',
    description = 'Phone: Move the selfie camera instead of yourself',
    defaultKey  = config.Phone.CameraLockKeybind,
    onPressed   = function()
        if not cameraActive then return end
        local locked = phonecam.toggleLock()
        if locked == nil then return end
        pushLensState('lock', locked)
    end,
})

-- Head tracking: turns the face back toward the lens so an angled selfie still looks at the camera.
-- Opt-in, because it reads as posed rather than candid and not every shot wants that.
lib.addKeybind({
    name        = 'sdphone_camface',
    description = 'Phone: Look at the selfie camera',
    defaultKey  = config.Phone.CameraFaceKeybind,
    onPressed   = function()
        if not cameraActive then return end
        local facing = phonecam.toggleFaceCam()
        if facing == nil then return end
        pushLensState('faceCam', facing)
    end,
})

---Opens the phone after a phone item is used, adopting the item variant's frame colour when it
---passes the FRAME_COLORS whitelist.
---@param color string|nil frame colour of the used item variant
---@param sim { hasSim: boolean, number: string|nil }|nil SIM snapshot (kept for signature compat; the server now defers and sends nil)
---@param simPending boolean|nil true while the server resolves the SIM in the background (unique phones)
---@param deviceHint string|nil the used phone's device identity, read synchronously from its
---item metadata: a DIFFERENT device than the last snapshot seeds the switch at reveal time
---@param fold boolean|nil whether the used phone is a foldable
---@param look string|nil the design of the used phone
RegisterNetEvent('sd-phone:client:openFromItem', function(color, sim, simPending, deviceHint, fold, look)
    -- Only the server's item-use handler has proven ownership. Another client resource can raise
    -- this event locally, and then source is not a number, so that goes through the gate instead.
    if type(source) ~= 'number' then
        OpenPhone()
        return
    end
    if color and FRAME_COLORS[color] then currentFrameColor = color end
    setPhoneKind(fold, look)
    if sim then
        currentSimState = { hasSim = sim.hasSim == true, number = sim.number }
    elseif simPending then
        if deviceHint and not (currentSimState and currentSimState.profile == deviceHint) then
            -- Another phone than last time: seed its profile now so the NUI tears the previous
            -- one down during the reveal; the deferred simState push still reconciles the rest.
            currentSimState = { hasSim = true, number = nil, device = true, profile = deviceHint }
        else
            -- SIM resolve is still running server-side; keep the last snapshot (optimistic
            -- has-service on a cold start) until the simState push corrects it.
            currentSimState = currentSimState or { hasSim = true, number = nil }
        end
    else
        currentSimState = nil
    end
    RevealPhone()
end)

---Live SIM state push (SIM inserted/ejected/moved). Keeps the local snapshot fresh and, while a
---device is on screen, swaps the NUI's "No SIM" screen in or out immediately.
---@param state { enabled: boolean, hasSim: boolean, number: string|nil, device: boolean|nil, profile: string|nil, color: string|nil }
RegisterNetEvent('sd-phone:client:simState', function(state)
    if type(state) ~= 'table' then return end
    local previousProfile = appsProfileOf(currentSimState)
    currentSimState = state.enabled and {
        hasSim  = state.hasSim == true,
        number  = state.number,
        device  = state.device == true,
        profile = state.profile,
    } or nil
    -- The session's active phone's colour wins: a pending keybind open answered with the owned
    -- colour before the resolve, so correct the frame, the hand prop and the UI rail here.
    if state.color and FRAME_COLORS[state.color] then
        local fold, look = currentFold, currentLook
        if state.fold ~= nil then fold = state.fold == true end
        if type(state.look) == 'string' then look = state.look end
        if state.color ~= currentFrameColor or fold ~= currentFold or look ~= currentLook then
            currentFrameColor = state.color
            setPhoneKind(fold, look)
            SendNUIMessage({ action = 'sd-phone:phoneLook', data = { look = currentLook } })
            -- Push the colour first, then re-weld: a prop already in hand keeps the old model
            -- otherwise, since attaching no-ops while one exists.
            updatePose()
            pose.reweld()
        end
        -- ALWAYS forwarded (even while closed, even when the client already believed this
        -- colour): the NUI boots with its own default and has no other pre-open sync point,
        -- so a skipped forward leaves closed-shell peeks wearing the wrong frame.
        SendNUIMessage({ action = 'sd-phone:frameColor', data = { color = state.color } })
    end
    -- A companion counts as on screen: with DataOwner 'sim' the SIM decides whose data the
    -- device shows, so a swap made while only the tablet is up has to reach it too - otherwise
    -- it keeps the old identity's "No SIM" wall, number and cached app data.
    if phoneState.open or companion.companionOpen then
        SendNUIMessage({
            action = 'sd-phone:simState',
            data   = {
                enabled = state.enabled == true,
                hasSim  = state.hasSim == true,
                number  = state.number,
                device  = state.device == true,
                profile = state.profile,
            },
        })
        if appsProfileOf(currentSimState) ~= previousProfile then
            CreateThread(PushInstalledApps)
        end
    end
end)

---Cloud-backup restore replaced the acting profile's data in place: the NUI drops every cached
---trace (kept-alive apps, hydrated settings, data stores) and rehydrates. Forwarded even while
---the phone is closed - the NUI keeps running hidden and would otherwise reopen on stale state.
---The installed-apps follow-up re-runs too, since the restore changes apps + home layout, and it
---goes to a companion on screen on the same terms as to our own frame.
RegisterNetEvent('sd-phone:client:profileReset', function()
    SendNUIMessage({ action = 'sd-phone:profileReset' })
    if phoneState.open or companion.companionOpen then CreateThread(PushInstalledApps) end
end)

---Admin wipe (server /wipemyphone): closes the phone and tells the React app to clear its local
---storage and reload. The reload tears down the phone AND the admin-panel React trees, so any NUI
---focus they were holding must be dropped here - otherwise the reloaded (empty) NUI keeps focus
---with no UI left to release it, and the player is stuck. wipeFocus lets the panels clear their
---own open flags first so a later phone close doesn't re-assert focus over nothing.
RegisterNetEvent('sd-phone:client:wipe', function()
    TriggerEvent('sd-phone:client:wipeFocus')
    if phoneState.open then ClosePhone() end
    SendNUIMessage({ action = 'sd-phone:wipe' })
    SetNuiFocus(false, false)
end)

---React to Lua: the NUI requests the phone be closed (swipe down / back gesture).
---@param _ table|nil unused payload
---@param cb fun(result: table) NUI response
RegisterNUICallback('sd-phone:close', function(_, cb)
    ClosePhone()
    cb({ ok = true })
end)

---React to Lua: unlock gesture finished. Clears the locked flag; it re-arms on the next open.
---@param _ table|nil unused payload
---@param cb fun(result: table) NUI response
RegisterNUICallback('sd-phone:unlock', function(_, cb)
    phoneState.locked = false
    cb({ ok = true })
end)

---@type integer Ped component slot 1 is the mask/face slot. Drawable 0 is the bare face on every
---ped; anything above it is a mask, bandana or hood sitting over it.
local MASK_COMPONENT <const> = 1

---Whether something is covering the local player's face, which Face Unlock cannot scan through.
---Always false when Lockscreen.MaskBlocksFaceUnlock is off, so a covered face scans as normal.
---@return boolean covered
local function faceCovered()
    if not config.Lockscreen.MaskBlocksFaceUnlock then return false end
    local ped = cache.ped
    if not ped or ped == 0 or not DoesEntityExist(ped) then return false end
    return GetPedDrawableVariation(ped, MASK_COMPONENT) > 0
end

---React to Lua: the lockscreen is running a face scan and asks whether the face is readable. A
---covered one fails the scan there, and the lockscreen falls back to the passcode.
---@param _ table|nil unused payload
---@param cb fun(result: table) NUI response { covered: boolean }
RegisterNUICallback('sd-phone:face:check', function(_, cb)
    cb({ covered = faceCovered() })
end)

---React to Lua: the closed-shell peek's call island was tapped; reopen the phone onto the
---live call.
---@param cb fun(result: table) NUI response
RegisterNUICallback('sd-phone:requestOpen', function(_, cb)
    OpenPhone()
    cb({ ok = true })
end)

---React to Lua: a text field gained or lost focus. Full typing releases keep-input so keys
---reach only the field; numeric typing (PIN pads, dialers) keeps it so the player can still
---move, with the digit weapon binds suppressed by the movement thread instead.
---@param data table|nil { typing: boolean, numeric: boolean }
---@param cb fun(result: table) NUI response
RegisterNUICallback('sd-phone:typing', function(data, cb)
    typingInPhone = data and data.typing and true or false
    typingNumeric = typingInPhone and data and data.numeric and true or false
    pose.setTyping(typingInPhone)
    syncKeepInput()
    cb({ ok = true })
end)

---React to Lua: an app icon was tapped; prints a debug breadcrumb.
---@param data table|nil { id: string }
---@param cb fun(result: table) NUI response
RegisterNUICallback('sd-phone:openApp', function(data, cb)
    debugPrint('openApp:', data and data.id or '?')
    cb({ ok = true })
end)

---React to Lua: lockscreen torch button. Flips the beam, re-applies the pose, and returns the
---resulting state.
---@param _ table|nil unused payload
---@param cb fun(result: table) NUI response { on: boolean }
RegisterNUICallback('sd-phone:flashlight:toggle', function(_, cb)
    flashlightOn = not flashlightOn
    updatePose()
    TriggerEvent('sd-phone:client:flashlight', flashlightOn)
    cb({ on = flashlightOn })
end)

---React to Lua: returns the current beam state.
---@param _ table|nil unused payload
---@param cb fun(result: table) NUI response { on: boolean }
RegisterNUICallback('sd-phone:flashlight:state', function(_, cb)
    cb({ on = flashlightOn })
end)

---Pushes the current weather + synced world time snapshot into the NUI.
pushWeather = function()
    SendNUIMessage({
        action = 'sd-phone:weather',
        data   = weatherBridge.read(),
    })
end

-- 5s weather poll while a device is on screen (ours or a companion's - the push mirror carries
-- it across, so the tablet's Weather app stays live while the phone is stowed).
CreateThread(function()
    while true do
        if phoneState.open or companion.companionOpen then pushWeather() end
        Wait(5000)
    end
end)

-- Immediate push on every weather change.
weatherBridge.onChange(function()
    if phoneState.open or companion.companionOpen then pushWeather() end
end)

---Returns a weather + world-time snapshot for the Weather app on mount.
---@param _ table|nil unused payload
---@param cb fun(result: table) NUI response (weather snapshot)
RegisterNUICallback('sd-phone:weather:get', function(_, cb)
    cb(weatherBridge.read())
end)

gameclock.start(phoneState.isOpen)

---@type integer Milliseconds between one-percent battery drops (StatusBar.BatteryDrainSeconds, floored at 1s).
local BATTERY_DRAIN_MS = math.floor(math.max(1, tonumber(config.StatusBar.BatteryDrainSeconds) or 30) * 1000)

if config.StatusBar.BatteryDrain then
    -- Cosmetic battery drain: one percent per BATTERY_DRAIN_MS while the phone is open, pushed to the React app.
    CreateThread(function()
        while true do
            Wait(BATTERY_DRAIN_MS)
            if phoneState.open and phoneState.battery > 0 then
                phoneState.battery = phoneState.battery - 1
                SendNUIMessage({ action = 'sd-phone:battery', data = phoneState.battery })
                ---First-party client event: the cosmetic battery percentage moved.
                TriggerEvent('sd-phone:client:battery', phoneState.battery)
            end
        end
    end)
end

-- Cuffs go on and players go down mid-session, so gating the open is not enough on its own: an
-- already-open phone is taken away here. Without it the block is sidestepped by opening the phone
-- first and being cuffed after.
CreateThread(function()
    local wasIncapacitated = false
    while true do
        Wait(500)
        if (phoneState.open or companion.companionOpen) and seizesOpenPhone() then
            if companion.companionOpen then TriggerEvent('sd-phone:client:companion:close') end
            if phoneState.open then ClosePhone() end
        end
        -- The phone closing is not all of it: a lit torch or a live call kept the phone in hand
        -- through cuffs or a fall. Going down puts the torch out and drops the prop once; the pose
        -- comes back by itself when the state clears (a call still live picks the phone back up).
        local incapacitated = pose.incapacitated()
        if incapacitated ~= wasIncapacitated then
            wasIncapacitated = incapacitated
            if incapacitated and flashlightOn then
                flashlightOn = false
                TriggerEvent('sd-phone:client:flashlight', false)
            end
            updatePose()
        end
    end
end)

-- Draws a spotlight from the hand bone in the ped's facing direction each frame while the
-- torch is on; idles at a 300ms poll while off. Direction is NOT camera-based so looking
-- around does not move the beam.
CreateThread(function()
    local fl = config.Phone.Flashlight
    while true do
        if flashlightOn then
            local ped = cache.ped
            local pos = GetPedBoneCoords(ped, config.Phone.PropBone, 0.0, 0.0, 0.0)
            local fwd = GetEntityForwardVector(ped)
            DrawSpotLight(
                pos.x, pos.y, pos.z,
                fwd.x, fwd.y, fwd.z,
                fl.Color[1], fl.Color[2], fl.Color[3],
                fl.Distance, fl.Brightness, 0.0, fl.Radius, 1.0
            )
            Wait(0)
        else
            Wait(300)
        end
    end
end)

---Launches an app from another resource (exports['sd-phone']:openApp), opening the phone first
---if needed. Returns false on a refused open or malformed arguments.
---@param appId string app id as the home screen knows it (e.g. 'messages')
---@param link table|nil optional deep-link payload
---@return boolean accepted true once the launch has been handed to the UI
local function OpenApp(appId, link)
    if type(appId) ~= 'string' or appId == '' then return false end
    if link ~= nil and type(link) ~= 'table' then return false end
    if not phoneState.open then
        OpenPhone()
        if not phoneState.open then return false end
    end
    SendNUIMessage({
        action = 'sd-phone:launchApp',
        data   = { id = appId, link = link },
    })
    return true
end

-- Exports for other resources: query phone visibility or drive the phone.
exports('isOpen',   phoneState.isOpen)
exports('isLocked', phoneState.isLocked)
exports('open',     function(opts) return OpenPhone(type(opts) == 'table' and opts.silent == true) end)
exports('close',    ClosePhone)
exports('openApp',  OpenApp)

---@type boolean Fold state mirror, so the toggle can report which way it went.
local foldOpen = false
---@type boolean Whether this phone has a hinge at all (configs/phone.lua Foldable). Off leaves the
---NUI never told about a fold, so no rail control is drawn and nothing else changes.
local FOLDABLE <const> = config.Phone.Foldable == true
---@type integer Screen width unfolded. Twice the closed width, which is what makes the open state
---two phones side by side rather than one stretched one.
local FOLD_OPEN_W <const> = math.max(440, math.floor(tonumber(config.Phone.FoldOpenWidth) or 880))
---@type string KVP key holding the last fold state, so the phone comes back out the way it was
---put away instead of always starting shut. Client-side and per machine, like every other KVP.
local FOLD_KVP <const> = 'sd-phone:fold'

---The fold state this player last left the phone in. Absent reads as 0, so a phone that has
---never been unfolded still starts shut.
---@return boolean open
local function LoadFold()
    return GetResourceKvpInt(FOLD_KVP) == 1
end

---Remembers the fold state for next time.
---@param open boolean
local function SaveFold(open)
    SetResourceKvpInt(FOLD_KVP, open and 1 or 0)
end

---Unfolds or folds the phone. A foldable body doubles its screen width, and the UI reflows into
---the space rather than scaling up: more home-screen columns, and the list/detail apps showing
---both panes at once. Dropped while the phone is away, since the fold is a thing you do to a
---phone you are holding.
---@param open boolean|nil true to unfold, false to fold, nil to toggle
---@return boolean open the state it settled on
local function SetFolded(open)
    if not FOLDABLE or not currentFold or not phoneState.open then return foldOpen end
    if open == nil then open = not foldOpen end
    foldOpen = open == true
    SendNUIMessage({
        action = 'sd-phone:fold',
        data   = { foldable = FOLDABLE, openW = FOLD_OPEN_W, open = foldOpen },
    })
    -- Swap the body in hand to match, and tell everyone watching, or the phone unfolds on the
    -- player's own screen while the prop they are holding stays shut.
    pose.setFolded(foldOpen)
    broadcastHoldState()
    SaveFold(foldOpen)
    return foldOpen
end

-- Declares the hinge to the NUI without swinging it, so the rail control is there to press the
-- moment the phone is on screen. The phone comes back out the way it was last put away, which
-- is what the KVP holds; `restore` tells the UI to land on that state rather than animate into
-- it, since the player did not ask for a fold, they just opened the phone.
local function AnnounceFold()
    if not FOLDABLE then return end
    if not currentFold then
        foldOpen = false
        SendNUIMessage({
            action = 'sd-phone:fold',
            data   = { foldable = false, openW = FOLD_OPEN_W, open = false, restore = true },
        })
        pose.setFolded(false)
        broadcastHoldState()
        return
    end
    foldOpen = LoadFold()
    SendNUIMessage({
        action = 'sd-phone:fold',
        data   = { foldable = true, openW = FOLD_OPEN_W, open = foldOpen, restore = true },
    })
    pose.setFolded(foldOpen)
    broadcastHoldState()
end

-- The NUI outlives the shell (the keep-alive deck), so this handler is registered whether the
-- phone is up or not and the announcement never races the mount. sd-tablet raises this event for
-- its own open too, so the phone's state is checked rather than trusted from the event.
AddEventHandler('sd-phone:client:openState', function(open)
    if open and phoneState.open then AnnounceFold() end
end)

-- The hinge lives on the chassis rail, so a fold nearly always starts in the UI. Without this the
-- phone unfolds on the player's own screen while the prop in their hand stays shut, because Lua
-- never hears about it. The UI swings first - its snapshot has to be taken while the outgoing
-- width is still painted - and reports the state it landed on, so this only mirrors it onto the
-- ped and tells everyone watching.
---@param data { open: boolean }|nil
---@param cb fun(result: table) NUI response
RegisterNUICallback('sd-phone:fold:set', function(data, cb)
    if FOLDABLE and currentFold then
        foldOpen = data ~= nil and data.open == true
        pose.setFolded(foldOpen)
        broadcastHoldState()
        SaveFold(foldOpen)
    end
    cb({})
end)

exports('setFolded', SetFolded)
exports('isFolded',  function() return foldOpen end)

-- Dev toggle while the fold is being built out. The shipping trigger is a hinge control on the
-- chassis rail, which arrives with the foldable shell.
if FOLDABLE then
    RegisterCommand('fold', function()
        if not phoneState.open then
            print('^3[sd-phone]^0 open the phone first, then /fold')
            return
        end
        print(('^2[sd-phone]^0 phone is now %s')
            :format(SetFolded(nil) and ('unfolded (' .. FOLD_OPEN_W .. ')') or 'folded (440)'))
    end, false)
end

---Current cell service, 0 (dead zone) to 1 (standing at a mast). Always 1 when no towers are
---configured.
exports('getServiceLevel', function() return service.level() end)

---Current status bar bars, 0..4.
exports('getServiceBars', function() return service.bars() end)

---The configured masts as { tower = vector3, range = number }, mirroring configs/celltowers.lua.
---Empty while the system is off. The lb-phone GetCellTowers export drops the ranges to match
---their shape; this one keeps them.
exports('getCellTowers', function() return service.towers() end)

---Whether a capability is currently possible: 'text', 'call' or 'data' (default 'data').
---@param capability string|nil
exports('hasService', function(capability)
    return service.allows(capability or 'data')
end)

---Whether the phone is on a Wi-Fi network right now.
exports('isOnWifi', function() return wifiClient.connected() end)

---The joined network's id as configs/wifi.lua names it, or nil while off Wi-Fi.
exports('getWifi', function()
    local c = wifiClient.current()
    return c and c.id or nil
end)

---The joined network as { id, ssid, strength, bars }, or nil while off Wi-Fi.
exports('getWifiNetwork', function() return wifiClient.current() end)

---Every configured network as { id, ssid, coords, range, secured }, mirroring configs/wifi.lua.
---Empty while the system is off. A network's password is never part of this.
exports('getWifiNetworks', function() return wifiClient.networks() end)

---The networks in reach as of the last scan, strongest first, as { id, ssid, secured, strength,
---bars, known }. Empty while the radio is off or nothing is in range.
exports('getNearbyWifi', function() return wifiClient.nearby() end)

---Whether this character's Bluetooth radio is switched on. Says nothing about what is connected:
---a switched-on radio with nothing in range is still on.
exports('isBluetoothOn', function() return bluetoothClient.enabled() end)

---Whether this phone is connected to a device right now, by the id its owning script registered.
---@param deviceId string
exports('isBluetoothConnected', function(deviceId) return bluetoothClient.isConnected(deviceId) end)

---Every device this phone is connected to as { id, name, kind }. Empty while the radio is off or
---nothing paired is in range.
exports('getConnectedDevices', function() return bluetoothClient.devices() end)

---Registers a third-party app - exports['sd-phone']:addCustomApp(data). Attribution is the calling
---resource; re-registering an identifier is only allowed from that same resource.
---
---`devices` limits which devices list the app ('phone', 'tablet'); absent means all of them.
---`job` limits who sees it, as a name, an array of names, or a name->minimum-grade map.
---`requires` hides it until the player clears a gate - an item, framework metadata, a job, or your
---own server export - in the same shape configs/apps.lua documents for built-in apps. The server
---answers it, so an app the player cannot see never reaches their phone at all. `consume = true`
---makes it a permanent unlock instead of a live check; award one with
---exports['sd-phone']:unlockApp(source, appId) from your server side.
---
---All three only decide whether an icon is DRAWN. None of them authorises anything: a player can
---still fire your resource's events and callbacks directly, so keep checking server-side.
---@param data table lb-phone-shaped app definition
---@return boolean ok, string? err
exports('addCustomApp', function(data)
    return customApps.add(data, GetInvokingResource())
end)

---Removes a registered app - exports['sd-phone']:removeCustomApp(identifier). Only the resource that
---registered the app may remove it.
---@param identifier string
---@return boolean ok, string? err
exports('removeCustomApp', function(identifier)
    return customApps.remove(identifier, GetInvokingResource())
end)

---Pushes a Lua message into a registered app's UI - exports['sd-phone']:sendCustomAppMessage(id, msg).
---Only the owning resource may message its own app; the reserved id 'any' broadcasts to every app.
---@param identifier string
---@param message any
---@return boolean ok, string? err
exports('sendCustomAppMessage', function(identifier, message)
    return customApps.sendMessage(identifier, message, GetInvokingResource())
end)

---Calls the phone's camera up over one of your custom apps, for something other than a photograph
---  exports['sd-phone']:useCamera(identifier, options)
---
---  hint       what the shutter does, for the keybind hints, e.g. 'Scan' (optional)
---  overlay    a page of yours drawn over the viewfinder, click-through:
---             'yourresource/web/overlay.html' (optional)
---  onOpen     called when the camera has the view
---  onShutter  called each time the shutter is pressed; no photograph is taken
---  onClose    called when the camera has gone: the player closed it, the phone was put away, or
---             you closed it yourself
---
---It is the camera UseCamera puts up for the page side of an app, with the rear lens: zoom, flash
---and walking are its own, so what is on screen is GetFinalRenderedCamCoord / GetFinalRenderedCamRot
---and the middle of the viewfinder is the middle of that frame. The phone is opened on the app if
---it is not already. One resource has the camera at a time.
---@param identifier string your app's identifier
---@param options table
---@return boolean ok, string? err
exports('useCamera', function(identifier, options)
    local resource = GetInvokingResource()
    local ok, err = cameraUse.start(identifier, options, resource)

    if not ok then return false, err end

    -- The camera is the app's: bring the app to the front, opening the phone if it is away.
    if not OpenApp(identifier) then
        cameraUse.stop(resource)

        return false, 'the phone could not be opened'
    end

    return true
end)

---Puts a called camera away again - exports['sd-phone']:closeCamera(). Only the resource that
---called it may; its onClose is run.
---@return boolean ok, string? err
exports('closeCamera', function()
    return cameraUse.stop(GetInvokingResource())
end)

---Pushes a message into the page a called camera has over its viewfinder -
---exports['sd-phone']:sendCameraMessage(msg) - which receives it as a window `message` event.
---@param message any
---@return boolean ok, string? err
exports('sendCameraMessage', function(message)
    return cameraUse.send(message, GetInvokingResource())
end)

---Flips the session-local disable switch - exports['sd-phone']:setDisabled(disabled). Disabling
---closes an open phone and switches the lockscreen flashlight off.
---@param disabled any only literal true disables
exports('setDisabled', function(disabled)
    phoneDisabled = disabled == true
    if not phoneDisabled then return end
    local wasLit = flashlightOn
    flashlightOn = false
    if phoneState.open then ClosePhone() else updatePose() end
    if wasLit then TriggerEvent('sd-phone:client:flashlight', false) end
end)

---Returns the disable switch - exports['sd-phone']:isDisabled().
---@return boolean disabled
exports('isDisabled', function() return phoneDisabled end)

---The cosmetic battery percentage shown in the status bar - exports['sd-phone']:getBattery().
---Drains one percent every 30s while the phone is open; not a persisted charge.
---@return number percent 0-100
exports('getBattery', function() return phoneState.battery end)

---Character-loaded signal for the NUI: settings can only resolve once the citizenid exists, so
---the UI re-pulls its per-player state (wallpaper, tones, locale...) the moment the framework
---reports the player in - covering slow multichar picks and live character switches alike.
local function pushCharacterLoaded()
    SESSION_START_MS = GetCloudTimeAsInt() * 1000
    SendNUIMessage({ action = 'sd-phone:client:characterLoaded' })
    SendNUIMessage({ action = 'sd-phone:session', data = { startMs = SESSION_START_MS } })
    -- Unique phones: ask for a SIM snapshot once the inventory has settled, so the active
    -- phone's frame colour (closed-shell peeks, hand prop) is right before the first open.
    SetTimeout(2000, function() TriggerServerEvent('sd-phone:server:sim:requestPush') end)
end
-- Every supported framework has to be listed: the page hydrates on this signal alone, so a
-- framework missing here leaves the phone on its pre-character state forever - no number, no
-- setup screen, nothing working. ox_core EMITS its event client-side rather than sending it, so
-- it takes AddEventHandler; RegisterNetEvent registers cleanly there and then never fires.
---@type boolean True between a framework's character-loaded and character-unloaded signals.
local characterIn = false

---Puts everything the previous character had going away before the next one takes over: the
---phone closes (which also releases the CCTV and bodycam views and hands NUI focus back), the
---torch goes off and the pose drops, and every module listening to
---sd-phone:client:characterUnloaded resets its own session (the radio leaves its channel). The
---page is told too, so it stops music and whatever else is still playing.
---
---A multichar logout fires no playerDropped, so without this the next character inherited an open
---phone stuck on the cursor, a lit torch held in hand, and the previous character's radio channel
---- a police frequency kept after switching to a civilian. Idempotent, and deliberately not gated
---on characterIn: after a resource restart the load signal never came, yet the logout still must
---clean up.
local function unloadCharacter()
    characterIn = false
    cancelPendingOpen()
    local wasLit = flashlightOn
    flashlightOn = false
    if phoneState.open then ClosePhone() else updatePose() end
    if wasLit then TriggerEvent('sd-phone:client:flashlight', false) end
    TriggerEvent('sd-phone:client:characterUnloaded')
    SendNUIMessage({ action = 'sd-phone:client:characterUnloaded' })
end

---A framework character load. Some multichar resources load the next character without ever
---signalling an unload, so a load that finds a character already in unloads it first.
local function onCharacterLoaded()
    if characterIn then unloadCharacter() end
    characterIn = true
    pushCharacterLoaded()
end

RegisterNetEvent('QBCore:Client:OnPlayerLoaded', onCharacterLoaded)
RegisterNetEvent('esx:playerLoaded', onCharacterLoaded)
RegisterNetEvent('ND:characterLoaded', onCharacterLoaded)
AddEventHandler('ox:playerLoaded', onCharacterLoaded)

-- The matching logouts. Same split as above: ox_core emits its event locally.
RegisterNetEvent('QBCore:Client:OnPlayerUnload', unloadCharacter)
RegisterNetEvent('esx:onPlayerLogout', unloadCharacter)
RegisterNetEvent('ND:characterUnloaded', unloadCharacter)
AddEventHandler('ox:playerLogout', unloadCharacter)

---Server-side settings appeared after the UI had already hydrated, so pull them again. The
---lb-phone import writes phone_settings partway through boot, long after the resource-start
---hydrate below has run - without this the player's wallpaper, theme and tones stay stock until
---the resource is restarted a second time.
RegisterNetEvent('sd-phone:client:rehydrate', pushCharacterLoaded)

---Resource restart with the character already in: the framework load events above won't
---re-fire, but the freshly reloaded NUI still needs the character signal and a SIM snapshot
---(closed-shell frame colour before the first open). On a fresh join this fires before any
---character exists - the server ignores the SIM request then, and the real load event follows.
AddEventHandler('onClientResourceStart', function(resource)
    if resource ~= cache.resource then return end
    SetTimeout(5000, pushCharacterLoaded)
end)

---Resource-stop cleanup: releases NUI focus, deletes props, and stops the hold anim.
---@param resource string name of the resource that stopped
AddEventHandler('onResourceStop', function(resource)
    if resource ~= cache.resource then return end
    if phoneState.open then SetNuiFocus(false, false) end
    pose.stop()
    remoteprops.clear()
end)

-- Loaded for side effects: feeds the player state bags every compat shim reads.
require 'client.statebags'
require 'client.compat.lbphone'
require 'client.compat.lbtablet'
require 'client.compat.yseries'
require 'client.compat.qssmartphone'
require 'client.compat.gksphone'
require 'client.compat.roadphone'
require 'client.compat.qbphone'
-- Optional local-only helper (/phoneprop); absent on every install but a developer's.
pcall(require, 'client.devprop')

---Tells custom apps the phone is up: every export exists once this fires, on every start of sd-phone.
---Apps register on it (AddEventHandler('sd-phone:ready', register)) instead of polling the resource state.
CreateThread(function()
    TriggerEvent('sd-phone:ready')
end)
