---@type table sd-phone config root (configs/config.lua).
local config   = require 'configs.config'
---@type table Services prefs store (server.services.store): per-(character, job) duty/calls/messages toggles.
local store    = require 'server.services.store'
---@type table Company inbox store (server.services.msgstore): shared (job, customer) message rows + read state.
local msgstore = require 'server.services.msgstore'
---@type table Saved-jobs store (server.services.jobstore): character multijob list, job offers, pending fires.
local jobstore = require 'server.services.jobstore'
---@type table Society bridge (bridge.server.society): company balance, grade ladders, roster, hire/fire.
local society  = require 'bridge.server.society'
---@type table Banking bridge (bridge.server.banking): the caller's personal bank balance + credit/debit.
local bank     = require 'bridge.server.banking'
---@type table Job bridge (bridge.server.job): current job/grade/duty reads + SetJob/SetJobDuty writes.
local job      = require 'bridge.server.job'
---@type table Player bridge (bridge.server.player): citizenid/name/source lookups.
---
---Employment (boss checks, the roster, saved jobs, offers, fires) is read with getRealIdentifier:
---under unique phones getIdentifier returns the acting SIM identity, and a job belongs to the
---character. The per-phone toggles and the company inbox stay on getIdentifier.
local player   = require 'bridge.server.player'
---@type table Settings store (server.settings.store): phone-number ownership lookups.
local settings = require 'server.settings.store'
---@type table Calls actions (server.calls.actions): the group-ring plumbing company calls reuse.
local calls    = require 'server.calls.actions'
---@type table Media trust boundary: only gallery-owned images may reach another player's NUI.
local mediaGuard = require 'server.media.guard'

---@type table Services config (configs/services.lua): companies, boss grades, employee caps.
local SV           = config.Services
---@type table[] Configured company entries (SV.Companies), in directory order.
local COMPANIES    = SV.Companies or {}
---@type integer ESX-only fallback boss grade for companies without their own bossGrade override.
local DEFAULT_BOSS = SV.DefaultBossGrade
---@type string Job a fired or resigning employee is reset to.
local UNEMPLOYED   = SV.UnemployedJob or 'unemployed'
---@type integer Cap on how many rows the boss roster returns.
local EMP_LIMIT    = SV.EmployeeLimit or 100

---@type table<string, table> Company config entry by job name, for O(1) lookup of the caller's own company.
local byJob = {}
for _, c in ipairs(COMPANIES) do byJob[c.job] = c end

---@type table<string, string> Callable company line (digits only) -> job name. Built here rather
---than at each caller so the dialer and the RoadPhone shim cannot drift apart on which numbers
---are lines and which are ordinary phone numbers.
local byCallNumber = {}
for _, c in ipairs(COMPANIES) do
    if c.canCall and type(c.callNumber) == 'string' then
        byCallNumber[(c.callNumber:gsub('%D', ''))] = c.job
    end
end

-- Jobs that count as "no job" (no Actions tab). Unemployed is always included.
---@type table<string, boolean> Set of jobs the Services app treats as not employed.
local BLACKLIST = {}
for _, j in ipairs(SV.JobBlacklist or { 'unemployed' }) do BLACKLIST[j] = true end
BLACKLIST[UNEMPLOYED] = true

---ESX boss-grade threshold for a job: the per-company bossGrade override, else DefaultBossGrade;
---nil when neither is set, which job.isBoss reads as "the grade named boss".
---QBCore/QBox ignore this - job.isBoss reads the grade's isboss flag there.
---@param jobName string framework job name
---@return integer|nil
local function esxBossGrade(jobName)
    local entry = byJob[jobName]
    return (entry and entry.bossGrade) or DEFAULT_BOSS
end

---@type table Actions module; every handler returns the { success, data?, message? } envelope
---(matching the Banking module). The table returned at end of file.
local actions = {}

local util = require 'server.util'
local ok, fail, digits, trim = util.ok, util.fail, util.digits, util.trim

---@type integer Rolling window the company-message budgets are measured over, in ms.
local MSG_WINDOW = 60000
---@type integer Messages one customer may send to companies per window. Each one fans a push out
---to every on-duty employee and rebuilds the sender's inbox.
local MSG_MAX = 25
---@type integer Replies one staff member may send per window; the same rebuild runs per reply.
local REPLY_MAX = 30
---@type integer Thread opens one viewer may register per window. Marking read costs a thread-
---existence SELECT on any key the company whitelist misses, so the endpoint still needs a ceiling.
local READ_MAX = 90
---@type number How close, in metres, a boss must stand to hire on a single-job framework.
local HIRE_RANGE <const> = 10.0



---Parses a client message draft into a kind, a body, and a JSON meta blob of the extras, with
---every client string length-capped. Returns `nil` plus a refusal when the draft is empty/invalid.
---@param cid string caller's framework character id
---@param payload { kind?: string, body?: string, mediaUrl?: string, wpCode?: string, wpSub?: string }
---@return string|nil kind nil when the draft is unusable
---@return string|nil body
---@return string|nil meta
---@return table|nil refusal failure envelope, set only when kind is nil
local function parseDraft(cid, payload)
    local kind = tostring(payload.kind or 'text')
    if kind == 'image' then
        local url = mediaGuard.photo(cid, payload.mediaUrl)
        if not url then return nil, nil, nil, fail('services.noImage', 'No image') end
        return 'image', '📷 Photo', json.encode({ mediaUrl = url })
    elseif kind == 'location' then
        local wp = trim(payload.wpCode):sub(1, 256)
        if wp == '' then return nil, nil, nil, fail('services.noLocation', 'No location') end
        local meta = { wpCode = wp }
        local sub = trim(payload.wpSub):sub(1, 128)
        if sub ~= '' then meta.wpSub = sub end
        return 'location', '📍 Location', json.encode(meta)
    end
    local body = trim(payload.body)
    if body == '' then return nil, nil, nil, fail('services.emptyMessage', 'Empty message') end
    if #body > 300 then body = body:sub(1, 300) end
    return 'text', body, nil
end

