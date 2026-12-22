---@type table Player bridge (bridge.server.player): citizenid/name/source lookups.
local player   = require 'bridge.server.player'
---@type table Settings persistence (server.settings.store): phone numbers, airplane mode, number-owner lookups.
local settings = require 'server.settings.store'
---@type table Contacts persistence (server.contacts.store): contact rows, recents log, block list.
local contacts = require 'server.contacts.store'
---@type table sd-phone config root (configs/config.lua).
local config   = require 'configs.config'
---@type table Badge engine (server.badges.init): server-authoritative unread badge pushes.
local badges   = require 'server.badges.init'
---@type table Admin mute registry (server.admin.moderation): scope guard for dialing out.
local moderation = require 'server.admin.moderation'
---@type table Payphone persistence (server.payphone.store): booth number -> location lookups.
local payphones = require 'server.payphone.store'
---@type table Cell service (server.service): authoritative signal level per player.
local service  = require 'server.service'
---@type table State bag publisher (server.statebags): releases a group-ring target who declines, since
---no lifecycle event covers a ring that carries on without them.
local statebags = require 'server.statebags'
---@type table Voice backend (bridge.server.voice): call-channel membership and speakerphone over
---whichever voice script is running.
local voice    = require 'bridge.server.voice'
---@type table Shared ICE provisioning (server.voice.ice): the STUN + Cloudflare TURN set every
---WebRTC feature uses, so one credential pair serves calls, the voice mesh, Live and bodycams.
local ice      = require 'server.voice.ice'
---@type table Voicemail offers (server.voicemail.offers): each unanswered call opens one message.
local voicemailOffers = require 'server.voicemail.offers'

---@type table Actions module; the table returned at end of file.
local actions = {}

---The caller as the other leg may see them. A withheld caller ID blanks the name as well as the
---number: the name is resolved against the VIEWER's contacts, so passing it through would still
---announce a saved caller by name with the number hidden. The session's own caller record keeps
---the real values, so blocking and the caller's own screen are unaffected.
---
---Both fields go out EMPTY rather than as some stand-in text. The phone already reads a missing
---number as a withheld one (`noCallerId`) and renders its own localised "No Caller ID" with a
---placeholder avatar and no call-back; a literal name from here would defeat all three.
---@param s table session from `sessions`
---@return table party a caller-shaped table safe to show to the callee
local function callerShownTo(s)
    if not s.withheld then return s.caller end
    return { src = s.caller.src, cid = s.caller.cid, name = '', number = '' }
end

---Whether a player can be rung at all. A server that gates the phone behind an item should not
---ring someone who is not carrying one; a server with no items configured rings everyone.
---@param src number player server id
---@return boolean
local function reachable(src)
    return require('server.util').carriesPhone(src)
end

-- Live call state is transient and in-memory; only a finished call is persisted. Channels
-- double as pma-voice call channels, handed out monotonically from 1000.
---@type table<number, table> Active 1:1 sessions keyed by channel: { channel, state ('ringing'|'active'), startedAt, caller, callee, company? (display name when promoted from a group ring) }.
local sessions = {}
---@type number Next pma-voice call channel to hand out.
local nextChannel = 1000

-- Pending "ring everyone" group calls keyed by channel; the first to accept is promoted into
-- a normal 1:1 `sessions` entry and the rest are cancelled.
---@type table<number, table> Pending group rings keyed by channel: { channel, caller, targets = { [src] = callee }, display }.
local groupRings = {}

-- Pending inbound payphone rings keyed by channel; whoever answers at the booth is promoted
-- into a normal 1:1 'sessions' entry.
---@type table<number, table> { channel, location, boothNumber, caller }
local boothRings = {}

---@type table<number, table> Dev-only fake calls from /fakecall, keyed by source. A test call has
---no session or ring behind it, so this is the only record that it exists.
local devFake = {}

---@type table<number, table> Dev-only fake incoming rings from /fakering, keyed by the ringing
---source: { channel, number, name }. Answering one turns it into a devFake entry; declining,
---hanging up or the timer ends it.
local devRings = {}

local util = require 'server.util'
local ok, fail, digits = util.ok, util.fail, util.digits



