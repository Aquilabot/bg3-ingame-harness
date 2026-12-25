-- Observes native reaction windows on the server and answers them on the client,
-- through the game's own reaction popup (Client/InterruptDecisionDriver.lua).
-- An "Automatic" request asks for no window: BG3 takes the reaction by the stored
-- preference and the probe requires the engine's own record of its use.
-- Lua never writes the server's interrupt decision map: BG3 closed itself in the
-- same second when it did.
local Probe = {}
local POLL_MS = 50
-- A cleanup decline gets this long on the client, and the server this long to close the window.
local DECLINE_MS, SETTLE_MS = 4500, 500
-- Cleanup awaits an answer the client may still be giving for this long at most.
local ANSWER_GRACE_MS = 6000
-- A window that stays this long on an automatic preference is a question, not a passing state.
local ASKED_MS = 1000
local pending, channel, watching
local Identity = Mods.BG3InGameHarness.EntityIdentity
local function Preferences() return Mods.BG3InGameHarness.InterruptPreferences end
local function now() return tonumber(Ext.Timer.ClockEpoch()) * 1000 end
local function safeId(value, limit)
    return type(value) == "string" and #value > 0 and #value <= limit and value:match("^[%w][%w_.-]*$") ~= nil
end
local function finite(value) return type(value) == "number" and value == value and math.abs(value) < math.huge end
local function copy(source)
    local result = {}
    for key, value in pairs(source) do result[key] = type(value) == "table" and copy(value) or value end
    return result
end
local function sameIdentity(left, right)
    for _, key in ipairs({ "interruptHandle", "observerUuid", "casterUuid", "interruptId", "sourceUuid", "targetUuid" }) do
        if left[key] ~= right[key] then return false end
    end
    for kind, id in pairs(left.channels) do
        if right.channels[kind] ~= nil and right.channels[kind] ~= id then return false end
    end
    return true
end

local function initialize()
    if channel then return end
    channel = Ext.Net.CreateChannel(ModuleUUID, "HarnessInterruptDecision")
    channel:SetHandler(function(reply, userId)
        if pending and type(reply) == "table" then pending.Reply(reply, userId) end
    end)
end

local function field(value, name)
    if value == nil then return nil end
    local ok, result = pcall(function() return value[name] end)
    return ok and result or nil
end
-- The interrupt whose Properties BG3 has just executed, from an AfterExecuteFunctor event, or
-- nil for any other context. This is the one record that every accepted reaction leaves. A
-- reaction to a roll (OnPostRoll) leaves it twice: RollOnly while the roll is being changed, and
-- again once the statuses of its Properties apply.
function Probe.Executed(event)
    local params = field(event, "Params")
    local kind = params and tostring(field(params, "Type")) or ""
    if (kind:match("%(([%w_]+)%)$") or kind) ~= "Interrupt" then return nil end
    local id = field(field(params, "Originator"), "InterruptId")
    if id == nil or tostring(id) == "" then return nil end
    local function who(name) local value = field(params, name); return value ~= nil and Identity.Canonical(value) or nil end
    return { Interrupt = tostring(id), Observer = who("Observer"), Source = who("Source"), Target = who("Target"),
        RollOnly = field(params, "OnlyAllowRollAdjustments") == true }
end

-- ServerInterruptUsed lives one frame and lists the interrupts BG3 executed on a status, a death
-- or a landed hit. It never names one that answered a roll or a damage instance, although its
-- cost was paid. The functors those interrupts execute do name them, so either record counts.
local function watchUse()
    if watching then return end
    Ext.Entity.OnCreateDeferred("ServerInterruptUsed", function(_, _, component)
        if pending and pending.Used then pending.Used(component) end
    end)
    Ext.Events.AfterExecuteFunctor:Subscribe(function(event)
        if pending and pending.Executed then pending.Executed(event) end
    end)
    watching = true
end