---Asserts the caller is a boss of their current job. Returns `(jobName, citizenid)` on success,
---or `(nil, nil, refusal)`.
---@param src number caller server id
---@return string|nil jobName
---@return string|nil citizenid nil when the caller is refused
---@return table|nil refusal failure envelope, set only when jobName is nil
local function requireBoss(src)
    local cid = player.getRealIdentifier(src)
    if not cid then return nil, nil, fail('services.playerNotFound', 'Player not found') end
    local myJob = job.getName(src)
    if not myJob or BLACKLIST[myJob] then return nil, nil, fail('services.reNotJob', "You're not in a job") end
    if not job.isBoss(src, myJob, esxBossGrade(myJob)) then
        return nil, nil, fail('services.mustBossDoThat', 'You must be the boss to do that')
    end
    return myJob, cid
end

---Builds the `myCompany` block for the caller, or nil when they hold no real job; balance and
---the merged framework + saved-job roster (online members first, then capped at EMP_LIMIT) ship
---only for bosses.
---@param src number caller server id
---@return table|nil
local function buildMyCompany(src)
    local cid   = player.getIdentifier(src)
    local myJob = job.getName(src)
    if not cid or not myJob or BLACKLIST[myJob] then return nil end

    local entry  = byJob[myJob]
    local grade  = job.getGrade(src)
    local isBoss = job.isBoss(src, myJob, esxBossGrade(myJob))
    local prefs  = store.getPrefs(cid, myJob)

    local fwDuty = job.getDuty(src)
    local duty   = prefs.duty
    if fwDuty ~= nil then duty = fwDuty end

    local mc = {
        job         = myJob,
        label       = entry and entry.label or (job.getLabel(myJob) or myJob),
        isCompany   = entry ~= nil,
        isBoss      = isBoss,
        available   = society.available(),
        duty        = duty,
        jobCalls    = prefs.jobCalls,
        jobMessages = prefs.jobMessages,
        myGrade     = grade,
    }

    if isBoss then
        mc.balance = society.available() and society.getBalance(myJob) or nil
        mc.grades  = society.getGrades(myJob)

        local gradeMap = {}
        for _, g in ipairs(mc.grades) do gradeMap[g.level] = g.label end

        local realCid = player.getRealIdentifier(src)
        local online  = player.onlineRealCidMap()

        local byCid, order = {}, {}
        local function ensure(ecid)
            local r = byCid[ecid]
            if not r then r = { id = ecid }; byCid[ecid] = r; order[#order + 1] = ecid end
            return r
        end
        for _, e in ipairs(society.listEmployees(myJob)) do
            local r = ensure(e.citizenid); r.name = e.name; r.fwGrade = e.grade
        end
        for _, s in ipairs(jobstore.savedJobMembers(myJob)) do
            ensure(s.citizenid).savedGrade = s.grade
        end

        local needNames = {}
        for ecid, r in pairs(byCid) do if not r.name then needNames[#needNames + 1] = ecid end end
        if #needNames > 0 then
            local names = society.namesByCids(needNames)
            for _, ecid in ipairs(needNames) do byCid[ecid].name = names[ecid] or ecid end
        end

        local fired  = jobstore.pendingFireCids(myJob)
        local multijob = job.supportsMultijob()
        local roster = {}
        for _, ecid in ipairs(order) do
            if fired[ecid] then goto continue end
            local r    = byCid[ecid]
            local esrc = online[ecid]
            local status, grade
            local st   = esrc and job.getState(esrc)
            if st and st.name == myJob then
                local d = st.duty
                status = (d == nil or d) and 'duty' or 'offduty'
                grade  = job.getGrade(esrc)
            elseif not multijob and r.fwGrade == nil then
                goto continue
            else
                status = 'away'
                grade  = r.savedGrade or r.fwGrade or 0
            end
            roster[#roster + 1] = {
                id     = ecid,
                name   = r.name or ecid,
                rank   = gradeMap[grade] or ('Grade ' .. tostring(grade)),
                grade  = grade,
                status = status,
                online = esrc ~= nil,
                self   = ecid == realCid or nil,
            }
            ::continue::
        end
        local statusRank = { duty = 0, offduty = 1, away = 2 }
        table.sort(roster, function(a, b)
            -- Keep every connected employee above disconnected ones. This must happen before
            -- applying the limit, otherwise a large offline roster could hide online staff.
            if a.online ~= b.online then return a.online end
            if a.status ~= b.status then return (statusRank[a.status] or 9) < (statusRank[b.status] or 9) end
            if a.grade  ~= b.grade  then return a.grade > b.grade end
            return a.name < b.name
        end)
        for i = EMP_LIMIT + 1, #roster do roster[i] = nil end
        mc.employees = roster
    end

    return mc
end

---@type integer Smallest gap between two roster pushes for the same job, in ms.
local ROSTER_GAP = 2000
---@type table<string, number> Last roster push per job name.
local rosterAt = {}
---@type table<string, boolean> Jobs with a trailing roster push already scheduled.
local rosterQueued = {}

---Whether an employee counts as on duty for a company: the framework's duty where it has one, the
---phone's own Duty toggle where it does not (ND, an older ESX). The duty comes from the bridge's job
---index, so only a framework without one costs a prefs read, and that read is cached.
---@param tsrc integer employee server id
---@param jobName string the company's job
---@param prefs? table their prefs for the job (store.getPrefs), read here when not passed
---@return boolean
local function staffOnDuty(tsrc, jobName, prefs)
    local hit = job.indexed(tsrc)
    if hit and hit.duty ~= nil then return hit.duty == true end
    if not prefs then
        local cid = player.getIdentifier(tsrc)
        if not cid then return false end
        prefs = store.getPrefs(cid, jobName)
    end
    return prefs.duty == true
end

---Every configured company with at least one player on duty, as staffOnDuty counts them: a company
---whose framework has no duty is open while one of its staff has the phone's Duty toggle on.
---@return table<string, boolean> jobName -> true
local function onDutyJobs()
    local out = {}
    for _, c in ipairs(COMPANIES) do
        for _, tsrc in ipairs(job.sourcesOf(c.job)) do
            if staffOnDuty(tsrc, c.job) then out[c.job] = true break end
        end
    end
    return out
end

---Tells every online boss of a job to refresh their roster; the push carries no data. Throttled
---per job: a burst of hires or duty flips coalesces into one leading push plus one trailing one,
---so every boss still ends on a current roster. Only the job's own members are asked whether they
---are a boss, from the bridge's job index.
---@param jobName string|nil
function actions.notifyRoster(jobName)
    if not jobName or BLACKLIST[jobName] then return end

    local now, last = GetGameTimer(), rosterAt[jobName]
    if last and now - last >= 0 and now - last < ROSTER_GAP then
        if rosterQueued[jobName] then return end
        rosterQueued[jobName] = true
        SetTimeout(ROSTER_GAP - (now - last), function()
            rosterQueued[jobName] = nil
            actions.notifyRoster(jobName)
        end)
        return
    end
    rosterAt[jobName] = now

    local esxBoss = esxBossGrade(jobName)
    for _, tsrc in ipairs(job.sourcesOf(jobName)) do
        if job.isBoss(tsrc, jobName, esxBoss) then
            TriggerClientEvent('sd-phone:client:services:rosterChanged', tsrc, {})
        end
    end
end

---Returns public directory rows for every configured company, built fresh per call.
---@return table[] companies
function actions.companyList()
    local companies = {}
    local duty = onDutyJobs()
    for _, c in ipairs(COMPANIES) do
        companies[#companies + 1] = {
            id         = c.job,
            name       = c.label,
            location   = c.location,
            color      = c.color,
            emoji      = c.emoji,
            canCall    = c.canCall == true,
            callNumber = c.callNumber,
            coords     = c.coords and { x = c.coords.x, y = c.coords.y, z = c.coords.z } or nil,
            onDuty     = duty[c.job] == true
        }
    end
    return companies
end

---The directory as the Services app lists it: companies with staff on duty first, config order
---kept within each group. Kept apart from companyList, whose config order the export promises.
---@return table[] companies
local function companiesByAvailability()
    local online, offline = {}, {}
    for _, company in ipairs(actions.companyList()) do
        local list = company.onDuty and online or offline
        list[#list + 1] = company
    end
    for _, company in ipairs(offline) do online[#online + 1] = company end
    return online
end

---Returns the public company directory plus the caller's own company block, `multijob`, and
---`pendingOffers`. Read-only.
---@param src number
function actions.directory(src)
    local cid = player.getRealIdentifier(src)
    return ok({
        companies       = companiesByAvailability(),
        myCompany       = buildMyCompany(src),
        multijob        = job.supportsMultijob(),
        invoicesEnabled = SV.InvoicesEnabled ~= false,
        pendingOffers   = cid and #jobstore.listInvites(cid) or 0,
    })
end

---Toggles the caller's duty status for their current job: sets the framework duty state,
---persists the pref, fires the dutyChanged pushes, and nudges the bosses' rosters.
---@param src number
---@param payload { on?: boolean }
function actions.setDuty(src, payload)
    payload = type(payload) == 'table' and payload or {}
    local cid = player.getIdentifier(src)
    if not cid then return fail('services.playerNotFound', 'Player not found') end
    local myJob = job.getName(src)
    if not myJob or BLACKLIST[myJob] then return fail('services.reNotJob', "You're not in a job") end

    local on = payload.on == true
    job.setDuty(src, on)
    store.setDuty(cid, myJob, on)
    TriggerClientEvent('sd-phone:client:services:dutyChanged', src, { job = myJob, duty = on })
    TriggerEvent('sd-phone:services:dutyChanged', src, myJob, on)
    actions.notifyRoster(myJob)
    return ok({ myCompany = buildMyCompany(src) })
end

---Toggles whether the caller receives customer job calls for their current configured company.
---@param src number
---@param payload { on?: boolean }
function actions.setJobCalls(src, payload)
    payload = type(payload) == 'table' and payload or {}
    local cid = player.getIdentifier(src)
    if not cid then return fail('services.playerNotFound', 'Player not found') end
    local myJob = job.getName(src)
    if not (myJob and byJob[myJob]) then return fail('services.reNotCompany', "You're not in a company") end

    store.setJobCalls(cid, myJob, payload.on == true)
    return ok({ myCompany = buildMyCompany(src) })
end

---Toggles whether the caller is notified of messages sent to their company.
---@param src number
---@param payload { on?: boolean }
function actions.setJobMessages(src, payload)
    payload = type(payload) == 'table' and payload or {}
    local cid = player.getIdentifier(src)
    if not cid then return fail('services.playerNotFound', 'Player not found') end
    local myJob = job.getName(src)
    if not (myJob and byJob[myJob]) then return fail('services.reNotCompany', "You're not in a company") end

    store.setJobMessages(cid, myJob, payload.on == true)
    return ok({ myCompany = buildMyCompany(src) })
end

---Moves money from the boss's personal bank into the company account; the amount is coerced to
---a positive integer with NaN/inf rejected, and a failed society credit refunds the debit.
---@param src number
---@param payload { amount?: number }
function actions.deposit(src, payload)
    payload = type(payload) == 'table' and payload or {}
    local myJob, _, refusal = requireBoss(src)
    if not myJob then return refusal end

    local amount = math.floor(tonumber(payload.amount) or 0)
    if amount <= 0 or amount ~= amount or amount == math.huge then return fail('services.enterValidAmount', 'Enter a valid amount') end
    if not society.available() then return fail('services.noCompanyBankAvailable', 'No company bank is available') end
    if (bank.getBalance(src) or 0) < amount then return fail('services.insufficientPersonalFunds', 'Insufficient personal funds') end

    if not bank.removeMoney(src, amount, 'Company deposit') then
        return fail('services.couldNotTakeFromAccount', 'Could not take that from your account')
    end
    if not society.addMoney(myJob, amount, 'Phone deposit') then
        if bank.addMoney(src, amount, 'Deposit refund') == false then
            print(('^1[sd-phone:services]^0 deposit refund of %d to player %d failed after the %s account refused it'):format(amount, src, myJob))
        end
        return fail('services.couldNotReachCompanyAccount', 'Could not reach the company account')
    end
    return ok({ myCompany = buildMyCompany(src) })
end

---Moves money from the company account into the boss's personal bank; the society debit runs
---first and its return is checked before the personal credit.
---@param src number
---@param payload { amount?: number }
function actions.withdraw(src, payload)
    payload = type(payload) == 'table' and payload or {}
    local myJob, _, refusal = requireBoss(src)
    if not myJob then return refusal end

    local amount = math.floor(tonumber(payload.amount) or 0)
    if amount <= 0 or amount ~= amount or amount == math.huge then return fail('services.enterValidAmount', 'Enter a valid amount') end
    if not society.available() then return fail('services.noCompanyBankAvailable', 'No company bank is available') end
    if society.getBalance(myJob) < amount then
        return fail('services.insufficientCompanyFunds', 'Insufficient company funds')
    end

    if not society.removeMoney(myJob, amount, 'Phone withdrawal') then
        return fail('services.couldNotReachCompanyAccount', 'Could not reach the company account')
    end
    if not bank.addMoney(src, amount, 'Company withdrawal') then
        society.addMoney(myJob, amount, 'Withdrawal refund')
        return fail('services.couldNotReachAccount', 'Could not reach your account')
    end
    return ok({ myCompany = buildMyCompany(src) })
end

---Sends a job offer to an online player by server ID, with the offered grade clamped below the
---caller's own; re-offering upserts on (citizenid, job).
---@param src number
---@param payload { serverId?: number, grade?: number }
function actions.hire(src, payload)
    payload = type(payload) == 'table' and payload or {}
    local myJob, cid, refusal = requireBoss(src)
    if not myJob then return refusal end
    local label = job.getLabel(myJob) or myJob

    local targetId = math.floor(tonumber(payload.serverId) or 0)
    if targetId <= 0 then return fail('services.enterValidServerId', 'Enter a valid server ID') end
    local grade = math.max(0, math.floor(tonumber(payload.grade) or 0))
    if grade >= job.getGrade(src) then return fail('services.canTHireSomeoneAbove', "You can't hire someone at or above your own rank") end

    local targetCid = player.getRealIdentifier(targetId)
    if not targetCid then return fail('services.noPlayerWithIdOnline', 'No player with that ID is online') end
    if targetCid == cid then return fail('services.canTHireYourself', "You can't hire yourself") end

    -- Without the Jobs tab an offer could never be accepted, so the hire applies at once, as
    -- esx_society does.
    if not job.supportsMultijob() then
        local current = job.getName(targetId)
        if current == myJob then return fail('services.theyAlreadyWorkHere', 'They already work here') end
        -- Hiring replaces their job outright, so only someone without one, standing next to the
        -- boss, can be taken on; nobody is pulled out of another company from across the map.
        if current and not BLACKLIST[current] then return fail('services.noPlayerWithIdOnline', 'No player with that ID is online') end
        local a, b = GetPlayerPed(src), GetPlayerPed(targetId)
        if a == 0 or b == 0 or #(GetEntityCoords(a) - GetEntityCoords(b)) > HIRE_RANGE then
            return fail('services.noPlayerWithIdOnline', 'No player with that ID is online')
        end
        if not job.set(targetId, myJob, grade) then return fail('services.couldNotUpdateTheirGrade', 'Could not update their grade') end
        jobstore.addSaved(targetCid, myJob, grade)
        TriggerClientEvent('sd-phone:client:notify', targetId, {
            app = 'services', appId = 'services', title = label,
            bodyKey = 'services.youWereHired', body = ('You were hired by %s.'):format(label),
            bodyVars = { company = label },
            time = 'now',
        })
        TriggerClientEvent('sd-phone:client:services:jobsChanged', targetId, {})
        actions.notifyRoster(myJob)
        return ok({ myCompany = buildMyCompany(src) })
    end

    if jobstore.getSaved(targetCid)[myJob] then return fail('services.theyAlreadyWorkHere', 'They already work here') end

    jobstore.addInvite({
        id        = jobstore.newId(),
        cid       = targetCid,
        job       = myJob,
        grade     = grade,
        invitedBy = player.getName(src),
        createdAt = os.time(),
    })

    TriggerClientEvent('sd-phone:client:notify', targetId, {
        app = 'services', appId = 'services', title = label,
        bodyKey = 'services.jobOfferFrom',
        body = ('You have a job offer from %s. Open Services → Jobs to accept.'):format(label),
        bodyVars = { company = label },
        time = 'now',
    })
    TriggerClientEvent('sd-phone:client:services:jobsChanged', targetId, {})

    return ok({ myCompany = buildMyCompany(src) })
end

---Resolves a target's standing in `myJob`: active/saved membership, the currently applicable
---grade, and online state; nil when they are not an employee.
---@param myJob string the boss's company job
---@param targetCid string target citizenid (payload-supplied; validated here by membership)
---@return { src?: number, online: boolean, activeHere: boolean, grade: number, fwGrade?: number, fw: boolean, saved: boolean }|nil
local function memberInfo(myJob, targetCid)
    local fwGrade
    for _, e in ipairs(society.listEmployees(myJob)) do
        if e.citizenid == targetCid then fwGrade = e.grade break end
    end
    local saved      = jobstore.getSaved(targetCid)[myJob]
    local savedGrade = saved and math.floor(tonumber(saved.grade) or 0) or nil
    if fwGrade == nil and savedGrade == nil then return nil end

    local tsrc       = player.getSourceByRealIdentifier(targetCid)
    local activeHere = tsrc ~= nil and job.getName(tsrc) == myJob
    -- One job at a time: a saved copy the framework no longer backs is a member who left.
    if not activeHere and fwGrade == nil and not job.supportsMultijob() then return nil end

    -- ESX writes users.job_grade on its save timer and the saved copy is only refreshed on load,
    -- so the live grade wins, then a pending grade still based on the stored one, then the store.
    local grade
    if activeHere then
        grade = job.getGrade(tsrc)
    elseif saved and saved.pending and fwGrade ~= nil and tonumber(saved.from) == fwGrade then
        grade = savedGrade
    else
        grade = fwGrade or savedGrade or 0
    end
    return { src = tsrc, online = tsrc ~= nil, activeHere = activeHere, grade = grade, fwGrade = fwGrade, fw = fwGrade ~= nil, saved = savedGrade ~= nil }
end

---Takes a member out of `jobName`: framework fire when they are working it now, else a pending
---fire for their next load (removed at once where the framework can); the saved entry goes either
---way and the roster refreshes.
---@param jobName string
---@param targetCid string
---@param info table memberInfo(jobName, targetCid)
---@return boolean ok false when the framework refused the online fire
local function dismiss(jobName, targetCid, info)
    if info.activeHere then
        if not society.fire(targetCid, UNEMPLOYED, jobName) then return false end
        if info.saved then jobstore.removeSaved(targetCid, jobName) end
    else
        if info.saved then jobstore.removeSaved(targetCid, jobName) end
        if info.fw and not society.dropMembership(targetCid, jobName, UNEMPLOYED) then
            jobstore.addPendingFire(targetCid, jobName)
        end
        if info.src then TriggerClientEvent('sd-phone:client:services:jobsChanged', info.src, {}) end
    end
    actions.notifyRoster(jobName)
    return true
end

---Removes an employee from the caller's company (boss-only, self-fire blocked, rank-gated):
---framework fire when actively working, pending fire when offline, saved entry dropped.
---@param src number
---@param payload { citizenid?: string }
function actions.fire(src, payload)
    payload = type(payload) == 'table' and payload or {}
    local myJob, cid, refusal = requireBoss(src)
    if not myJob then return refusal end

    local targetCid = tostring(payload.citizenid or '')
    if targetCid == '' then return fail('services.noEmployeeSelected', 'No employee selected') end
    if targetCid == cid then return fail('services.canTFireYourself', "You can't fire yourself") end

    local info = memberInfo(myJob, targetCid)
    if not info then return fail('services.employeeNotFound', 'Employee not found') end
    if info.grade >= job.getGrade(src) then return fail('services.canTFireSomeoneEqual', "You can't fire someone of equal or higher rank") end

    if not dismiss(myJob, targetCid, info) then return fail('services.playerMustOnlineFired', 'That player must be online to be fired') end
    return ok({ myCompany = buildMyCompany(src) })
end

---Fires a character from a job with no boss or rank checks, for the fireEmployee export. Returns
---false when they hold no such job here, or the framework refused an online fire.
---@param targetCid string framework character id
---@param jobName string framework job name
---@return boolean
function actions.fireEmployee(targetCid, jobName)
    if BLACKLIST[jobName] then return false end
    local info = memberInfo(jobName, targetCid)
    if not info then return false end
    return dismiss(jobName, targetCid, info)
end

---Promotes an employee one grade up the company's ladder, kept below the caller's own rank:
---framework write when actively working, saved grade only when working elsewhere.
---@param src number
---@param payload { citizenid?: string }
function actions.promote(src, payload)
    payload = type(payload) == 'table' and payload or {}
    local myJob, cid, refusal = requireBoss(src)
    if not myJob then return refusal end
    local label = job.getLabel(myJob) or myJob

    local targetCid = tostring(payload.citizenid or '')
    if targetCid == '' then return fail('services.noEmployeeSelected', 'No employee selected') end
    if targetCid == cid then return fail('services.canTPromoteYourself', "You can't promote yourself") end

    local info = memberInfo(myJob, targetCid)
    if not info then return fail('services.employeeNotFound', 'Employee not found') end

    local nextGrade
    for _, g in ipairs(society.getGrades(myJob)) do
        if g.level > info.grade then nextGrade = g.level; break end
    end
    if not nextGrade then return fail('services.theyAlreadyHighestRank', 'They are already at the highest rank') end
    if nextGrade >= job.getGrade(src) then return fail('services.canTPromoteSomeoneOwn', "You can't promote someone to your own rank") end

    if info.activeHere then
        if not job.set(info.src, myJob, nextGrade) then return fail('services.couldNotUpdateTheirGrade', 'Could not update their grade') end
        jobstore.addSaved(targetCid, myJob, nextGrade)
    elseif info.saved then
        jobstore.addSaved(targetCid, myJob, nextGrade, true, info.fwGrade)
    else
        return fail('services.playerMustOnlinePromoted', 'That player must be online to be promoted')
    end

    if info.src then
        local gradeName = society.gradeLabel(myJob, nextGrade)
        TriggerClientEvent('sd-phone:client:notify', info.src, {
            app = 'services', appId = 'services', title = label,
            bodyKey = 'services.youWerePromoted', body = ('You were promoted to %s.'):format(gradeName),
            bodyVars = { grade = gradeName },
            time = 'now',
        })
        TriggerClientEvent('sd-phone:client:services:jobsChanged', info.src, {})
    end
    actions.notifyRoster(myJob)

    return ok({ myCompany = buildMyCompany(src) })
end

---Demotes an employee one grade down the company's ladder (boss-only, rank-gated): framework
---write when actively working, saved grade only when working elsewhere.
---@param src number
---@param payload { citizenid?: string }
function actions.demote(src, payload)
    payload = type(payload) == 'table' and payload or {}
    local myJob, cid, refusal = requireBoss(src)
    if not myJob then return refusal end
    local label = job.getLabel(myJob) or myJob

    local targetCid = tostring(payload.citizenid or '')
    if targetCid == '' then return fail('services.noEmployeeSelected', 'No employee selected') end
    if targetCid == cid then return fail('services.canTDemoteYourself', "You can't demote yourself") end

    local info = memberInfo(myJob, targetCid)
    if not info then return fail('services.employeeNotFound', 'Employee not found') end
    if info.grade >= job.getGrade(src) then return fail('services.canTDemoteSomeoneEqual', "You can't demote someone of equal or higher rank") end

    local prevGrade
    for _, g in ipairs(society.getGrades(myJob)) do
        if g.level < info.grade then prevGrade = g.level end
    end
    if not prevGrade then return fail('services.theyAlreadyLowestRank', 'They are already at the lowest rank') end

    if info.activeHere then
        if not job.set(info.src, myJob, prevGrade) then return fail('services.couldNotUpdateTheirGrade', 'Could not update their grade') end
        jobstore.addSaved(targetCid, myJob, prevGrade)
    elseif info.saved then
        jobstore.addSaved(targetCid, myJob, prevGrade, true, info.fwGrade)
    else
        return fail('services.playerMustOnlineDemoted', 'That player must be online to be demoted')
    end

    if info.src then
        local gradeName = society.gradeLabel(myJob, prevGrade)
        TriggerClientEvent('sd-phone:client:notify', info.src, {
            app = 'services', appId = 'services', title = label,
            bodyKey = 'services.youWereDemoted', body = ('You were demoted to %s.'):format(gradeName),
            bodyVars = { grade = gradeName },
            time = 'now',
        })
        TriggerClientEvent('sd-phone:client:services:jobsChanged', info.src, {})
    end
    actions.notifyRoster(myJob)

    return ok({ myCompany = buildMyCompany(src) })
end

---Resigns the caller from their current job: resets to the unemployed job, forgets the saved
---entry, drops the framework membership, and refreshes the roster.
---@param src number
---@return table
function actions.quit(src)
    local cid = player.getRealIdentifier(src)
    if not cid then return fail('services.playerNotFound', 'Player not found') end
    local myJob = job.getName(src)
    if not myJob or BLACKLIST[myJob] then return fail('services.reNotJob', "You're not in a job") end
    if not job.set(src, UNEMPLOYED, 0) then return fail('services.couldNotUpdateJob', 'Could not update your job') end
    jobstore.removeSaved(cid, myJob)
    job.leave(src, myJob)
    actions.notifyRoster(myJob)
    return ok({ myCompany = buildMyCompany(src) })
end

---Resolves a dialed number to the company whose line it is, so the dialer can route 911 without
---knowing anything about jobs. Only a company marked canCall has a line.
---@param number string|number dialed digits, in any formatting
---@return string|nil job framework job name, nil when the number is not a company line
function actions.jobForCallNumber(number)
    local d = digits(number)
    return d ~= '' and byCallNumber[d] or nil
end

---Calls a company: rings every online, on-duty, call-accepting employee of the whitelisted job
---at once via the group-ring plumbing. Calling your own company is refused only while on duty for
---it: off duty, an officer calls the police like anyone else.
---@param src number
---@param payload { job?: string }
---@return table
function actions.callCompany(src, payload)
    payload = type(payload) == 'table' and payload or {}
    local entry = byJob[tostring(payload.job or '')]
    if not entry then return fail('services.unknownCompany', 'Unknown company') end
    if not entry.canCall then return fail('services.canTCallCompany', "You can't call this company") end
    local myCid = player.getIdentifier(src)
    if not myCid then return fail('services.playerNotFound', 'Player not found') end
    if job.getName(src) == entry.job and staffOnDuty(src, entry.job) then
        return fail('services.canTCallCompanyWork', "You can't call the company you work for")
    end
    -- Hoisted out of callGroup: rejecting downstream meant a caller who is already on a call still
    -- paid the whole roster walk. Ahead of the cooldown too, so a mis-tap mid-call costs nothing.
    if calls.isBusy(src) then return fail('services.alreadyCall', 'You are already on a call') end
    -- Ahead of the roster walk: a successful dial rings every on-duty employee.
    if not util.cooldown(myCid, 'services:callCompany', 3000) then return fail('services.pleaseWaitMoment', 'Please wait a moment') end

    local targets   = {}
    local anyOnDuty = false
    for _, tsrc in ipairs(job.sourcesOf(entry.job)) do
        local cid = tsrc ~= src and player.getIdentifier(tsrc)
        if cid then
            local prefs = store.getPrefs(cid, entry.job)
            if staffOnDuty(tsrc, entry.job, prefs) then
                anyOnDuty = true
                if prefs.jobCalls then
                    targets[#targets + 1] = { src = tsrc, cid = cid }
                end
            end
        end
    end
    if #targets == 0 then
        if anyOnDuty then return fail('services.noOneAvailableTakeCall', 'No one is available to take your call') end
        return fail('services.noOneDutyRightNow', 'No one is on duty right now')
    end

    return calls.callGroup(src, targets, entry.label, entry.callNumber)
end

---Reshapes stored inbox rows for a viewer; `viewerKind` decides which side renders as "me", and
---rich extras are unpacked from the JSON meta blob under a pcall guard.
---@param rows table[]
---@param viewerKind 'citizen'|'staff'
---@return table[]
local function serializeInbox(rows, viewerKind)
    local out = {}
    for _, r in ipairs(rows) do
        local mine = (viewerKind == 'citizen' and r.sender == 'citizen')
                  or (viewerKind == 'staff'   and r.sender == 'staff')
        local m = {
            id   = r.id,
            from = mine and 'me' or 'them',
            name = r.sender == 'staff' and (r.staff_name or 'Staff') or (r.citizen_name or ''),
            body = r.body or '',
            kind = r.kind or 'text',
            ts   = (tonumber(r.created_at) or 0) * 1000,
        }
        if r.meta and r.meta ~= '' then
            local okj, decoded = pcall(json.decode, r.meta)
            if okj and type(decoded) == 'table' then
                m.mediaUrl = decoded.mediaUrl
                m.wpCode   = decoded.wpCode
                m.wpSub    = decoded.wpSub
            end
        end
        out[#out + 1] = m
    end
    return out
end

---@type integer Messages loaded per thread on an inbox build.
local THREAD_MESSAGES = 100

---The named field of every thread row, in order, as the batch message reader's key list.
---@param threads table[]
---@param field string
---@return string[]
local function keysOf(threads, field)
    local out = {}
    for i = 1, #threads do
        local v = threads[i][field]
        -- Dense on purpose: a hole would shorten the list the IN placeholders are counted from.
        if v ~= nil then out[#out + 1] = v end
    end
    return out
end

---Returns the caller's full Services inbox: `personal` threads keyed by their own number and
---`job` customer threads for their configured company, with per-viewer unread counts. Read-only.
---@param src number
---@return table
function actions.inbox(src)
    local cid = player.getIdentifier(src)
    if not cid then return fail('services.playerNotFound', 'Player not found') end

    local myNumber = digits(settings.getPhoneNumber(cid) or '')
    local myJob    = job.getName(src)

    local personal = {}
    if myNumber ~= '' then
        local unread  = msgstore.personalUnread(cid, myNumber)
        local threads = msgstore.citizenThreads(myNumber)
        -- One query for every thread's messages instead of one per thread. Anything the batch
        -- could not cover is absent from it and falls back to the old per-thread read below.
        local batch   = msgstore.citizenThreadMessages(myNumber, keysOf(threads, 'job'), THREAD_MESSAGES)
        for _, t in ipairs(threads) do
            local e = byJob[t.job]
            personal[#personal + 1] = {
                key      = t.job,
                name     = (e and e.label) or t.job,
                color    = (e and e.color) or '#8E8E93',
                emoji    = (e and e.emoji) or '💬',
                preview  = t.last_body or '',
                ts       = (tonumber(t.created_at) or 0) * 1000,
                unread   = unread[t.job] or 0,
                messages = serializeInbox(batch[t.job]
                    or msgstore.threadMessages(t.job, myNumber, THREAD_MESSAGES), 'citizen'),
            }
        end
    end

    local jobThreads = {}
    local e = myJob and byJob[myJob]
    if e then
        local unread  = msgstore.jobUnread(cid, myJob)
        local threads = msgstore.jobThreads(myJob)
        local batch   = msgstore.jobThreadMessages(myJob, keysOf(threads, 'citizen_number'), THREAD_MESSAGES)
        for _, t in ipairs(threads) do
            jobThreads[#jobThreads + 1] = {
                key      = t.citizen_number,
                name     = (t.citizen_name and t.citizen_name ~= '') and t.citizen_name or t.citizen_number,
                color    = e.color,
                emoji    = e.emoji,
                preview  = t.last_body or '',
                ts       = (tonumber(t.created_at) or 0) * 1000,
                unread   = unread[t.citizen_number] or 0,
                messages = serializeInbox(batch[t.citizen_number]
                    or msgstore.threadMessages(myJob, t.citizen_number, THREAD_MESSAGES), 'staff'),
            }
        end
    end

    return ok({ personal = personal, job = jobThreads, hasJob = e ~= nil })
end

---Marks a message thread read for the caller: scope 'job' keys by the customer's number,
---anything else is 'personal' keyed by the company job. Idempotent.
---@param src number
---@param payload { scope?: string, key?: string }
---@return table
function actions.markThreadRead(src, payload)
    payload = type(payload) == 'table' and payload or {}
    local cid = player.getIdentifier(src)
    if not cid then return fail('services.playerNotFound', 'Player not found') end
    local key = tostring(payload.key or '')
    if key == '' then return fail('services.missingThread', 'Missing thread') end
    -- A dropped mark-read only leaves a badge that clears on the next open, so this can sit well
    -- below any plausible reader: 90 thread opens a minute is already unreachable by hand.
    if not util.rateLimit(cid, 'services:markRead', MSG_WINDOW, READ_MAX) then return fail('services.pleaseWaitMoment', 'Please wait a moment') end

    -- Both branches put `key` straight into the read table's composite primary key, so an
    -- unvetted key is one new row per distinct value. Only keys the inbox actually hands out pass.
    if payload.scope == 'job' then
        local myJob = job.getName(src)
        if not (myJob and byJob[myJob]) then return fail('services.missingThread', 'Missing thread') end
        local citizenNumber = digits(key):sub(1, 32)
        if not msgstore.threadExists(myJob, citizenNumber) then return fail('services.missingThread', 'Missing thread') end
        msgstore.markRead(cid, myJob, citizenNumber, os.time())
    else
        local myNumber = digits(settings.getPhoneNumber(cid) or '')
        if myNumber == '' then return ok() end
        local jobKey = key:sub(1, 64)
        -- Configured companies are the whole of the normal case; the probe only covers a thread
        -- left behind by a company since removed from configs/services.lua.
        if not byJob[jobKey] and not msgstore.threadExists(jobKey, myNumber) then return fail('services.missingThread', 'Missing thread') end
        msgstore.markRead(cid, jobKey, myNumber, os.time())
    end
    return ok()
end

---Notifies and live-refreshes every online, on-duty employee of a job about a customer message;
---the banner is opt-in (Job Messages toggle) and quiet inside the Services app. Walks the job's
---members from the bridge's job index, never every connected player.
---@param jobName string
---@param title string
---@param body string
local function notifyStaff(jobName, title, body)
    for _, esrc in ipairs(job.sourcesOf(jobName)) do
        local ecid  = player.getIdentifier(esrc)
        local prefs = ecid and store.getPrefs(ecid, jobName)
        if prefs and staffOnDuty(esrc, jobName, prefs) then
            if prefs.jobMessages then
                TriggerClientEvent('sd-phone:client:notify', esrc, {
                    app = 'services', appId = 'services', title = title, body = body, time = 'now',
                    quietInApp = true,
                })
            end
            TriggerClientEvent('sd-phone:client:services:inbox', esrc, {})
        end
    end
end

---Sends a customer message to a whitelisted company: files it into the (job, my number) thread,
---pings on-duty staff, and returns the customer's refreshed inbox.
---@param src number
---@param payload { job?: string, kind?: string, body?: string, mediaUrl?: string, wpCode?: string, wpSub?: string }
---@return table
function actions.messageCompany(src, payload)
    payload = type(payload) == 'table' and payload or {}
    local entry = byJob[tostring(payload.job or '')]
    if not entry then return fail('services.unknownCompany', 'Unknown company') end
    local cid = player.getIdentifier(src)
    if not cid then return fail('services.playerNotFound', 'Player not found') end
    -- Every accepted message stores a row, wakes every on-duty employee and rebuilds the sender's
    -- whole inbox, so the gates go ahead of all three: one bounds a burst, one the sustained rate.
    if not util.cooldown(cid, 'services:messageCompany', 1000)
        or not util.rateLimit(cid, 'services:messageCompany', MSG_WINDOW, MSG_MAX) then
        return fail('services.pleaseWaitMoment', 'Please wait a moment')
    end

    local kind, body, meta, refusal = parseDraft(cid, payload)
    if not kind then return refusal end

    local myNumber = digits(settings.ensurePhoneNumber(cid) or '')
    if myNumber == '' then return fail('services.noPhoneNumber', 'No phone number') end
    local myName = player.getName(src)

    msgstore.insert({
        id = msgstore.newId(), job = entry.job,
        citizenNumber = myNumber, citizenName = myName,
        sender = 'citizen', body = body, kind = kind, meta = meta, createdAt = os.time(),
    })
    notifyStaff(entry.job, entry.label, myName .. ': ' .. body)

    ---First-party hook: fires once per stored customer -> company message.
    TriggerEvent('sd-phone:server:services:message', {
        source = src, citizenid = cid, job = entry.job, label = entry.label,
        number = myNumber, name = myName, kind = kind, body = body, meta = meta,
    })

    return ok({ inbox = actions.inbox(src).data })
end

---Sends a staff reply to a customer on behalf of the caller's current company; notifies the
---customer if online and returns the staff member's refreshed inbox.
---@param src number
---@param payload { citizen?: string, kind?: string, body?: string, mediaUrl?: string, wpCode?: string, wpSub?: string }
---@return table
function actions.replyCompany(src, payload)
    payload = type(payload) == 'table' and payload or {}
    local cid = player.getIdentifier(src)
    if not cid then return fail('services.playerNotFound', 'Player not found') end
    local myJob = job.getName(src)
    local entry = myJob and byJob[myJob]
    if not entry then return fail('services.reNotCompany', "You're not in a company") end

    if not util.cooldown(cid, 'services:replyCompany', 1000)
        or not util.rateLimit(cid, 'services:replyCompany', MSG_WINDOW, REPLY_MAX) then
        return fail('services.pleaseWaitMoment', 'Please wait a moment')
    end

    local citizenNumber = digits(payload.citizen):sub(1, 32)
    if citizenNumber == '' then return fail('services.noRecipient', 'No recipient') end
    -- Staff answer existing conversations; they never open one. Without this an employee mints a
    -- brand-new company thread per call, and the inbox rebuild runs a query per thread.
    if not msgstore.threadExists(entry.job, citizenNumber) then return fail('services.noSuchConversation', 'No such conversation') end
    local kind, body, meta, refusal = parseDraft(cid, payload)
    if not kind then return refusal end

    msgstore.insert({
        id = msgstore.newId(), job = entry.job,
        citizenNumber = citizenNumber, sender = 'staff',
        staffCid = cid, staffName = player.getName(src),
        body = body, kind = kind, meta = meta, createdAt = os.time(),
    })

    local custCid = settings.getCitizenByNumber(citizenNumber)
    local custSrc = custCid and player.getSourceByIdentifier(custCid)
    if custSrc then
        TriggerClientEvent('sd-phone:client:notify', custSrc, {
            app = 'services', appId = 'services', title = entry.label, body = body, time = 'now',
            quietInApp = true,
        })
        TriggerClientEvent('sd-phone:client:services:inbox', custSrc, {})
    end

    return ok({ inbox = actions.inbox(src).data })
end

---@type table<number, string> Cached citizenid per connected src (set on load, cleared on drop).
local srcToCid = {}

---Applies phone-managed job changes from while the player was offline: consumes a pending fire, or
---pushes a grade a boss set from the phone (a saved entry marked pending). In every other case the
---framework is the authority and the saved entry is seeded or refreshed from it: a grade changed
---outside the phone (an admin command, a boss menu, another resource) must survive the relog, not
---be reset to whatever the phone last saw. Where saved jobs exist, the list is then synced against
---the framework (jobstore.syncHeld), so a job taken away while the player was offline is dropped
---before they can switch back into it. Caches src -> cid.
---@param src number
function actions.reconcileJobs(src)
    local cid = player.getRealIdentifier(src)
    if not cid then return end
    srcToCid[src] = cid

    local activeJob = job.getName(src)
    if activeJob and not job.supportsMultijob() then
        jobstore.dropPendingFiresExcept(cid, activeJob)
        jobstore.keepOnlySaved(cid, activeJob)
    end
    if activeJob and activeJob ~= '' and not BLACKLIST[activeJob] then
        if jobstore.takePendingFire(cid, activeJob) then
            if not job.set(src, UNEMPLOYED, 0) then jobstore.addPendingFire(cid, activeJob) end
        else
            local saved      = jobstore.getSaved(cid)[activeJob]
            local liveGrade  = job.getGrade(src) or 0
            local savedGrade = saved and math.floor(tonumber(saved.grade) or 0) or nil

            if saved and saved.pending then
                -- A pending grade decided against another grade than the one loaded now was
                -- overtaken by a change made outside the phone; that change wins.
                local from  = tonumber(saved.from)
                local grade = liveGrade
                if (from == nil or from == liveGrade)
                    and (savedGrade == liveGrade or job.set(src, activeJob, savedGrade)) then
                    grade = savedGrade
                end
                jobstore.addSaved(cid, activeJob, grade)
            elseif savedGrade ~= liveGrade then
                jobstore.addSaved(cid, activeJob, liveGrade)
            end
        end
    end

    local held = job.supportsMultijob() and job.getAll(src)
    if held then jobstore.syncHeld(cid, held, BLACKLIST) end
end

---Refreshes the rosters of every company a disconnecting player belonged to, using the cached
---citizenid and their saved jobs on a fresh thread.
---@param src number
function actions.onPlayerDropped(src)
    local cid = srcToCid[src]
    srcToCid[src] = nil
    if not cid then return end
    CreateThread(function()
        for jobName in pairs(jobstore.getSaved(cid)) do
            actions.notifyRoster(jobName)
        end
    end)
end

return actions