---Every live party of a session in one list: the two primary legs first, then anyone merged in.
---The order is stable so the phone can render a conference the same way twice running.
---@param s table session from `sessions`
---@return table[] parties
local function membersOf(s)
    local list = { s.caller, s.callee }
    if s.merged then
        for _, p in pairs(s.merged) do list[#list + 1] = p end
    end
    return list
end

---True when `src` is one of a session's live parties, merged third parties included.
---@param s table session from `sessions`
---@param src number
---@return boolean
local function isMember(s, src)
    if s.caller.src == src or s.callee.src == src then return true end
    return (s.merged and s.merged[src]) ~= nil
end

---Find the channel + session a source is currently part of, as either primary leg, a merged third
---party, or the one still ringing into the conference.
---@param src number
---@return number|nil channel, table|nil session
local function sessionForSource(src)
    for channel, session in pairs(sessions) do
        -- Merged third parties and the pending ringer count as being on this call: every
        -- busy-guard in this file reads through here, so leaving them out would let a merged
        -- player be dialed into a second call at the same time.
        if isMember(session, src) or (session.pending and session.pending.src == src) then
            return channel, session
        end
    end
    return nil
end

---Find the group ring (+ channel) a source belongs to, as the caller or a ringer.
---@param src number
---@return number|nil channel, table|nil ring
local function ringForSource(src)
    for channel, ring in pairs(groupRings) do
        if ring.caller.src == src or ring.targets[src] then return channel, ring end
    end
    return nil
end

---Find the booth ring a source started, if any.
---@param src number
---@return number|nil channel, table|nil ring
local function boothRingForSource(src)
    for channel, ring in pairs(boothRings) do
        if ring.caller.src == src then return channel, ring end
    end
    return nil
end

---True when a source is already tied up: in a live session, in a group ring, or ringing a booth.
---Exported so callers that fan out before dialling (services.callCompany) can reject a busy caller
---up front instead of after their own expensive work.
---@param src number
---@return boolean
function actions.isBusy(src)
    return (sessionForSource(src) or ringForSource(src) or boothRingForSource(src)) ~= nil
end

---@type number Metres from a booth that its ring is sent to. The client discards a ring further
---than 50 m away (client/payphone.lua), so this is double the audible radius and every player who
---can hear a booth today still receives it.
local BOOTH_RING_RANGE = 100.0

---The players near a booth, as a set. Ringing all of them instead of the whole server keeps the
---fan-out proportional to who can actually hear the bell.
---@param location string 'x,y,z' booth key
---@return table<number, boolean> sources
local function listenersNear(location)
    local out = {}
    local x, y, z = location:match('^(-?[%d%.]+),(-?[%d%.]+),(-?[%d%.]+)$')
    if not x then return out end
    local at = vector3(tonumber(x), tonumber(y), tonumber(z))
    for _, pid in ipairs(GetPlayers()) do
        local psrc = tonumber(pid)
        local ped = psrc and GetPlayerPed(psrc)
        if ped and ped ~= 0 and #(GetEntityCoords(ped) - at) <= BOOTH_RING_RANGE then
            out[psrc] = true
        end
    end
    return out
end

---Silences a booth for exactly the players that were told it was ringing. Players move between
---the two events, so the recorded set is authoritative, not a fresh proximity scan.
---@param ring table ring from `boothRings`
local function stopBoothRing(ring)
    for lsrc in pairs(ring.heard) do
        TriggerClientEvent('sd-phone:client:payphone:ringStop', lsrc, { channel = ring.channel })
    end
end

---Stops an unanswered booth ring: silences every listening client's booth, tells the caller,
---forgets it.
---@param channel number
---@param reason string
local function cancelBoothRing(channel, reason)
    local ring = boothRings[channel]
    if not ring then return end
    boothRings[channel] = nil
    stopBoothRing(ring)
    TriggerClientEvent('sd-phone:client:call:ended', ring.caller.src, { channel = channel, reason = reason })
end

---Resolves a number to a saved-contact name for a given owner, or nil.
---@param citizenid string|nil
---@param numberDigits string
---@return string|nil
local function contactNameFor(citizenid, numberDigits)
    if not citizenid then return nil end
    -- A label is cosmetic: a failed query must never take down the call flow that asked for it,
    -- since every caller of this sits between a state change and the push that announces it.
    local okRows, rows = pcall(contacts.listContacts, citizenid)
    if not okRows or type(rows) ~= 'table' then return nil end
    for i = 1, #rows do
        if digits(rows[i].phone) == numberDigits then return rows[i].name end
    end
    return nil
end

---Moves a player in/out of a call channel through the voice bridge.
---@param src number
---@param channel number
local function setVoice(src, channel)
    voice.setPlayerCall(src, channel)
end

-- Speakerphone. SaltyChat has a real one of its own (nearby players HEAR the call without being
-- able to talk into it), so on that backend the export does the work and everything below stays
-- asleep. pma-voice has none, so it is built here: while a participant keeps speaker on, players
-- standing near them join the call channel (they hear AND can talk - a speakerphone circle) and
-- drop out again when they walk away, the speaker turns off, or the call ends.
---@type number Metres a bystander may stand from a speaker-holder and stay in the circle.
local SPEAKER_RANGE = 3.0
---@type table<number, number> Speaker-enabled participant source -> their call channel.
local speakerOn = {}
---@type table<number, table<number, boolean>> Channel -> joined bystander sources.
local speakerGuests = {}
---@type boolean True while the proximity sweep thread is alive.
local speakerThreadRunning = false

---Drops every speakerphone bystander of a channel out of voice. A no-op for channels without
---guests.
---@param channel number
local function clearSpeakerGuests(channel)
    local guests = speakerGuests[channel]
    if not guests then return end
    speakerGuests[channel] = nil
    for gsrc in pairs(guests) do setVoice(gsrc, 0) end
end

---Turns a participant's speaker off, releasing the channel's guests when no other participant
---keeps it on.
---@param src number participant source
local function dropSpeaker(src)
    local channel = speakerOn[src]
    if not channel then return end
    speakerOn[src] = nil
    for _, ochan in pairs(speakerOn) do
        if ochan == channel then return end
    end
    clearSpeakerGuests(channel)
end

---One proximity sweep: computes who should currently sit in each speaker circle, then joins
---newcomers and drops leavers. Bystanders in their own call or pending ring are never pulled in.
local function sweepSpeakers()
    local want = {}
    ---@type table<number, vector3> One coords read per player per sweep, shared by every speaker circle.
    local coords = {}
    for _, pidStr in ipairs(GetPlayers()) do
        local psrc = tonumber(pidStr)
        local pped = psrc and GetPlayerPed(psrc)
        if pped and pped ~= 0 then coords[psrc] = GetEntityCoords(pped) end
    end
    for hsrc, channel in pairs(speakerOn) do
        local s = sessions[channel]
        if not s or s.state ~= 'active' then
            speakerOn[hsrc] = nil
        else
            local at = coords[hsrc]
            if at then
                want[channel] = want[channel] or {}
                for psrc, pat in pairs(coords) do
                    -- isMember rather than the two legs by hand: a merged third party is already
                    -- on the channel, and re-adding them as a speaker guest would drop them out
                    -- of voice the moment they stepped away from the speaker holder.
                    if psrc ~= hsrc and not isMember(s, psrc)
                        and not sessionForSource(psrc) and not ringForSource(psrc)
                        and #(pat - at) <= SPEAKER_RANGE then
                        want[channel][psrc] = true
                    end
                end
            end
        end
    end

    local channels = {}
    for ch in pairs(speakerGuests) do channels[ch] = true end
    for ch in pairs(want) do channels[ch] = true end
    for ch in pairs(channels) do
        local cur, desired = speakerGuests[ch] or {}, want[ch] or {}
        for gsrc in pairs(cur) do
            if not desired[gsrc] then cur[gsrc] = nil; setVoice(gsrc, 0) end
        end
        for gsrc in pairs(desired) do
            if not cur[gsrc] then cur[gsrc] = true; setVoice(gsrc, ch) end
        end
        speakerGuests[ch] = next(cur) and cur or nil
    end
end

---Enables/disables speakerphone for a call participant. The sweep thread runs only while
---someone keeps a speaker on; turning it off releases that channel's bystanders immediately.
---
---A backend carrying its own speakerphone does the whole job in one export, and the proximity
---circle stays asleep for it: running both would put bystanders INTO the call on a backend that
---already lets them merely listen, which is the difference between overhearing a call and
---joining it.
---@param source number participant server id
---@param on boolean
function actions.setSpeaker(source, on)
    if voice.nativeSpeaker() then
        local _, s = sessionForSource(source)
        if on and (not s or s.state ~= 'active') then return end
        voice.setPhoneSpeaker(source, on == true)
        return
    end

    if not on then dropSpeaker(source) return end
    local _, s = sessionForSource(source)
    if not s or s.state ~= 'active' then return end
    speakerOn[source] = s.channel
    if speakerThreadRunning then return end
    speakerThreadRunning = true
    CreateThread(function()
        while next(speakerOn) do
            sweepSpeakers()
            Wait(1500)
        end
        speakerThreadRunning = false
    end)
end

---Persists one side of a finished call to its owner's recents log, pruning to the configured
---cap.
---@param citizenid string
---@param number string
---@param name string|nil
---@param direction string
---@param duration number
local function logCall(citizenid, number, name, direction, duration)
    -- Guarded: a recents row is bookkeeping, and a DB error here used to abort the teardown that
    -- called it before the phones were told, leaving the callee ringing with no call behind it.
    local okLog, err = pcall(function()
        contacts.insertCall(contacts.newId(), citizenid, {
            number    = number,
            name      = name,
            direction = direction,
            duration  = duration,
            calledAt  = os.time(),
        })
        contacts.pruneCalls(citizenid, config.Contacts.MaxRecents)
    end)
    if not okLog then print(('^1[sd-phone]^0 could not log a call for %s: %s'):format(tostring(citizenid), tostring(err))) end
end

---Pushes the missed-call badge without letting a failure there break the call flow around it.
---@param src number
local function pushPhoneBadge(src)
    pcall(badges.pushApp, src, 'phone')
end

---Reshapes one stored call party for a first-party lifecycle event payload: src/cid become
---source/citizenid on a fresh copy. Nil in, nil out.
---@param p { src: number, cid: string, name: string, number: string }|nil
---@return { source: number, citizenid: string, name: string, number: string }|nil
local function eventParty(p)
    if not p then return nil end
    return { source = p.src, citizenid = p.cid, name = p.name, number = p.number }
end

---Builds the shared payload for the first-party 'sd-phone:server:call:*' lifecycle events from
---a stored session table. company is nil on a plain 1:1 call.
---
---caller/callee keep meaning exactly what they always did - the two original legs - so a resource
---listening for these events reads a merged call the same way it reads any other. `merged` is
---additive and stays nil until somebody is actually conferenced in.
---@param s table session from `sessions`
---@return table
local function eventCall(s)
    local merged
    if s.merged then
        merged = {}
        for _, m in pairs(s.merged) do merged[#merged + 1] = eventParty(m) end
    end
    return {
        channel = s.channel,
        company = s.company,
        caller  = eventParty(s.caller),
        callee  = eventParty(s.callee),
        merged  = merged,
    }
end

---Ring variant of eventCall for an unanswered group ring: callee stays nil, company is the
---ring's display name, targets lists everyone still ringing.
---@param ring table ring from `groupRings`
---@return table
local function eventRing(ring)
    local targets = {}
    for _, t in pairs(ring.targets) do targets[#targets + 1] = eventParty(t) end
    return {
        channel = ring.channel,
        company = ring.display.name,
        caller  = eventParty(ring.caller),
        targets = targets,
    }
end

---Lifecycle payload for a dev fake call or ring. The far end has no source, so the state-bag
---publisher and the compat bridges have nothing to write for it, while the local player is a
---normal callee: their own phone rings and the phoneRinging bag tells bystanders which tone.
---@param src number the player being rung
---@param info table { channel, number, name }
---@return table
local function devEvent(src, info)
    return {
        channel = info.channel,
        caller  = { name = info.name, number = info.number },
        callee  = { source = src, citizenid = player.getIdentifier(src), name = player.getName(src), number = info.number },
    }
end

---Ends a fake ring: clears it, tells the phone, and fires call:ended so the bags clear.
---@param src number
---@param reason string
---@return boolean ended false when no fake ring was up
local function endDevRing(src, reason)
    local ring = devRings[src]
    if not ring then return false end
    devRings[src] = nil
    TriggerClientEvent('sd-phone:client:call:ended', src, { channel = ring.channel, reason = reason })
    local call = devEvent(src, ring)
    call.answered, call.duration, call.reason = false, 0, reason
    TriggerEvent('sd-phone:server:call:ended', call, src)
    return true
end

---@type table<string, boolean> Teardown reasons that leave the caller free to record a message.
---Anything else was either the caller's own doing (hangup) or the network's (coverage loss), and
---neither is a line that "went to voicemail".
local VOICEMAIL_REASONS <const> = { declined = true, ['no-answer'] = true, busy = true }

---Tears a call down: drops both sides from voice, persists both recents rows, notifies both
---clients, and fires the 'sd-phone:server:call:ended' lifecycle event. Idempotent.
---@param channel number
---@param reason string
---@param endedBy number|nil source that caused the teardown, nil when it came from a disconnect
local function endCall(channel, reason, endedBy)
    local s = sessions[channel]
    if not s then return end
    sessions[channel] = nil

    if s.state == 'active' then
        setVoice(s.caller.src, 0)
        setVoice(s.callee.src, 0)
    end
    speakerOn[s.caller.src] = nil
    speakerOn[s.callee.src] = nil
    clearSpeakerGuests(channel)
    voice.setPhoneSpeaker(s.caller.src, false)
    voice.setPhoneSpeaker(s.callee.src, false)

    local answered = s.state == 'active'
    local duration = (answered and s.startedAt) and (os.time() - s.startedAt) or 0
    local now = os.time()

    -- Every phone is told BEFORE anything that touches the database. Those reads and writes yield
    -- and can fail, and the session is already gone: a teardown that stopped partway used to leave
    -- the callee's phone (and the ring bystanders hear) going with no call left to decline.
    if s.merged then
        for msrc in pairs(s.merged) do
            setVoice(msrc, 0)
            speakerOn[msrc] = nil
            voice.setPhoneSpeaker(msrc, false)
            TriggerClientEvent('sd-phone:client:call:ended', msrc, { channel = channel, reason = reason })
        end
    end
    -- A third party still ringing when the call dies never joined, so it is a missed call for
    -- them and nothing at all for the conference.
    if s.pending then
        TriggerClientEvent('sd-phone:client:call:ended', s.pending.src, { channel = channel, reason = reason })
    end
    TriggerClientEvent('sd-phone:client:call:ended', s.callee.src, { channel = channel, reason = reason })

    -- Server-local lifecycle event: the call ended. Fired before the lookups and logging below,
    -- since it is what clears the call keys and the audible ring on every party's state bag.
    local call = eventCall(s)
    call.answered = answered
    call.duration = duration
    call.reason   = reason
    TriggerEvent('sd-phone:server:call:ended', call, endedBy)

    -- A call the callee never picked up is the one the caller may leave a message on. The offer
    -- rides the caller's teardown rather than being worked out on the phone, because only the
    -- server knows the number reached a real mailbox and not a payphone or a company line.
    local mailbox = (not answered)
        and VOICEMAIL_REASONS[reason]
        and s.payphoneSide ~= 'caller'
        and s.callee.cid ~= nil
        and s.callee.number ~= ''
        and { number = s.callee.number, name = contactNameFor(s.caller.cid, s.callee.number) }
        or nil
    if mailbox then pcall(voicemailOffers.record, s.caller.cid, s.callee.number) end

    TriggerClientEvent('sd-phone:client:call:ended', s.caller.src, { channel = channel, reason = reason, voicemail = mailbox })

    -- Bookkeeping last. Merged third parties joined partway through, so their recents row is timed
    -- from when THEY answered rather than the call's own start.
    if s.merged then
        for _, m in pairs(s.merged) do
            logCall(m.cid, m.addedNumber or s.caller.number, m.addedName or s.caller.name,
                    'incoming', m.joinedAt and (now - m.joinedAt) or 0)
        end
    end
    if s.pending then pushPhoneBadge(s.pending.src) end

    -- The booth side of a payphone call logs nothing; withheld numbers leave no trace anywhere.
    if s.payphoneSide ~= 'caller' then
        logCall(s.caller.cid, s.callee.number, s.callee.name, 'outgoing', duration)
    end
    if s.payphoneSide ~= 'callee' and s.caller.number ~= '' then
        local shown = callerShownTo(s)
        logCall(s.callee.cid, shown.number, shown.name, answered and 'incoming' or 'missed', duration)
    end

    -- Only the missed-call count can have moved, and a full snapshot is seven store reads.
    if not answered then pushPhoneBadge(s.callee.src) end
end

actions.endCall = endCall

---@type integer|false Milliseconds a ring nobody acts on lasts before the server ends it as
---unanswered (Phone.RingTimeout, in seconds), false to ring until someone acts.
local RING_TIMEOUT = (function()
    local n = (config.Phone or {}).RingTimeout
    if n == false then return false end
    n = tonumber(n) or 45
    return n > 0 and math.floor(n * 1000) or false
end)()

---Ends a 1:1 ring nobody answered, declined or hung up. The timer holds the session itself, so a
---channel that was answered or ended in the meantime is left alone.
---@param s table ringing session from `sessions`
local function expireSession(s)
    if not RING_TIMEOUT then return end
    SetTimeout(RING_TIMEOUT, function()
        if sessions[s.channel] == s and s.state == 'ringing' then endCall(s.channel, 'no-answer') end
    end)
end

---Ends a group ring nobody picked up: every remaining target stops ringing and the caller is told.
---@param ring table ring from `groupRings`
local function expireGroupRing(ring)
    if not RING_TIMEOUT then return end
    SetTimeout(RING_TIMEOUT, function()
        if groupRings[ring.channel] ~= ring then return end
        groupRings[ring.channel] = nil
        for tsrc in pairs(ring.targets) do
            TriggerClientEvent('sd-phone:client:call:ended', tsrc, { channel = ring.channel, reason = 'no-answer' })
        end
        TriggerClientEvent('sd-phone:client:call:ended', ring.caller.src, { channel = ring.channel, reason = 'no-answer' })

        -- Server-local lifecycle event: the group ring ended unanswered. Ahead of the log write,
        -- which yields, so the targets' audible ring clears with their phones.
        local call = eventRing(ring)
        call.answered = false
        call.duration = 0
        call.reason   = 'no-answer'
        TriggerEvent('sd-phone:server:call:ended', call)

        logCall(ring.caller.cid, ring.display.number ~= '' and ring.display.number or ring.display.name,
                ring.display.name, 'outgoing', 0)
    end)
end

---@type number|false Seconds a live call tolerates a signal too weak to hold it, false to never drop.
local DROP_AFTER = (function()
    local cfg = config.CellTowers
    local n = cfg and cfg.DropCallsAfter
    if n == false or n == nil then return false end
    return math.max(0, tonumber(n) or 0)
end)()

---@type integer Milliseconds between coverage sweeps while at least one call is live.
local COVERAGE_MS = 2000
---@type integer Milliseconds between sweeps while nothing is connected.
local COVERAGE_IDLE_MS = 5000

---@type table<number, number> Channel -> os.time() a participant first fell below call signal.
local losingSignal = {}

---Whether one leg of a call still has the signal to hold it. A payphone leg is a landline, so it
---always does; an unresolvable player is left alone rather than cut off.
---@param party table session side, { src, cid, ... }
---@param isPayphone boolean
---@return boolean
local function legHasSignal(party, isPayphone)
    if isPayphone then return true end
    if not party or not party.src then return true end
    return service.allows(party.src, 'call')
end

---Ends a call because coverage went and tells each side whose signal was the one that went, so
---the phone can raise the dialog. Only that fact travels: the wording and its translation are the
---NUI's business.
---@param channel number
---@param s table live session
---@param callerOk boolean caller still had signal
---@param calleeOk boolean callee still had signal
local function dropForNoService(channel, s, callerOk, calleeOk)
    local caller, callee = s.caller, s.callee
    endCall(channel, 'noservice')

    if caller and caller.src then
        TriggerClientEvent('sd-phone:client:call:dropped', caller.src, { lost = not callerOk })
    end
    if callee and callee.src then
        TriggerClientEvent('sd-phone:client:call:dropped', callee.src, { lost = not calleeOk })
    end
end

-- Coverage watch. There is no event for "player walked out of range", so a live call has to be
-- looked at; the sweep is bounded by the number of connected calls rather than players, and idles
-- when nothing is up. Ringing calls are left alone: an unanswered ring ends on its own.
CreateThread(function()
    if DROP_AFTER == false then return end
    while true do
        if next(sessions) == nil then
            losingSignal = {}
            Wait(COVERAGE_IDLE_MS)
        else
            local now = os.time()
            for channel, s in pairs(sessions) do
                if s.state ~= 'active' then
                    losingSignal[channel] = nil
                else
                    local callerOk = legHasSignal(s.caller, s.payphoneSide == 'caller')
                    local calleeOk = legHasSignal(s.callee, s.payphoneSide == 'callee')
                    if callerOk and calleeOk then
                        losingSignal[channel] = nil
                    else
                        local since = losingSignal[channel] or now
                        losingSignal[channel] = since
                        if now - since >= DROP_AFTER then
                            losingSignal[channel] = nil
                            dropForNoService(channel, s, callerOk, calleeOk)
                        end
                    end
                end
            end
            Wait(COVERAGE_MS)
        end
    end
end)

---@type integer Dial budget window in ms.
local DIAL_WINDOW = 30000
---@type integer Dials allowed per window, counted even when the dial fails. Redialling a busy
---number a few times in a row is normal; nobody places ten calls in half a minute, while a
---dial/hangup loop that used to broadcast a booth ring per pass is cut to this.
local DIAL_PER_WINDOW = 10

---Starts a call to a dialed number. Rejects when the caller is mid-call/ring or in airplane
---mode, the number is unassigned, or the callee is unreachable, silenced by Focus, blocked, or
---busy.
---@param source number caller server id
---@param payload { number?: string, video?: boolean } video places it as a video call rather than a voice call
---@return table
function actions.dial(source, payload)
    if type(payload) ~= 'table' then payload = {} end
    local cid = player.getIdentifier(source)
    if not cid then return fail('calls.playerNotFound', 'Player not found') end

    local dialed = digits(payload.number)
    if dialed == '' then return fail('calls.noNumberDialed', 'No number dialed') end
    if sessionForSource(source) or ringForSource(source) or boothRingForSource(source) then return fail('calls.alreadyCall', 'You are already on a call') end
    if not util.rateLimit(cid, 'call:dial', DIAL_WINDOW, DIAL_PER_WINDOW) then return fail('calls.slowDown', 'Slow down') end
    if settings.isAirplane(cid) then return fail('calls.airplaneMode', 'Airplane Mode is on') end
    if not service.allows(source, 'call') then return fail('calls.noService', 'No Service') end
    local muted = moderation.guard(cid, 'calls'); if muted then return muted end

    local myNumber = settings.ensurePhoneNumber(cid)
    -- Number-dependent: no number in service (device mode with the SIM out) can't place a call.
    -- In legacy/stock a resolvable caller always has a number, so this never trips.
    if not myNumber or digits(myNumber) == '' then
        return fail('calls.noServiceInstallSimCard', 'No service. Install a SIM card to place calls.')
    end
    if digits(myNumber) == dialed then return fail('calls.canTCallYourself', 'You can\'t call yourself') end

    -- Emergency and company lines resolve ahead of the player-number lookup, so a citizen who
    -- happens to hold a short number can never shadow 911. Required lazily because
    -- server.services.actions requires this module at load: a top-level require here would
    -- close the cycle. Lua caches the module, so this costs a table lookup per dial.
    local services = require 'server.services.actions'
    local lineJob  = services.jobForCallNumber(dialed)
    if lineJob then return services.callCompany(source, { job = lineJob }) end

    local targetCid
    dialed, targetCid = settings.resolveNumber(dialed)
    if digits(myNumber) == dialed then return fail('calls.canTCallYourself', 'You can\'t call yourself') end
    if not targetCid then
        -- Not a player number: a payphone booth rings physically instead.
        local pcfg = config.Payphone
        if pcfg and pcfg.Enabled and pcfg.Inbound and pcfg.Inbound.Enabled ~= false then
            local location = payphones.locationForNumber(dialed)
            if location then
                local channel = nextChannel
                nextChannel = nextChannel + 1
                local heard = listenersNear(location)
                boothRings[channel] = {
                    channel     = channel,
                    location    = location,
                    boothNumber = dialed,
                    heard       = heard,
                    caller      = { src = source, cid = cid, name = player.getName(source), number = digits(myNumber) },
                }
                TriggerClientEvent('sd-phone:client:call:outgoing', source, {
                    channel = channel,
                    name    = contactNameFor(cid, dialed),
                    number  = dialed,
                })
                for lsrc in pairs(heard) do
                    TriggerClientEvent('sd-phone:client:payphone:ringStart', lsrc, { channel = channel, location = location })
                end
                local ringChannel = channel
                SetTimeout(tonumber(pcfg.Inbound.RingTimeout) or 30000, function()
                    cancelBoothRing(ringChannel, 'no-answer')
                end)
                return ok({ channel = channel })
            end
        end
        return fail('calls.numberNotService', 'Number not in service')
    end

    -- The number resolved to a real character, so every refusal from here down is the callee
    -- being unavailable rather than the number being wrong: each one carries the mailbox the
    -- phone may offer to record onto. A blocked caller is told the same thing as an offline one
    -- and may still record, because the refusal is the only place a block could be read from.
    -- The contact lookup is a query, so it is paid on the refusal path only.
    ---@param key string catalogue key for the refusal
    ---@param message string English refusal text
    ---@return table refusal envelope carrying data.voicemail
    local function unavailable(key, message)
        local res = fail(key, message)
        res.data = { voicemail = { number = dialed, name = contactNameFor(cid, dialed) } }
        voicemailOffers.record(cid, dialed)
        return res
    end

    -- Any-phone resolver: a call rings the target even when the dialed number sits on the
    -- OTHER phone in their pocket (unlike UI pushes, which only land on the active phone).
    local targetSrc = player.getAnySourceByIdentifier(targetCid)
    if not targetSrc then return unavailable('calls.numberCurrentlyUnavailable', 'This number is currently unavailable') end
    if not reachable(targetSrc) then return unavailable('calls.numberCurrentlyUnavailable', 'This number is currently unavailable') end
    if settings.isAirplane(targetCid) then return unavailable('calls.numberCurrentlyUnavailable', 'This number is currently unavailable') end
    if settings.isDnd(targetCid) then return unavailable('calls.unavailable', 'Unavailable') end
    if not service.allows(targetSrc, 'call') then return unavailable('calls.numberCurrentlyUnavailable', 'This number is currently unavailable') end
    if contacts.isBlocked(targetCid, digits(myNumber)) then return unavailable('calls.numberCurrentlyUnavailable', 'This number is currently unavailable') end
    if sessionForSource(targetSrc) or ringForSource(targetSrc) or boothRingForSource(targetSrc) then return unavailable('calls.lineBusy', 'Line busy') end

    -- A video call is a call placed AS a video call, not one upgraded partway through: the callee
    -- is told at ring time so their phone can present it as a video call, and answering opens the
    -- picture straight away rather than asking a second time.
    local wantsVideo = payload.video == true

    local withheld = not settings.getCallerId(cid)
    local myDigits = digits(myNumber)

    -- Every label is resolved BEFORE the session exists. These are queries, and they used to run
    -- between registering the call and ringing the callee: a caller who hung up in that gap had
    -- their teardown reach the callee first, then the ring landed on a call that no longer
    -- existed and rang forever - Decline had nothing to decline.
    local outgoingName = contactNameFor(cid, dialed)
    local incomingName = withheld and '' or contactNameFor(targetCid, myDigits)

    -- The lookups yield, so both lines are checked again with nothing in between from here on.
    if sessionForSource(source) or ringForSource(source) or boothRingForSource(source) then return fail('calls.alreadyCall', 'You are already on a call') end
    if not GetPlayerName(targetSrc) then return unavailable('calls.numberCurrentlyUnavailable', 'This number is currently unavailable') end
    if sessionForSource(targetSrc) or ringForSource(targetSrc) or boothRingForSource(targetSrc) then return unavailable('calls.lineBusy', 'Line busy') end

    local channel = nextChannel
    nextChannel = nextChannel + 1

    sessions[channel] = {
        channel   = channel,
        state     = 'ringing',
        startedAt = nil,
        video     = wantsVideo,
        withheld  = withheld,
        caller    = { src = source,    cid = cid,       name = player.getName(source),    number = myDigits },
        callee    = { src = targetSrc, cid = targetCid, name = player.getName(targetSrc), number = dialed },
    }

    TriggerClientEvent('sd-phone:client:call:outgoing', source, {
        channel = channel,
        name    = outgoingName,
        number  = dialed,
        video   = wantsVideo,
    })
    TriggerClientEvent('sd-phone:client:call:incoming', targetSrc, {
        channel  = channel,
        name     = incomingName,
        number   = withheld and '' or myDigits,
        video    = wantsVideo,
    })

    -- Server-local lifecycle event: a 1:1 call started ringing.
    -- Captured first: a lifecycle handler may yield, and the session can end while it does.
    local session = sessions[channel]
    expireSession(session)
    TriggerEvent('sd-phone:server:call:started', eventCall(session))

    return ok({ channel = channel })
end

---The party a given member sees as the call's title: their opposite leg on a 1:1, and the original
---caller for anyone merged in. The roster lists everyone EXCEPT this one and the member themselves,
---so an ordinary two-party call reports an empty roster rather than naming the person already on
---screen - the phone reads a non-empty roster as "this is a conference".
---@param s table session from `sessions`
---@param me table the member being addressed
---@return table party
local function titlePartyFor(s, me)
    if s.caller.src == me.src then return s.callee end
    return callerShownTo(s)
end

---Pushes the current conference roster to every live member, so each phone can name who else is
---on the line. Each recipient gets the members that are neither themselves nor their title party.
---@param s table session from `sessions`
local function pushRoster(s)
    local members = membersOf(s)
    for _, me in ipairs(members) do
        local title  = titlePartyFor(s, me)
        local others = {}
        for _, p in ipairs(members) do
            if p.src ~= me.src and p.src ~= title.src then
                others[#others + 1] = {
                    name   = contactNameFor(me.cid, p.number) or p.name,
                    number = p.number,
                }
            end
        end
        TriggerClientEvent('sd-phone:client:call:roster', me.src, {
            channel = s.channel,
            others  = others,
            pending = s.pending and {
                name   = contactNameFor(me.cid, s.pending.number) or s.pending.name,
                number = s.pending.number,
            } or nil,
        })
    end
end

actions.pushRoster = pushRoster

---Withdraws a conference invite nobody answered, leaving the call it was for untouched.
---@param s table session from `sessions`
---@param invite table the `s.pending` entry the timer was started for
local function expireInvite(s, invite)
    if not RING_TIMEOUT then return end
    SetTimeout(RING_TIMEOUT, function()
        if sessions[s.channel] ~= s or s.pending ~= invite then return end
        s.pending = nil
        TriggerClientEvent('sd-phone:client:call:ended', invite.src, { channel = s.channel, reason = 'no-answer' })
        pushRoster(s)
        local shownCaller = callerShownTo(s)
        logCall(invite.cid, shownCaller.number, shownCaller.name, 'missed', 0)
        pushPhoneBadge(invite.src)
    end)
end

---@type integer Most parties one conference may hold, the two original legs included. Three is
---what the phone's UI is built to name and what a voice channel stays intelligible at.
local MAX_CONFERENCE <const> = 3

---Rings a third party into a call that is already live, the conference equivalent of dial. Only a
---member of the call may add, the call has to be answered, and one add may be in flight at a time.
---The target rings on the SAME channel, so answering drops them straight into the conversation
---rather than opening a second call that then has to be merged.
---@param source number adding member's server id
---@param payload { number?: string }
---@return table
function actions.addCall(source, payload)
    if type(payload) ~= 'table' then payload = {} end
    local cid = player.getIdentifier(source)
    if not cid then return fail('calls.playerNotFound', 'Player not found') end

    local channel, s = sessionForSource(source)
    if not s or not channel then return fail('calls.notCall', 'You are not on a call') end
    if not isMember(s, source) then return fail('calls.notCall', 'You are not on a call') end
    if s.state ~= 'active' then return fail('calls.waitCallConnect', 'Wait for the call to connect') end
    if s.pending then return fail('calls.alreadyAddingSomeone', 'Already adding someone') end
    if #membersOf(s) >= MAX_CONFERENCE then return fail('calls.callFull', 'This call is full') end

    local dialed = digits(payload.number)
    if dialed == '' then return fail('calls.noNumberDialed', 'No number dialed') end
    if not util.rateLimit(cid, 'call:dial', DIAL_WINDOW, DIAL_PER_WINDOW) then return fail('calls.slowDown', 'Slow down') end
    if settings.isAirplane(cid) then return fail('calls.airplaneMode', 'Airplane Mode is on') end
    if not service.allows(source, 'call') then return fail('calls.noService', 'No Service') end
    local muted = moderation.guard(cid, 'calls'); if muted then return muted end

    local myNumber = digits(settings.ensurePhoneNumber(cid) or '')
    if myNumber == '' then return fail('calls.noServiceInstallSimCard', 'No service. Install a SIM card to place calls.') end
    local targetCid
    dialed, targetCid = settings.resolveNumber(dialed)
    if myNumber == dialed then return fail('calls.canTAddYourself', 'You can\'t add yourself') end

    -- Anyone already on this call, dialed by their own number, is the commonest mis-add and
    -- reads as "line busy" through the generic guard below, which is the wrong explanation.
    for _, p in ipairs(membersOf(s)) do
        if p.number ~= '' and p.number == dialed then return fail('calls.theyAlreadyCall', 'They are already on this call') end
    end

    if not targetCid then return fail('calls.numberNotService', 'Number not in service') end

    local targetSrc = player.getAnySourceByIdentifier(targetCid)
    if not targetSrc then return fail('calls.numberCurrentlyUnavailable', 'This number is currently unavailable') end
    if not reachable(targetSrc) then return fail('calls.numberCurrentlyUnavailable', 'This number is currently unavailable') end
    if settings.isAirplane(targetCid) then return fail('calls.numberCurrentlyUnavailable', 'This number is currently unavailable') end
    if settings.isDnd(targetCid) then return fail('calls.unavailable', 'Unavailable') end
    if not service.allows(targetSrc, 'call') then return fail('calls.numberCurrentlyUnavailable', 'This number is currently unavailable') end
    if contacts.isBlocked(targetCid, myNumber) then return fail('calls.numberCurrentlyUnavailable', 'This number is currently unavailable') end
    if sessionForSource(targetSrc) or ringForSource(targetSrc) or boothRingForSource(targetSrc) then return fail('calls.lineBusy', 'Line busy') end

    -- Resolved before the invite exists, then everything checked again with nothing in between:
    -- the call could have ended, or another add landed, while the query ran (see actions.dial).
    local incomingName = contactNameFor(targetCid, myNumber)
    if sessions[channel] ~= s or s.state ~= 'active' or not isMember(s, source) then return fail('calls.notCall', 'You are not on a call') end
    if s.pending then return fail('calls.alreadyAddingSomeone', 'Already adding someone') end
    if #membersOf(s) >= MAX_CONFERENCE then return fail('calls.callFull', 'This call is full') end
    if not GetPlayerName(targetSrc) then return fail('calls.numberCurrentlyUnavailable', 'This number is currently unavailable') end
    if sessionForSource(targetSrc) or ringForSource(targetSrc) or boothRingForSource(targetSrc) then return fail('calls.lineBusy', 'Line busy') end

    s.pending = {
        src    = targetSrc,
        cid    = targetCid,
        name   = player.getName(targetSrc),
        number = dialed,
        by     = source,
    }

    TriggerClientEvent('sd-phone:client:call:incoming', targetSrc, {
        channel = channel,
        name    = incomingName,
        number  = myNumber,
    })
    -- Timer first: pushRoster runs queries, and an invite declined meanwhile would hand the
    -- timer a nil invite to index when it fires.
    expireInvite(s, s.pending)
    pushRoster(s)

    return ok({ channel = channel })
end

---Places a 1:1 call with a caller identity that isn't the player's phone (a street payphone).
---The caller needs no phone number; the callee sees callerName/callerNumber. An empty
---callerNumber rings as withheld and leaves no recents row.
---@param source number caller server id
---@param payload { number?: string, callerName?: string, callerNumber?: string }
---@return table result { success, data = { channel } }
function actions.dialPayphone(source, payload)
    if type(payload) ~= 'table' then payload = {} end
    local cid = player.getIdentifier(source)
    if not cid then return fail('calls.playerNotFound', 'Player not found') end

    local dialed = digits(payload.number)
    if dialed == '' then return fail('calls.noNumberDialed', 'No number dialed') end
    if sessionForSource(source) or ringForSource(source) then return fail('calls.alreadyCall', 'You are already on a call') end
    -- Shares the dial budget: a booth is just another way to place the same call.
    if not util.rateLimit(cid, 'call:dial', DIAL_WINDOW, DIAL_PER_WINDOW) then return fail('calls.slowDown', 'Slow down') end
    local muted = moderation.guard(cid, 'calls'); if muted then return muted end

    local callerNumber = digits(payload.callerNumber)
    local callerName   = tostring(payload.callerName or 'Payphone'):sub(1, 32)
    if callerNumber ~= '' and callerNumber == dialed then return fail('calls.canTCallPayphone', "You can't call this payphone") end

    local targetCid
    dialed, targetCid = settings.resolveNumber(dialed)
    if not targetCid then return fail('calls.numberNotService', 'Number not in service') end

    local targetSrc = player.getAnySourceByIdentifier(targetCid)
    if not targetSrc then return fail('calls.numberCurrentlyUnavailable', 'This number is currently unavailable') end
    if not reachable(targetSrc) then return fail('calls.numberCurrentlyUnavailable', 'This number is currently unavailable') end
    if settings.isAirplane(targetCid) then return fail('calls.numberCurrentlyUnavailable', 'This number is currently unavailable') end
    if settings.isDnd(targetCid) then return fail('calls.unavailable', 'Unavailable') end
    if not service.allows(targetSrc, 'call') then return fail('calls.numberCurrentlyUnavailable', 'This number is currently unavailable') end
    if callerNumber ~= '' and contacts.isBlocked(targetCid, callerNumber) then return fail('calls.numberCurrentlyUnavailable', 'This number is currently unavailable') end
    if sessionForSource(targetSrc) or ringForSource(targetSrc) or boothRingForSource(targetSrc) then return fail('calls.lineBusy', 'Line busy') end

    -- Resolved before the session exists, then both lines checked again: see actions.dial.
    local incomingName = (callerNumber ~= '' and contactNameFor(targetCid, callerNumber)) or callerName
    if sessionForSource(source) or ringForSource(source) or boothRingForSource(source) then return fail('calls.alreadyCall', 'You are already on a call') end
    if not GetPlayerName(targetSrc) then return fail('calls.numberCurrentlyUnavailable', 'This number is currently unavailable') end
    if sessionForSource(targetSrc) or ringForSource(targetSrc) or boothRingForSource(targetSrc) then return fail('calls.lineBusy', 'Line busy') end

    local channel = nextChannel
    nextChannel = nextChannel + 1

    sessions[channel] = {
        channel   = channel,
        state     = 'ringing',
        startedAt = nil,
        payphoneSide = 'caller',
        caller    = { src = source,    cid = cid,       name = callerName,                number = callerNumber },
        callee    = { src = targetSrc, cid = targetCid, name = player.getName(targetSrc), number = dialed },
    }

    TriggerClientEvent('sd-phone:client:payphone:outgoing', source, { channel = channel, number = dialed })
    TriggerClientEvent('sd-phone:client:call:incoming', targetSrc, {
        channel = channel,
        name    = incomingName,
        number  = callerNumber,
    })

    -- Captured first: a lifecycle handler may yield, and the session can end while it does.
    local session = sessions[channel]
    expireSession(session)
    TriggerEvent('sd-phone:server:call:started', eventCall(session))

    return ok({ channel = channel })
end

---Promotes a ringing booth into a live 1:1 call: the answering player becomes the callee with
---the booth's identity, both sides join voice, and the ring stops everywhere.
---@param source number answering player server id
---@param channel number ringing booth channel
---@return table result { success, data = { channel, number, callerName } }
function actions.answerBoothRing(source, channel)
    local ring = boothRings[tonumber(channel) or -1]
    if not ring then return fail('calls.phoneHasStoppedRinging', 'This phone has stopped ringing') end
    if ring.caller.src == source then return fail('calls.canTAnswerOwnCall', "You can't answer your own call") end
    if sessionForSource(source) or ringForSource(source) then return fail('calls.alreadyCall', 'You are already on a call') end

    local cid = player.getIdentifier(source)
    if not cid then return fail('calls.playerNotFound', 'Player not found') end

    boothRings[ring.channel] = nil
    stopBoothRing(ring)

    sessions[ring.channel] = {
        channel      = ring.channel,
        state        = 'active',
        startedAt    = os.time(),
        payphoneSide = 'callee',
        caller       = ring.caller,
        callee       = { src = source, cid = cid, name = (config.Payphone and config.Payphone.CallerLabel) or 'Payphone', number = ring.boothNumber },
    }

    setVoice(ring.caller.src, ring.channel)
    setVoice(source, ring.channel)
    TriggerClientEvent('sd-phone:client:call:connected', ring.caller.src, { channel = ring.channel })

    -- Server-local lifecycle event: the booth was picked up. The session is born active, so this
    -- is `answered` and never `started`, which would publish the answerer as ringing.
    local call = eventCall(sessions[ring.channel])
    call.startedAt = sessions[ring.channel].startedAt
    TriggerEvent('sd-phone:server:call:answered', call)

    return ok({ channel = ring.channel, number = ring.boothNumber, callerName = ring.caller.name })
end

---Rings a set of recipients at once (server-side callers only). Unavailable recipients are
---filtered out; the first to accept is connected and the rest are cancelled.
---@param source number caller server id
---@param targets { src: number, cid: string }[] server-built recipient list
---@param displayName string what the caller sees they're calling (e.g. 'Police')
---@param displayNumber? string
---@return table
function actions.callGroup(source, targets, displayName, displayNumber)
    local cid = player.getIdentifier(source)
    if not cid then return fail('calls.playerNotFound', 'Player not found') end
    if sessionForSource(source) or ringForSource(source) then return fail('calls.alreadyCall', 'You are already on a call') end
    if settings.isAirplane(cid) then return fail('calls.airplaneMode', 'Airplane Mode is on') end
    if not service.allows(source, 'call') then return fail('calls.noService', 'No Service') end

    local myNumber = digits(settings.ensurePhoneNumber(cid))

    local ringTargets = {}
    for _, t in ipairs(targets) do
        if t.src and t.src ~= source
            and not sessionForSource(t.src) and not ringForSource(t.src)
            and not settings.isAirplane(t.cid) and not settings.isDnd(t.cid) and reachable(t.src)
            and service.allows(t.src, 'call') then
            ringTargets[t.src] = {
                src    = t.src,
                cid    = t.cid,
                name   = player.getName(t.src),
                number = digits(settings.getPhoneNumber(t.cid)),
            }
        end
    end
    if next(ringTargets) == nil then return fail('calls.noOneAvailableRightNow', 'No one is available right now') end

    -- One contact query per target, all of them BEFORE the ring exists. They used to run between
    -- registering the ring and ringing each target: a caller who hung up meanwhile ended the ring
    -- for everyone, and every target not yet reached was then rung for a ring that was gone - so
    -- their phone (and the ring bystanders hear) never stopped. See actions.dial.
    local names = {}
    for tsrc, t in pairs(ringTargets) do names[tsrc] = contactNameFor(t.cid, myNumber) end

    -- The queries yield: the caller and every target are checked again with nothing in between.
    if sessionForSource(source) or ringForSource(source) or boothRingForSource(source) then return fail('calls.alreadyCall', 'You are already on a call') end
    for tsrc in pairs(ringTargets) do
        if not GetPlayerName(tsrc) or sessionForSource(tsrc) or ringForSource(tsrc) or boothRingForSource(tsrc) then
            ringTargets[tsrc] = nil
        end
    end
    if next(ringTargets) == nil then return fail('calls.noOneAvailableRightNow', 'No one is available right now') end

    local channel = nextChannel
    nextChannel = nextChannel + 1
    groupRings[channel] = {
        channel = channel,
        caller  = { src = source, cid = cid, name = player.getName(source), number = myNumber },
        targets = ringTargets,
        display = { name = displayName, number = digits(displayNumber) },
    }

    TriggerClientEvent('sd-phone:client:call:outgoing', source, {
        channel = channel, name = displayName, number = digits(displayNumber),
    })
    for tsrc in pairs(ringTargets) do
        TriggerClientEvent('sd-phone:client:call:incoming', tsrc, {
            channel = channel,
            name    = names[tsrc],
            number  = myNumber,
        })
    end

    -- Server-local lifecycle event: a company/group ring started.
    local ring = groupRings[channel]
    expireGroupRing(ring)
    TriggerEvent('sd-phone:server:call:started', eventRing(ring))

    return ok({ channel = channel })
end

---Callee answers. On a group ring the first acceptor is promoted into an active session and
---every other ringer is cancelled. Joins both sides to the pma-voice channel.
---@param source number
---@param payload { channel?: number }
---@return table
function actions.accept(source, payload)
    if type(payload) ~= 'table' then payload = {} end
    local channel = tonumber(payload.channel)

    local dev = devRings[source]
    if dev and channel == dev.channel then
        devRings[source] = nil
        devFake[source] = { channel = dev.channel, number = dev.number, name = dev.name, startedAt = os.time() }
        TriggerClientEvent('sd-phone:client:call:connected', source, { channel = dev.channel })
        local call = devEvent(source, dev)
        call.startedAt = os.time()
        TriggerEvent('sd-phone:server:call:answered', call)
        return ok({ channel = dev.channel })
    end

    local ring = channel and groupRings[channel]
    if ring then
        local t = ring.targets[source]
        if not t then
            -- Not (or no longer) one of the ring's targets: stop whatever this phone is ringing for.
            if ring.caller.src ~= source then
                TriggerClientEvent('sd-phone:client:call:ended', source, { channel = channel, reason = 'answered' })
            end
            return fail('calls.callNoLongerActive', 'Call no longer active')
        end
        groupRings[channel] = nil
        for other in pairs(ring.targets) do
            if other ~= source then
                TriggerClientEvent('sd-phone:client:call:ended', other, { channel = channel, reason = 'answered' })
            end
        end
        sessions[channel] = {
            channel = channel, state = 'active', startedAt = os.time(),
            company = ring.display.name,
            caller  = ring.caller,
            callee  = {
                src    = t.src, cid = t.cid,
                name   = ring.display.name,
                number = ring.display.number ~= '' and ring.display.number or t.number,
            },
        }
        setVoice(ring.caller.src, channel)
        setVoice(t.src, channel)
        TriggerClientEvent('sd-phone:client:call:connected', ring.caller.src, { channel = channel })
        TriggerClientEvent('sd-phone:client:call:connected', t.src, { channel = channel })

        -- Server-local lifecycle event: the group ring was answered.
        local s = sessions[channel]
        local call = eventCall(s)
        call.startedAt = s.startedAt
        TriggerEvent('sd-phone:server:call:answered', call)

        return ok({ channel = channel })
    end

    local s = channel and sessions[channel]
    if not s then
        -- The call is gone but this phone is still offering to answer it: end it there, or the
        -- ring carries on with nothing behind it (see actions.decline).
        if channel then
            TriggerClientEvent('sd-phone:client:call:ended', source, { channel = channel, reason = 'hangup' })
        end
        return fail('calls.callNoLongerActive', 'Call no longer active')
    end

    -- Conference join: the call is already up and this is the third party being added to it, so
    -- there is no state change to make - they simply come onto the channel everyone else is on.
    if s.pending and s.pending.src == source then
        local joiner = s.pending
        s.pending = nil
        joiner.joinedAt = os.time()
        -- Who they answered, kept for their recents row: the conference outlives whoever added
        -- them, so reading it back off the session at teardown could name someone who has left.
        joiner.addedName   = s.caller.name
        joiner.addedNumber = s.caller.number

        s.merged = s.merged or {}
        s.merged[source] = joiner

        setVoice(source, channel)
        TriggerClientEvent('sd-phone:client:call:connected', source, { channel = channel })

        -- Video is two-ended and peerSrc stops resolving the moment a conference forms, so any
        -- picture already running has to be closed rather than left on a frame that will never
        -- update again. Harmless for the two originals when no video was up.
        TriggerClientEvent('sd-phone:client:call:video:stop', s.caller.src)
        TriggerClientEvent('sd-phone:client:call:video:stop', s.callee.src)

        pushRoster(s)

        local call = eventCall(s)
        call.startedAt = s.startedAt
        call.joined    = eventParty(joiner)
        TriggerEvent('sd-phone:server:call:merged', call)

        return ok({ channel = channel })
    end

    if s.callee.src ~= source then
        if not isMember(s, source) then
            TriggerClientEvent('sd-phone:client:call:ended', source, { channel = channel, reason = 'hangup' })
        end
        return fail('calls.notCall2', 'Not your call')
    end
    if s.state ~= 'ringing' then return fail('calls.callNotRinging', 'Call not ringing') end

    s.state = 'active'
    s.startedAt = os.time()

    setVoice(s.caller.src, channel)
    setVoice(s.callee.src, channel)

    TriggerClientEvent('sd-phone:client:call:connected', s.caller.src, { channel = channel })
    TriggerClientEvent('sd-phone:client:call:connected', s.callee.src, { channel = channel })

    -- Answered video call: both sides open the picture immediately, with no request/accept round
    -- trip, because placing the call WAS the request. Driven from here rather than from the
    -- Accept button's own handler, so answering through any other path - an export, a companion
    -- device - still opens video, and so the two ends can never disagree on who offers.
    if s.video then
        TriggerClientEvent('sd-phone:client:call:video:begin', s.caller.src, { initiator = true })
        TriggerClientEvent('sd-phone:client:call:video:begin', s.callee.src, { initiator = false })
    end

    -- Server-local lifecycle event: the call was answered.
    local call = eventCall(s)
    call.startedAt = s.startedAt
    TriggerEvent('sd-phone:server:call:answered', call)

    return ok({ channel = channel })
end

---Callee declines. On a group ring a decline drops that recipient; the last decline tears the
---ring down. On a 1:1 session only the callee may decline. Unknown channels return success.
---@param source number
---@param payload { channel?: number }
---@return table
function actions.decline(source, payload)
    if type(payload) ~= 'table' then payload = {} end
    local channel = tonumber(payload.channel)

    if devRings[source] and channel == devRings[source].channel then
        endDevRing(source, 'declined')
        return ok()
    end

    local ring = channel and groupRings[channel]
    if ring then
        if ring.targets[source] then
            ring.targets[source] = nil
            statebags.dropRinger(channel, source)
            TriggerClientEvent('sd-phone:client:call:ended', source, { channel = channel, reason = 'declined' })
            if next(ring.targets) == nil then
                groupRings[channel] = nil
                TriggerClientEvent('sd-phone:client:call:ended', ring.caller.src, { channel = channel, reason = 'unavailable' })

                -- Server-local lifecycle event: the group ring ended unanswered.
                local call = eventRing(ring)
                call.answered = false
                call.duration = 0
                call.reason   = 'declined'
                TriggerEvent('sd-phone:server:call:ended', call, source)

                logCall(ring.caller.cid, ring.display.number ~= '' and ring.display.number or ring.display.name,
                        ring.display.name, 'outgoing', 0)
            end
        elseif ring.caller.src ~= source then
            -- Not on this ring at all, so whatever the phone is ringing for is stale.
            TriggerClientEvent('sd-phone:client:call:ended', source, { channel = channel, reason = 'declined' })
        end
        return ok()
    end

    local s = channel and sessions[channel]
    if not s then
        -- The call is already gone (the caller hung up, it timed out, or the ring reached this
        -- phone after its own end). The phone is still ringing for it, and a bare ok() gave it
        -- nothing to act on: Decline did nothing and the ring looped until another call came in.
        if channel then
            TriggerClientEvent('sd-phone:client:call:ended', source, { channel = channel, reason = 'declined' })
        end
        return ok()
    end

    -- A third party turning down a conference invite leaves the original call untouched: only
    -- the invite is cancelled, and the members are told so the "adding..." row clears.
    if s.pending and s.pending.src == source then
        local declined = s.pending
        s.pending = nil
        TriggerClientEvent('sd-phone:client:call:ended', source, { channel = channel, reason = 'declined' })
        pushRoster(s)
        local shownCaller = callerShownTo(s)
        logCall(declined.cid, shownCaller.number, shownCaller.name, 'missed', 0)
        pushPhoneBadge(source)
        return ok()
    end

    if s.callee.src ~= source then
        -- A member of the call declining is a no-op; anyone else is ringing for a call that is not
        -- theirs, so their phone is told to stop.
        if not isMember(s, source) then
            TriggerClientEvent('sd-phone:client:call:ended', source, { channel = channel, reason = 'declined' })
        end
        return fail('calls.notCall2', 'Not your call')
    end

    endCall(channel, 'declined', source)
    return ok()
end

---Removes a merged third party from a live conference without touching the call itself: they drop
---out of voice, the remaining members keep talking, and their recents row is written now rather
---than at teardown. No-op unless `src` really is merged into `s`.
---@param s table session from `sessions`
---@param src number leaving member's server id
---@param reason string
---@return boolean left true when someone was actually removed
local function leaveConference(s, src, reason)
    local m = s.merged and s.merged[src]
    if not m then return false end

    s.merged[src] = nil
    if next(s.merged) == nil then s.merged = nil end

    setVoice(src, 0)
    dropSpeaker(src)
    TriggerClientEvent('sd-phone:client:call:ended', src, { channel = s.channel, reason = reason })
    local duration = m.joinedAt and (os.time() - m.joinedAt) or 0

    local call = eventCall(s)
    call.left = eventParty(m)
    TriggerEvent('sd-phone:server:call:left', call, src)

    pushRoster(s)
    logCall(m.cid, m.addedNumber or s.caller.number, m.addedName or s.caller.name, 'incoming', duration)
    return true
end

---Either party hangs up. A group-ring caller hanging up cancels the whole ring; a recipient
---hanging up is a decline. Unknown channels return success.
---@param source number
---@param payload { channel?: number }
---@return table
function actions.hangup(source, payload)
    if type(payload) ~= 'table' then payload = {} end
    local channel = tonumber(payload.channel)

    if endDevRing(source, 'hangup') then return ok() end

    local fake = devFake[source]
    devFake[source] = nil
    if fake and channel == fake.channel then
        TriggerClientEvent('sd-phone:client:call:ended', source, { channel = fake.channel, reason = 'hangup' })
        local call = devEvent(source, fake)
        call.answered, call.duration, call.reason = true, os.time() - fake.startedAt, 'hangup'
        TriggerEvent('sd-phone:server:call:ended', call, source)
        return ok()
    end

    local ring = channel and groupRings[channel]
    if ring then
        if ring.caller.src == source then
            groupRings[channel] = nil
            for tsrc in pairs(ring.targets) do
                TriggerClientEvent('sd-phone:client:call:ended', tsrc, { channel = channel, reason = 'hangup' })
            end
            TriggerClientEvent('sd-phone:client:call:ended', source, { channel = channel, reason = 'hangup' })

            -- Server-local lifecycle event: the caller cancelled the ring.
            local call = eventRing(ring)
            call.answered = false
            call.duration = 0
            call.reason   = 'hangup'
            TriggerEvent('sd-phone:server:call:ended', call, source)

            logCall(ring.caller.cid, ring.display.number ~= '' and ring.display.number or ring.display.name,
                    ring.display.name, 'outgoing', 0)
        elseif ring.targets[source] then
            return actions.decline(source, payload)
        end
        return ok()
    end

    local bring = channel and boothRings[channel]
    if bring and bring.caller.src == source then
        cancelBoothRing(channel, 'hangup')
        return ok()
    end

    local s = channel and sessions[channel]
    if not s then
        -- The channel is gone but the phone still thinks it is in the call, so end it there
        -- rather than answering a bare ok() it cannot act on.
        if channel then
            TriggerClientEvent('sd-phone:client:call:ended', source, { channel = channel, reason = 'hangup' })
        end
        return ok()
    end

    -- A third party hanging up is the same thing as declining the invite.
    if s.pending and s.pending.src == source then
        return actions.decline(source, payload)
    end

    -- A merged member leaves; the two original legs keep their call. Only an original leg
    -- hanging up ends it for everyone, which is the rule the recents logging already assumes.
    if leaveConference(s, source, 'hangup') then return ok() end

    if s.caller.src ~= source and s.callee.src ~= source then
        -- The channel is real but not theirs, so whatever their phone is showing is wrong.
        TriggerClientEvent('sd-phone:client:call:ended', source, { channel = channel, reason = 'hangup' })
        return fail('calls.notCall2', 'Not your call')
    end

    endCall(channel, 'hangup', source)
    return ok()
end

---Reports the caller's live call (or pending group ring) from their own perspective, or nil.
---Read-only and scoped to src's own session.
---@param source number
---@return table
function actions.current(source)
    local channel, s = sessionForSource(source)
    if not s then
        local rchannel, ring = ringForSource(source)
        if ring then
            if ring.caller.src == source then
                return ok({ channel = rchannel, phase = 'outgoing',
                            number = ring.display.number, name = ring.display.name, elapsed = 0 })
            end
            return ok({ channel = rchannel, phase = 'incoming',
                        number = ring.caller.number,
                        name   = contactNameFor(player.getIdentifier(source), ring.caller.number), elapsed = 0 })
        end
        -- A booth being rung from this phone: the phone shows it as an outgoing call, so a
        -- reconcile must not read it as "no call" and clear the screen while the booth rings.
        local bchannel, bring = boothRingForSource(source)
        if bring then
            return ok({ channel = bchannel, phase = 'outgoing', number = bring.boothNumber,
                        name = contactNameFor(player.getIdentifier(source), bring.boothNumber), elapsed = 0 })
        end
        -- /fakecall and /fakering have no session or ring behind them, so without this a reconcile
        -- would answer "no call" and wipe the panel the moment the phone is closed and reopened.
        local dring = devRings[source]
        if dring then
            return ok({ channel = dring.channel, phase = 'incoming', number = dring.number, name = dring.name, elapsed = 0 })
        end
        local fake = devFake[source]
        if fake then
            return ok({
                channel = fake.channel, phase = 'active',
                number  = fake.number,  name  = fake.name,
                elapsed = math.max(0, os.time() - fake.startedAt),
            })
        end
        return ok(nil)
    end

    local cid = player.getIdentifier(source)

    -- Being rung into a live conference looks like any other incoming call from here: the adder
    -- is who the phone should name, and the channel is the one already in progress.
    if s.pending and s.pending.src == source then
        local by = (isMember(s, s.pending.by) and s.pending.by == s.callee.src) and s.callee or s.caller
        return ok({
            channel = channel,
            phase   = 'incoming',
            number  = by.number,
            name    = contactNameFor(cid, by.number),
            elapsed = 0,
        })
    end

    local meCaller = s.caller.src == source
    local merged   = s.merged and s.merged[source]
    -- A merged third party has no opposite leg of their own, so they are titled by whoever's call
    -- they joined - the same party their ring named.
    local peer = merged and s.caller or (meCaller and s.callee or s.caller)
    local phase = s.state == 'active' and 'active' or (meCaller and 'outgoing' or 'incoming')
    local elapsed = (s.state == 'active' and s.startedAt) and (os.time() - s.startedAt) or 0

    -- Everyone except this player and whoever the title already names, so a plain 1:1 call hydrates
    -- with an empty roster and the Video / Add call buttons stay live.
    local others = {}
    for _, p in ipairs(membersOf(s)) do
        if p.src ~= source and p.src ~= peer.src then
            others[#others + 1] = { name = contactNameFor(cid, p.number) or p.name, number = p.number }
        end
    end

    return ok({
        channel = channel,
        phase   = phase,
        number  = peer.number,
        name    = contactNameFor(cid, peer.number),
        elapsed = elapsed,
        video   = s.video == true,
        others  = others,
        pending = s.pending and {
            name   = contactNameFor(cid, s.pending.number) or s.pending.name,
            number = s.pending.number,
        } or nil,
    })
end

-- Video calling layers on an existing voice call: audio stays on pma-voice, the picture is a
-- peer-to-peer WebRTC stream; the server only relays signaling to the sender's session peer.

---The source of the other party in `src`'s current call, or nil outside a live 1:1 session.
---
---A ringing call is not live. The session exists from the moment it is dialled, and the far side
---answers a recording peer with its microphone and a video peer with its camera, so resolving a
---peer here before the callee accepts would let a caller listen to someone who never picked up.
---
---A conference has no single peer, and the picture is a plain two-ended WebRTC connection with
---nowhere to put a third stream, so video is refused for as long as anyone is merged in. The call
---UI hides the Video button on the same condition; this is the half that cannot be lied to.
---@param src number
---@return number|nil
local function peerSrc(src)
    local _, s = sessionForSource(src)
    if not s or s.state ~= 'active' then return nil end
    if s.merged then return nil end
    if s.caller.src == src then return s.callee.src end
    if s.callee.src == src then return s.caller.src end
    return nil
end

---@type table<string, boolean> Signal kinds the video peer sends (web/src/apps/phone/calls/webrtc.ts).
local SIGNAL_KINDS = { offer = true, answer = true, ice = true }
---@type integer Byte ceiling on one signaling blob. A video SDP with the full codec list runs
---about 8 KB and a trickled candidate a couple of hundred bytes, so this is several times either.
local SIGNAL_BYTES = 32768
---@type integer Signal-relay budget window in ms.
local SIGNAL_WINDOW = 10000
---@type integer Relays allowed per window. One peer connection trickles a few dozen candidates
---while it negotiates and nothing afterwards, so this is many times the real burst.
local SIGNAL_PER_WINDOW = 200

---Registers or clears a dev fake call, so /fakecall survives the phone being closed and
---reopened. Called only by the dev command; nothing in the normal call flow touches it.
---@param src number
---@param info table|nil { channel, number, name, startedAt }, nil to clear
function actions.devFake(src, info)
    devFake[src] = info
end

---Starts a dev fake incoming ring: the phone gets a normal incoming-call push and the lifecycle
---event fires exactly as for a real ring, so state bags and the audible ring behave the same.
---Ends on its own after `info.seconds` unless answered, declined or hung up first.
---@param src number
---@param info table { channel, number, name, seconds }
---@return boolean started false while the player is already on a call or another fake
function actions.devRing(src, info)
    if sessionForSource(src) or ringForSource(src) or devRings[src] or devFake[src] then return false end
    devRings[src] = { channel = info.channel, number = info.number, name = info.name }
    TriggerClientEvent('sd-phone:client:call:incoming', src, {
        channel = info.channel, name = info.name, number = info.number, video = false,
    })
    TriggerEvent('sd-phone:server:call:started', devEvent(src, devRings[src]))
    SetTimeout(math.floor(info.seconds * 1000), function()
        local ring = devRings[src]
        if ring and ring.channel == info.channel then endDevRing(src, 'no-answer') end
    end)
    return true
end

---Relays a WebRTC signaling blob to the call peer. Dropped silently when the sender isn't in a
---live call, when the blob isn't the shape a peer sends, or when it is over budget.
---
---The blob is relayed verbatim, which is what lets one relay carry two peers: the client stamps
---`slot` ('video' or 'record') and routes the arriving blob to the matching connection. A call
---can have a video peer and a recording peer open at once, and their candidates must not be fed
---to each other.
---@param src number
---@param payload table { kind: string, slot?: string, sdp?: string, candidate?: table }
function actions.videoSignal(src, payload)
    if type(payload) ~= 'table' or not SIGNAL_KINDS[payload.kind] then return end
    if not util.smallTable(payload, 16, SIGNAL_BYTES) then return end
    local peer = peerSrc(src)
    if not peer then return end
    if not util.rateLimit(player.getIdentifier(src), 'call:videoSignal', SIGNAL_WINDOW, SIGNAL_PER_WINDOW) then return end
    TriggerClientEvent('sd-phone:client:call:video:signal', peer, payload)
end

---Tell the peer this side started recording, so their client adds its microphone to the peer and
---raises the indicator. There is no accept step: the far side is told, never asked, and the
---indicator is what makes that honest.
---@param src number
function actions.recordStart(src)
    local peer = peerSrc(src)
    if peer then TriggerClientEvent('sd-phone:client:call:record:start', peer) end
end

---Tell the peer this side stopped recording, so their client drops the mic track and clears the
---indicator. Also fired when the recorder's call ends.
---@param src number
function actions.recordStop(src)
    local peer = peerSrc(src)
    if peer then TriggerClientEvent('sd-phone:client:call:record:stop', peer) end
end

---Tell the peer this side wants to start video. Dropped silently outside a live call.
---@param src number
function actions.videoRequest(src)
    local peer = peerSrc(src)
    if peer then TriggerClientEvent('sd-phone:client:call:video:request', peer) end
end

---Tell the peer this side accepted their video request. Dropped silently outside a live call.
---@param src number
function actions.videoAccept(src)
    local peer = peerSrc(src)
    if peer then TriggerClientEvent('sd-phone:client:call:video:accept', peer) end
end

---Tell the peer this side stopped video (audio call continues). Dropped silently outside a
---live call.
---@param src number
function actions.videoStop(src)
    local peer = peerSrc(src)
    if peer then TriggerClientEvent('sd-phone:client:call:video:stop', peer) end
end

---Returns ICE servers for the browser RTCPeerConnection: STUN, this player's own Cloudflare TURN
---credential, and the self-hosted relay when the sd_phone_turn_* convars are set.
---@param src number
---@return { iceServers: table }
function actions.iceConfig(src)
    local servers = ice.servers(src)
    local relay = ice.fixedRelay(src)
    if relay then servers[#servers + 1] = relay end
    return { iceServers = servers }
end

---Ends whatever call a player was in when they disconnect or log their character out: a live
---session tears down as 'disconnected', a leaving ring caller cancels the whole ring, and a leaving
---ringer is removed. After a character logout the player is still connected, so their own phone and
---state bags are told too.
---@param src number
function actions.onDrop(src)
    devFake[src] = nil
    devRings[src] = nil
    local channel, s = sessionForSource(src)
    if channel and s then
        -- A merged third party or a pending invite dropping takes only their own leg with them;
        -- the call they joined carries on between the two originals.
        if s.pending and s.pending.src == src then
            s.pending = nil
            TriggerClientEvent('sd-phone:client:call:ended', src, { channel = channel, reason = 'disconnected' })
            pushRoster(s)
            return
        end
        if leaveConference(s, src, 'disconnected') then return end
        endCall(channel, 'disconnected')
        return
    end

    local bchannel = boothRingForSource(src)
    if bchannel then cancelBoothRing(bchannel, 'disconnected'); return end

    local rchannel, ring = ringForSource(src)
    if not ring then return end
    if ring.caller.src == src then
        groupRings[rchannel] = nil
        for tsrc in pairs(ring.targets) do
            TriggerClientEvent('sd-phone:client:call:ended', tsrc, { channel = rchannel, reason = 'disconnected' })
        end

        -- Server-local lifecycle event: the ring's caller disconnected.
        local call = eventRing(ring)
        call.answered = false
        call.duration = 0
        call.reason   = 'disconnected'
        TriggerEvent('sd-phone:server:call:ended', call)
    else
        ring.targets[src] = nil
        statebags.dropRinger(rchannel, src)
        TriggerClientEvent('sd-phone:client:call:ended', src, { channel = rchannel, reason = 'disconnected' })
        if next(ring.targets) == nil then
            groupRings[rchannel] = nil
            TriggerClientEvent('sd-phone:client:call:ended', ring.caller.src, { channel = rchannel, reason = 'unavailable' })

            -- Server-local lifecycle event: the ring ended with nobody left to answer.
            local call = eventRing(ring)
            call.answered = false
            call.duration = 0
            call.reason   = 'unavailable'
            TriggerEvent('sd-phone:server:call:ended', call)
        end
    end
end

return actions