local function describe(readings)
    local rows = {}
    for _, reading in ipairs(readings) do
        rows[#rows + 1] = reading.interruptId .. " source=" .. reading.sourceUuid .. " target=" .. reading.targetUuid
            .. " caster=" .. reading.casterUuid
    end
    return table.concat(rows, "; ")
end

-- Visits every undecided event the server holds, in both of its homes.
local function walk(spend, visit)
    local stale = 0
    for _, entity in pairs(Ext.Entity.GetAllEntitiesWithComponent("ServerInterruptDataSingleton")) do
        spend()
        local component = entity.ServerInterruptDataSingleton
        if component == nil or component.Events == nil then error("native interrupt singleton unreadable") end
        for _, value in pairs(component.Events) do
            spend()
            if value.EventUuid == nil then error("native interrupt event identity unavailable") end
            visit(value.Event, value.EventUuid, "singleton")
        end
    end
    for _, entity in pairs(Ext.Entity.GetAllEntitiesWithComponent("ServerSpellCastInterrupt")) do
        spend()
        local component = entity.ServerSpellCastInterrupt
        -- The query walks the storages of the frame, the read resolves the entity as it is
        -- now. A cast that ended in between holds no window.
        if component == nil then stale = stale + 1
        elseif component.Event ~= nil then
            if component.SpellCastGuid == nil then error("native spell interrupt identity unavailable") end
            visit(component.Event, component.SpellCastGuid, "spell")
        end
    end
    return stale
end

-- Every proxy is consumed in the current callback. Only scalars survive a tick.
-- Set proxies enumerate numeric indices and EntityHandle values in SE v32.
-- Foreign readings are windows of an interrupt outside OwnInterruptPattern. Stale counts
-- spell entities the query still lists after their cast took the component away.
local function scan(request)
    local found, owned, visits, byHandle, owners, secondary, foreign = {}, {}, 0, {}, {}, {}, {}
    local stale
    local function spend()
        visits = visits + 1
        if visits > 512 then error("interrupt scan budget exceeded") end
    end
    local function inspect(undecided, eventId, kind)
        spend()
        if undecided == nil then return end
        local event = undecided.Event
        if event == nil or undecided.UndecidedInterrupts == nil then error("unreadable undecided interrupt") end
        for observer, interrupts in pairs(undecided.UndecidedInterrupts) do
            spend()
            for _, handle in pairs(interrupts) do
                spend()
                local owner, key = Identity.Canonical(observer) or "unresolved", tostring(handle)
                if owners[key] and owners[key] ~= owner
                    and (owners[key] == request.observerUuid or owner == request.observerUuid) then
                    error("native interrupt handle has inconsistent observers")
                end
                owners[key] = owner
            end
            if Identity.Canonical(observer) == request.observerUuid then
                for _, handle in pairs(interrupts) do
                    spend()
                    local entity = Ext.Entity.Get(handle)
                    local data = entity and entity.InterruptData
                    if data == nil then error("native interrupt data unavailable") end
                    do
                        local source, target = Identity.Canonical(event.Source), Identity.Canonical(event.Target)
                        local reading = { eventUuid = tostring(eventId), eventKind = kind, channels = { [kind] = tostring(eventId) },
                            sourceUuid = source or "unresolved", targetUuid = target or "unresolved",
                            observerUuid = request.observerUuid, interruptId = tostring(data.Interrupt),
                            interruptHandle = tostring(handle), casterUuid = Identity.Canonical(data.Caster) or "unresolved" }
                        local previous = byHandle[reading.interruptHandle]
                        if previous then
                            if not sameIdentity(previous, reading) then error("native interrupt handle has inconsistent identities") end
                            previous.channels[kind] = tostring(eventId)
                        else
                            byHandle[reading.interruptHandle] = reading
                            owned[#owned + 1] = reading
                            if not reading.interruptId:match(Preferences().OwnInterruptPattern) then foreign[#foreign + 1] = reading end
                            if tostring(data.Interrupt) == request.interruptId and source == request.sourceUuid
                                and Identity.Canonical(data.Caster) == request.observerUuid then
                                if target == request.targetUuid then found[#found + 1] = { Reading = reading }
                                elseif request.secondaryTargetUuid and target == request.secondaryTargetUuid then
                                    secondary[#secondary + 1] = { Reading = reading }
                                end
                            end
                        end
                    end
                end
            end
        end
    end
    stale = walk(spend, inspect)
    return found, owned, secondary, foreign, stale
end

-- Every window that still waits for the observer or for another player of the fixture,
-- whatever interrupt it offers and whoever caused it. User stays nil for one that no
-- client can answer. An odd shape is listed, not thrown: cleanup has to go on.
local function leftover(fixture, observerUuid)
    local windows, seen, visits = {}, {}, 0
    local function spend()
        visits = visits + 1
        if visits > 512 then error("interrupt scan budget exceeded") end
    end
    walk(spend, function(undecided)
        spend()
        for observer, interrupts in pairs(undecided and undecided.UndecidedInterrupts or {}) do
            spend()
            local actor = Identity.Canonical(observer)
            local user = actor and fixture:OwnsActor(actor) and Osi.Exists(actor) == 1
                and Osi.IsPlayer(actor) == 1 and Osi.GetReservedUserID(actor)
            if type(user) ~= "number" or user <= 0 then user = nil end
            if user or actor == observerUuid then
                for _, handle in pairs(interrupts) do
                    spend()
                    local entity, key = Ext.Entity.Get(handle), tostring(handle)
                    local data = entity and entity.InterruptData
                    if not seen[key] then
                        seen[key] = true
                        windows[#windows + 1] = { interruptHandle = key, observerUuid = actor,
                            interruptId = data and tostring(data.Interrupt) or "unreadable", user = data and user or nil }
                    end
                end
            end
        end
    end)
    table.sort(windows, function(left, right) return left.interruptHandle < right.interruptHandle end)
    return windows
end

-- Read-only: every engine-created undecided window currently offered to one
-- observer, as scalar readings. It never answers, so a scenario that relies on an
-- automatic preference can record whether BG3 still asked.
function Probe.Windows(observer)
    local actor = Identity.Canonical(observer)
    if actor == nil then error("Interrupt window reader requires an observer") end
    local _, owned = scan({ observerUuid = actor })
    return owned
end

function Probe.Start(context, fixture, request, isActive, trigger, ready)
    if pending then error("Only one native interrupt probe may be active") end
    if type(request) ~= "table" or not safeId(request.runId, 80) or not safeId(request.scenarioId, 100)
        or not safeId(request.stepId, 80) or request.sequence ~= 1
        or type(request.interruptId) ~= "string" or not Preferences().Owned(request.interruptId)
        or #request.interruptId > 200
        or request.decision ~= "Use" and request.decision ~= "Ignore" and request.decision ~= "Observe"
            and request.decision ~= "Automatic"
        or request.decision == "Automatic" and (request.secondaryTargetUuid ~= nil or request.answerDelayMs ~= nil)
        or not finite(request.deadline) or request.deadline <= now() or request.deadline > now() + 30000
        or not finite(request.expiresAt) or request.expiresAt < request.deadline
        or request.answerDelayMs ~= nil and (not finite(request.answerDelayMs) or request.answerDelayMs < 0 or request.answerDelayMs > 5000)
        or type(isActive) ~= "function" or type(trigger) ~= "function" or type(ready) ~= "function"
        or type(fixture) ~= "table" or type(fixture.OwnsActor) ~= "function" or not isActive() then
        error("Native interrupt probe requires an active bounded request")
    end
    request = copy(request)
    for _, key in ipairs({ "observerUuid", "sourceUuid", "targetUuid" }) do
        local actor = Identity.Canonical(request[key])
        if actor == nil or actor ~= request[key] or not fixture:OwnsActor(actor) or Osi.Exists(actor) ~= 1 then
            error("Native interrupt probe requires actors owned by its fixture")
        end
    end
    if request.secondaryTargetUuid ~= nil then
        local target = Identity.Canonical(request.secondaryTargetUuid)
        if target == nil or target ~= request.secondaryTargetUuid or not fixture:OwnsActor(target) or Osi.Exists(target) ~= 1
            or target == request.observerUuid or target == request.sourceUuid or target == request.targetUuid then
            error("Secondary interrupt target must be distinct and owned by the fixture")
        end
    end
    local user = Osi.GetReservedUserID(request.observerUuid)
    if Osi.IsPlayer(request.observerUuid) ~= 1 or type(user) ~= "number" or user <= 0 then
        error("Native interrupt observer requires a reserved player")
    end
    local _, initial = scan(request)
    if #initial > 0 then error("Native interrupt probe cannot take over an existing window") end
    initialize()
    local state = { Request = request, Events = {}, Seen = {}, Submitted = false, Finished = false,
        Observed = false, Closed = false, Triggered = false, Scans = 0, Stale = 0, Declines = {}, Uses = {} }
    if request.secondaryTargetUuid then
        state.Secondary = { TargetUuid = request.secondaryTargetUuid, Observed = false, Submitted = false, Closed = false }
    end
    pending = state
    local function secondaryResult()
        local secondary = state.Secondary
        if not secondary then return nil end
        return { targetUuid = secondary.TargetUuid, requestObserved = secondary.Observed,
            decisionAttempted = secondary.Attempted == true, decisionSubmitted = secondary.Submitted,
            decision = secondary.Decision, client = secondary.Client, resolved = secondary.Closed,
            absence = secondary.Closed and not secondary.Observed, match = secondary.Match and copy(secondary.Match) }
    end
    local function persist(phase)
        local artifact = { runId = request.runId, scenarioId = request.scenarioId, stepId = request.stepId,
            sequence = request.sequence, phase = phase, request = request, events = state.Events,
            requestObserved = state.Observed, decisionAttempted = state.Attempted == true,
            decisionSubmitted = state.Submitted, decision = state.Decision, client = state.Client,
            resolved = state.Closed, secondary = secondaryResult(), scans = state.Scans,
            staleSpellEntities = state.Stale, error = state.Error,
            declines = state.Declines, late = state.Late, preference = state.Preference,
            uses = state.Uses, usageError = state.UsageError }
        local encoded = Ext.Json.Stringify(artifact)
        if #encoded > 65536 then error("interrupt artifact exceeds limit") end
        local path = "BG3InGameHarness/TestHarness/runs/" .. request.runId .. "/interrupt-probe-" .. request.stepId .. ".json"
        if Ext.IO.SaveFile(path, encoded) ~= true or Ext.IO.LoadFile(path) ~= encoded then
            error("interrupt artifact write failed")
        end
    end
    local function record(readings, stale)
        state.Scans, state.Stale = state.Scans + 1, state.Stale + stale
        for _, reading in ipairs(readings) do
            local key = table.concat({ reading.eventKind, reading.eventUuid, reading.interruptHandle,
                reading.sourceUuid, reading.targetUuid, reading.interruptId }, ":")
            if not state.Seen[key] then
                if #state.Events >= 16 then error("interrupt observation budget exceeded") end
                state.Seen[key] = true
                state.Events[#state.Events + 1] = copy(reading)
            end
        end
    end
    local function same(reading, slot)
        local fixed = (slot or state).Match
        if not fixed or not sameIdentity(fixed, reading) then return false end
        for kind, id in pairs(reading.channels) do fixed.channels[kind] = id end
        return true
    end
    local function submit(match, decision, slot)
        slot = slot or state
        if slot == state.Secondary and decision ~= "Ignore" then error("Secondary interrupt can only be declined") end
        if slot.Attempted then return end
        if not isActive() or now() >= request.deadline then error("interrupt request expired") end
        if not fixture:OwnsActor(request.observerUuid) or Osi.Exists(request.observerUuid) ~= 1
            or Osi.IsPlayer(request.observerUuid) ~= 1 or Osi.GetReservedUserID(request.observerUuid) ~= user then
            error("native interrupt observer ownership changed")
        end
        for _, actor in ipairs({ request.sourceUuid, match.Reading.targetUuid }) do
            if not fixture:OwnsActor(actor) or Osi.Exists(actor) ~= 1 then error("interrupt participant ownership changed") end
        end
        slot.Observed, slot.Match = true, copy(match.Reading)
        persist(slot == state.Secondary and "secondary-native-request-observed" or "native-request-observed")
        slot.Attempted, slot.Decision = true, decision
        channel:SendToClient({ runId = request.runId, scenarioId = request.scenarioId, stepId = request.stepId,
            sequence = 1, slot = slot == state.Secondary and "secondary" or "primary", interruptId = request.interruptId,
            observerUuid = request.observerUuid, targetUuid = match.Reading.targetUuid, decision = decision,
            deadline = request.deadline }, user)
        slot.Sent = true
        persist("answer-requested")
    end
    local function close(absence)
        state.Closed, state.Finished = true, true
        if state.Secondary then state.Secondary.Closed = true end
        if state.Timer then Ext.Timer.Cancel(state.Timer); state.Timer = nil end
        pending = nil
        persist("native-window-drained")
        local result = state.Match and copy(state.Match) or {}
        result.runId, result.scenarioId, result.stepId, result.sequence = request.runId, request.scenarioId, request.stepId, 1
        result.requestObserved, result.decisionSubmitted, result.decision = state.Observed, state.Submitted, state.Decision
        result.resolved, result.absence, result.events, result.scans = state.Closed, absence == true, state.Events, state.Scans
        result.secondary = secondaryResult()
        result.used, result.uses, result.preference = state.IsUsed == true, state.Uses, state.Preference
        ready(result)
    end
    local function fail(message)
        if state.Failed then return end
        state.Failed = true
        state.Finished, state.Error = true, tostring(message):sub(1, 3500)
        if state.Timer then Ext.Timer.Cancel(state.Timer); state.Timer = nil end
        pcall(persist, "failed")
        context:Error("interrupt-probe-failed", state.Error)
    end
    local function use(row)
        if #state.Uses >= 16 then error("interrupt usage budget exceeded") end
        row.at = now()
        state.Uses[#state.Uses + 1] = row
    end
    -- The usage record of this interrupt by this observer, for the requested source and target.
    -- A use that names somebody else is kept as evidence and never counts. One whose event
    -- names nobody does: the interrupt and its owner already tell it apart in a fixture.
    local function used(component)
        if not state.Triggered or state.Finished then return end
        for handle, events in pairs(component.Interrupts) do
            local entity = Ext.Entity.Get(handle)
            local data = entity and entity.InterruptData
            if data and tostring(data.Interrupt) == request.interruptId
                and Identity.Canonical(data.Caster) == request.observerUuid then
                for event in pairs(events) do
                    local row = { reading = "component", source = Identity.Canonical(event.Source), target = Identity.Canonical(event.Target) }
                    use(row)
                    if (row.source or request.sourceUuid) == request.sourceUuid
                        and (row.target or request.targetUuid) == request.targetUuid then state.IsUsed = true end
                end
            end
        end
    end
    -- The same proof read from the functors the reaction executed. The pass that only changes the
    -- roll is not the end of it: the statuses a scenario reads next do not exist yet. BG3 names
    -- the creature that saves as Source or as Target, so the pair counts in either order.
    local function executed(event)
        if not state.Triggered or state.Finished then return end
        local reading = Probe.Executed(event)
        if not reading or reading.RollOnly or reading.Interrupt ~= request.interruptId
            or reading.Observer ~= request.observerUuid then return end
        use({ reading = "functors", source = reading.Source, target = reading.Target })
        local pair = { [request.sourceUuid] = true, [request.targetUuid] = true }
        if pair[reading.Source or request.sourceUuid] and pair[reading.Target or request.targetUuid] then state.IsUsed = true end
    end
    local function guarded(read)
        return request.decision == "Automatic" and function(value)
            local ok, failure = pcall(read, value)
            if not ok then state.UsageError = tostring(failure):sub(1, 500) end
        end or nil
    end
    state.Used, state.Executed = guarded(used), guarded(executed)
    -- "answered" only says that the popup command ran. The window must still drain.
    state.Reply = function(reply, userId)
        local decline = state.Declines[#state.Declines]
        if decline and reply.slot == decline.slot and reply.runId == request.runId and userId == decline.user then
            decline.status, decline.repliedAt = tostring(reply.status), decline.repliedAt or now()
            decline.error = reply.error and tostring(reply.error):sub(1, 500) or nil
            pcall(persist, "cleanup-answered")
            return
        end
        local slot = reply.slot == "primary" and state or reply.slot == "secondary" and state.Secondary or nil
        if userId ~= user or not slot or not slot.Attempted or slot.Client then return end
        for _, key in ipairs({ "runId", "scenarioId", "stepId", "sequence", "interruptId", "observerUuid" }) do
            if reply[key] ~= request[key] then return end
        end
        if reply.targetUuid ~= slot.Match.targetUuid or reply.decision ~= slot.Decision
            or reply.status ~= "answered" and reply.status ~= "error" then return end
        local ok, encoded = pcall(Ext.Json.Stringify, reply)
        if not ok or #encoded > 16384 then
            slot.Client = { status = "error", error = "client reply unreadable or over its limit" }
        else
            slot.Client = { status = reply.status, error = reply.error, report = reply.report }
        end
        slot.Submitted = slot.Client.status == "answered"
        local saved, failure = pcall(persist, slot.Submitted and "answer-submitted" or "answer-failed")
        if state.Finished then return end
        if not saved then fail(failure)
        elseif not slot.Submitted then fail("native reaction popup was not answered: " .. tostring(slot.Client.error)) end
    end
    -- A window left open holds the observer, the cast and the Force Turn Based turn, so every
    -- other cleanup barrier waits for it too. Cleanup
    -- declines them one at a time, those of a second owned observer included: this run is
    -- over, and a decline is what a player who wants nothing would press.
    local function decline(windows)
        local last = state.Declines[#state.Declines]
        if last and now() < (last.repliedAt or last.deadline) + SETTLE_MS then return end
        -- An answer the client may still be giving is awaited, never crossed.
        local patience = math.min(request.deadline + SETTLE_MS, state.DrainSince + ANSWER_GRACE_MS)
        for _, slot in ipairs({ state, state.Secondary }) do
            if slot.Sent and not slot.Client and now() < patience then return end
        end
        local deadline = math.min(now() + DECLINE_MS, request.expiresAt)
        if deadline <= now() or #state.Declines >= 16 then return end
        -- The window asked least often goes first, so one that refuses cannot starve the rest.
        local asked, window = {}, nil
        for _, row in ipairs(state.Declines) do asked[row.interruptHandle] = (asked[row.interruptHandle] or 0) + 1 end
        for _, row in ipairs(windows) do
            if row.user and (not window or (asked[row.interruptHandle] or 0) < (asked[window.interruptHandle] or 0)) then
                window = row
            end
        end
        if not window then return end
        local row = copy(window)
        row.slot, row.deadline = "cleanup-" .. (#state.Declines + 1), deadline
        state.Declines[#state.Declines + 1] = row
        persist("cleanup-answer-requested")
        channel:SendToClient({ runId = request.runId, scenarioId = request.scenarioId, stepId = request.stepId,
            sequence = 1, slot = row.slot, interruptId = row.interruptId, observerUuid = row.observerUuid,
            decision = "Ignore", deadline = deadline }, row.user)
    end
    context:BeforeCleanup("native interrupt window drained before actor removal", function()
        if state.Timer then Ext.Timer.Cancel(state.Timer); state.Timer = nil end
        -- The client's late answers still have to reach this run.
        state.Finished, pending = true, state
        -- Only a window found after the run had closed its own is news; a window that opens
        -- once cleanup lets a held cast go is declined and nothing more.
        if not state.DrainSince then state.DrainSince, state.ClosedByRun = now(), state.Closed end
        local ok, windows = pcall(function()
            local open = leftover(fixture, request.observerUuid)
            if #open > 0 and state.ClosedByRun and not state.Late then
                local names = {}
                for _, row in ipairs(open) do names[#names + 1] = row.interruptId .. " observer=" .. row.observerUuid end
                state.Late = table.concat(names, "; "):sub(1, 1000)
                persist("late-window-at-cleanup")
            end
            if #open > 0 then decline(open) end
            return open
        end)
        if not ok then
            -- One unreadable poll is not a verdict: the harness bounds the wait.
            if not state.DrainError then
                state.DrainError = tostring(windows):sub(1, 1000)
                state.Error = state.Error or state.DrainError
                pcall(persist, "cleanup-drain-failed")
            end
            return false
        end
        if #windows > 0 then return false end
        if not state.Drained then
            state.Drained = true
            if not state.Closed or #state.Declines > 0 then pcall(persist, "cleanup-drained") end
            state.Closed = true
            if state.Secondary then state.Secondary.Closed = true end
        end
        -- The second value fails a run that had passed over a window nobody accounted for.
        return true, state.Late and { Fault = "unanswered native window at cleanup: " .. state.Late } or nil
    end)
    context:Defer(function()
        if state.Timer then Ext.Timer.Cancel(state.Timer) end
        state.Finished = true
        if pending == state then pending = nil end
    end)
    local poll
    poll = function()
        state.Timer = nil
        if state.Finished or pending ~= state then return end
        if not isActive() then return end
        local ok, failure = xpcall(function()
            local matches, owned, secondary, foreign, stale = scan(request)
            record(owned, stale)
            if request.decision == "Automatic" then
                if #owned > 0 then
                    state.AskedAt = state.AskedAt or now()
                    if now() - state.AskedAt >= ASKED_MS then
                        error("BG3 asks although the stored preference is automatic: " .. describe(owned))
                    end
                else
                    state.AskedAt = nil
                    if state.IsUsed then state.Decision = "Automatic"; close(false); return end
                end
                if now() >= request.deadline then
                    error("BG3 did not use the automatic reaction before deadline; uses " .. Ext.Json.Stringify(state.Uses)
                        .. (state.UsageError and "; usage unreadable: " .. state.UsageError or "")
                        .. (#owned > 0 and "; window open: " .. describe(owned) or ""))
                end
                state.Timer = Ext.Timer.WaitForRealtime(math.min(POLL_MS, request.deadline - now()), poll)
                return
            end
            if #matches > 1 or #secondary > 1 then error("ambiguous concurrent native interrupt requests") end
            -- One of our own reactions for another source or target is a defect of the
            -- mechanic. A foreign window is never answered, and the run cannot close over it.
            if #owned > #matches + #secondary + #foreign then
                error("uncorrelated native interrupt remains on observer: " .. describe(owned) .. "; requested "
                    .. request.interruptId .. " source=" .. request.sourceUuid .. " target=" .. request.targetUuid)
            end
            for _, group in ipairs({ { Matches = matches, Slot = state }, { Matches = secondary, Slot = state.Secondary } }) do
                if #group.Matches == 1 then
                    local match = group.Matches[1]
                    if group.Slot.Match and not same(match.Reading, group.Slot) then error("native interrupt identity changed") end
                    if now() >= request.deadline then error("native interrupt window exceeded deadline") end
                    local decision = group.Slot == state and request.decision == "Use" and "Use" or "Ignore"
                    -- A person needs time to answer, and a mechanic must survive that wait.
                    group.Slot.OpenPolls = (group.Slot.OpenPolls or 0) + 1
                    if (group.Slot.OpenPolls - 1) * POLL_MS >= (request.answerDelayMs or 0) then
                        submit(match, decision, group.Slot)
                    end
                end
            end
            if #owned == 0 then
                local secondary = state.Secondary
                if state.Submitted and (not secondary or secondary.Submitted
                    or not secondary.Observed and now() >= request.deadline) then
                    close(false); return
                end
                if request.decision == "Observe" and not state.Observed and now() >= request.deadline then
                    close(true); return
                end
            end
            if now() >= request.deadline then
                error("native interrupt request was not observed or did not drain before deadline"
                    .. (#foreign > 0 and "; foreign window open: " .. describe(foreign) or ""))
            end
            state.Timer = Ext.Timer.WaitForRealtime(math.min(POLL_MS, request.deadline - now()), poll)
        end, debug.traceback)
        if not ok then fail(failure) end
    end
    local ok, failure = xpcall(function()
        if state.Used then
            watchUse()
            local _, report = Preferences().Automatic(context, request.observerUuid,
                request.interruptId, function(actor) return fixture:OwnsActor(actor) end)
            state.Preference = report
        end
        persist("armed")
        if not context:Checkpoint("interrupt-probe-armed", { stepId = request.stepId, observer = request.observerUuid,
            source = request.sourceUuid, target = request.targetUuid, interrupt = request.interruptId })
            or not isActive() or now() >= request.deadline then error("interrupt trigger no longer authorized") end
        state.Triggered = true
        trigger()
        poll()
    end, debug.traceback)
    if not ok then fail(failure) end
    return { IsDrained = function()
        if not state.Closed then return false end
        -- Asked from cleanup barriers, where an unreadable poll must not end the wait.
        local ok, open = pcall(leftover, fixture, request.observerUuid)
        return ok and #open == 0
    end }
end
return Probe
