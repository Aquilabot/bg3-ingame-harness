local EntityIdentity = Mods.BG3InGameHarness.EntityIdentity
local Crash = Mods.BG3InGameHarness.IntroSkipProtocol
local WakeUp = Mods.BG3InGameHarness.IntroWakeUpProtocol
local LineSkip = Mods.BG3InGameHarness.IntroLineSkipProtocol

-- Waits until the two dialogues that open the first act have left the avatar of a new campaign.
-- * CRA_Crash is a cinematic of about 77 s. Its end is not the end of the intro: BG3 starts the
--   wake-up a moment later.
-- * CRA_AvatarWakesUp says a line, asks for one of two answers, replies and closes. The wait selects
--   its first answer.
-- Only these two dialogues are accepted, by their resources, with the avatar as speaker. Any other
-- one ends the run with an error, and the client never touches it.
local Intro = { TimeoutMs = 120000, PollMs = 250 }
-- The nodes of the wake-up dialogue on the way to its first answer and from there to its end.
local NODES = { [WakeUp.Greeting] = true, [WakeUp.Answer] = true, [WakeUp.Terminal] = true,
    ["4136fd28-3d72-e0de-6842-a6c3f0b2e7db"] = true }
for node in pairs(LineSkip.BeforeAnswer) do NODES[node] = true end
for node in pairs(LineSkip.AfterAnswer) do NODES[node] = true end
local FAILURE = "created-avatar-intro-failed"
local function now() return tonumber(Ext.Timer.ClockEpoch()) * 1000 end

local function profileOf(actor)
    local user = Osi.GetReservedUserID(actor)
    return type(user) == "number" and EntityIdentity.Canonical(Osi.GetUserProfileID(user)) or nil
end

-- Writes down what replaced the dialogue that was expected, before the run ends with an error.
local function observeInstanceChange(intro, character, manager, id, instance)
    if intro.InstanceChangeObserved then return end
    intro.InstanceChangeObserved = true
    local fields = { actor = intro.Actor, expectedDialogId = intro.InstanceId, incomingDialogId = id,
        elapsedMs = now() - intro.StartedAt,
        readErrors = 0, speakersInspected = 0, actorSpeakerMatches = 0, speakersTruncated = false }
    local function read(object, key)
        if object == nil then return nil end
        local ok, value = pcall(function() return object[key] end)
        if not ok then fields.readErrors = fields.readErrors + 1; return nil end
        return value
    end
    local function scalar(value)
        if type(value) == "string" then return value:sub(1, 512) end
        if type(value) == "boolean" or type(value) == "number" and value > -math.huge and value < math.huge then return value end
        return "unavailable"
    end
    local ok, failure = pcall(function()
        fields.instanceId = scalar(read(instance, "DialogId"))
        local active = read(instance, "ActiveDialog")
        fields.activeResourceUuid = scalar(read(active, "UUID"))
        fields.activeResourceFile = scalar(read(active, "FileName"))
        fields.initialResourceUuid = scalar(read(instance, "InitialDialogResourceUUID"))
        fields.resourceUuid = scalar(read(instance, "DialogResourceUUID"))
        fields.nodeUuid = scalar(read(read(instance, "CurrentNode"), "UUID"))
        fields.inDialog = scalar(read(character, "InDialog"))
        fields.reservedForDialog = scalar(read(character, "ReservedForDialog"))
        fields.previousInstancePresent = read(read(manager, "Dialogs"), intro.InstanceId) ~= nil
        for _, name in ipairs({ "AutomatedDialog", "IsWorld", "IsTimelineEnabled", "IsPlayerWatchingTimeline",
            "TimelineConfirmed", "StartPaused", "IsPaused", "UnloadRequested" }) do fields[name] = scalar(read(instance, name)) end
        local speakers = read(instance, "Speakers")
        local uuids = {}
        if speakers == nil then fields.speakerUuids = "unavailable"; return end
        for index, handle in ipairs(speakers) do
            if index > 8 then fields.speakersTruncated = true; break end
            fields.speakersInspected = fields.speakersInspected + 1
            local resolved, uuid = pcall(Ext.Entity.HandleToUuid, handle)
            if not resolved then fields.readErrors = fields.readErrors + 1 end
            local canonical = resolved and type(uuid) == "string" and EntityIdentity.Canonical(uuid) or nil
            uuids[#uuids + 1] = canonical or "unavailable"
            if canonical == intro.Actor then fields.actorSpeakerMatches = fields.actorSpeakerMatches + 1 end
        end
        fields.speakerUuids = table.concat(uuids, ",")
    end)
    if not ok then fields.readErrors = fields.readErrors + 1; fields.readFailure = tostring(failure):sub(1, 512) end
    intro.Context:Checkpoint("created-avatar-intro-instance-change", fields)
end

-- The crash ends when its instance leaves the avatar: a reserved or started wake-up, or its absence.
-- The stop is sent once; the client also stops by itself when its replicated DialogId changes.
local function endCrashStage(intro)
    if intro.Stage ~= "crash" or intro.CrashObservedAt == nil or intro.CrashStageMs ~= nil then return end
    intro.CrashStageMs = now() - intro.CrashObservedAt
    if intro.SkipRequested then Mods.BG3InGameHarness.IntroSkipHarness.Stop(intro.Context) end
end

-- BG3 reserves the wake-up instance before it sets its ActiveDialog. This exact partial identity
-- permits waiting, never an answer.
local function reservedForWakeUp(instance, character)
    if character == nil or character.InDialog ~= false or character.ReservedForDialog ~= true then return false end
    for name, expected in pairs({ AutomatedDialog = false, IsWorld = false, IsTimelineEnabled = true,
        IsPlayerWatchingTimeline = false, TimelineConfirmed = false, StartPaused = false,
        IsPaused = false, UnloadRequested = false }) do
        if instance[name] ~= expected then return false end
    end
    return instance.CurrentNode == nil or instance.CurrentNode.UUID == ""
end

-- What follows the crash on the avatar: "pending", true for the started wake-up, or false.
local function followsCrash(intro, instance, id, character)
    if intro.Stage ~= "crash" then return false end
    local active = instance.ActiveDialog
    if active == nil or intro.PendingWakeId ~= nil then
        if id <= 0 or instance.DialogId ~= id or instance.InitialDialogResourceUUID ~= WakeUp.InitialResource
            or instance.DialogResourceUUID ~= WakeUp.InitialResource or instance.Speakers == nil then return false end
        local count = 0
        for _, handle in ipairs(instance.Speakers) do
            count = count + 1
            if count > 1 or not EntityIdentity.Equals(Ext.Entity.HandleToUuid(handle), intro.Actor) then return false end
        end
        if count ~= 1 then return false end
    end
    if active == nil then return reservedForWakeUp(instance, character) and "pending" end
    return active.UUID == WakeUp.Resource and WakeUp.MatchesFile(active.FileName)
        and instance.InitialDialogResourceUUID == WakeUp.InitialResource
end

-- Answers the current instance of the intro, or nil and whether the avatar is free of both dialogues.
local function readInstance(intro)
    local actor = Ext.Entity.Get(intro.Actor)
    if actor == nil then error("created-avatar-intro-actor-unavailable") end
    local character = actor.ServerCharacter
    local flagsClear = character ~= nil and character.InDialog == false and character.ReservedForDialog == false
    local manager = Ext.Utils.GetDialogManager()
    if manager == nil or manager.Dialogs == nil then
        if intro.PendingWakeId ~= nil then error("created-avatar-intro-pending-instance-unavailable") end
        return nil, false
    end
    local dialogState = actor.DialogState
    local id = dialogState and dialogState.DialogId
    if id ~= nil and (type(id) ~= "number" or id ~= id or id % 1 ~= 0) then
        error("created-avatar-intro-dialog-id-unavailable")
    end
    local instance = id ~= nil and manager.Dialogs[id] or nil
    if intro.PendingWakeId ~= nil and (id ~= intro.PendingWakeId or instance == nil) then
        observeInstanceChange(intro, character, manager, id, instance)
        error("created-avatar-intro-pending-instance-changed")
    end
    local transition = false
    if instance ~= nil and intro.InstanceId ~= nil and id ~= intro.InstanceId then
        local read, matches = pcall(followsCrash, intro, instance, id, character)
        if read and matches == "pending" then
            if intro.PendingWakeId == nil then
                intro.PendingWakeId = id
                endCrashStage(intro)
                if not intro.Context:Checkpoint("created-avatar-intro-wakeup-pending", { actor = intro.Actor,
                    dialogId = id, initialResourceUuid = WakeUp.InitialResource, previousDialogId = intro.InstanceId,
                    elapsedMs = now() - intro.StartedAt, crashStageMs = intro.CrashStageMs,
                    deadlineEpochMs = intro.Deadline }) then error("created-avatar-intro-pending-checkpoint-failed") end
                if now() >= intro.Deadline then error("created-avatar-intro-timeout") end
            end
            return nil, false
        end
        transition = read and matches == true
        if not transition then
            observeInstanceChange(intro, character, manager, id, instance)
            error("created-avatar-intro-instance-changed")
        end
        endCrashStage(intro)
    end
    -- Leaving the component of the avatar is not enough while the observed instance still exists.
    if instance == nil and intro.InstanceId ~= nil then instance = manager.Dialogs[intro.InstanceId] end
    if instance == nil then
        endCrashStage(intro)
        local previousAbsent = intro.CrashId == nil or manager.Dialogs[intro.CrashId] == nil
        return nil, previousAbsent and flagsClear and (dialogState == nil or id ~= nil)
    end
    if instance.DialogId ~= (transition and id or intro.InstanceId or id) then error("created-avatar-intro-instance-mismatch") end
    local wake = transition or intro.Stage == "wake"
    local active = instance.ActiveDialog
    if active == nil or tostring(active.UUID):lower() ~= (wake and WakeUp.Resource or Crash.Resource)
        or wake and not WakeUp.MatchesFile(active.FileName) then
        error("created-avatar-intro-unexpected-dialogue")
    end
    local initial = instance.InitialDialogResourceUUID
    if initial ~= (wake and WakeUp.InitialResource or Crash.InitialResource) then
        error("created-avatar-intro-resource-changed")
    end
    local speakers, matches = instance.Speakers, 0
    if speakers == nil then error("created-avatar-intro-speakers-unavailable") end
    for index, handle in ipairs(speakers) do
        if index > 32 then error("created-avatar-intro-speakers-limit") end
        local uuid = Ext.Entity.HandleToUuid(handle)
        if type(uuid) ~= "string" then error("created-avatar-intro-speaker-unavailable") end
        if EntityIdentity.Equals(uuid, intro.Actor) then matches = matches + 1 end
    end
    if matches ~= 1 then error("created-avatar-intro-speaker-mismatch") end
    if not wake then return { Id = instance.DialogId, InitialResource = initial, Stage = "crash" } end
    local node = instance.CurrentNode and instance.CurrentNode.UUID
    if node ~= nil and node ~= "" and not NODES[node] then error("created-avatar-intro-wakeup-branch-changed") end
    intro.PendingWakeId = nil
    return { Id = instance.DialogId, InitialResource = initial, Stage = "wake", Node = node,
        Selection = instance.NodeSelection }
end

-- What each request to the client carries. Its harness checks the avatar and the dialogue again.
local function request(intro, protocol)
    return { version = 1, runId = intro.Run.RunId, scenarioId = intro.Run.ScenarioId, actorUuid = intro.Actor,
        profileUuid = intro.Profile, dialogId = intro.InstanceId, deadlineEpochMs = intro.Deadline,
        resourceUuid = protocol.Resource, initialResourceUuid = protocol.InitialResource }
end

-- Only under --fast-intro: one bounded request per observed spoken line, before the answer is
-- requested or after it executed. The greeting keeps its exact answer, and no request overlaps another.
local function skipLine(intro, node, at)
    if intro.Run.FastIntro ~= true or intro.LineSkipPending then return end
    local lines = intro.AnswerExecuted and LineSkip.AfterAnswer or not intro.AnswerRequested and LineSkip.BeforeAnswer
    if not lines or not lines[node] then return end
    local line = intro.Lines[node] or { Requests = 0 }
    intro.Lines[node] = line
    if line.Requests >= LineSkip.MaxRequestsPerNode or line.At ~= nil and at - line.At < LineSkip.RetryMs then return end
    line.Requests, line.At = line.Requests + 1, at
    intro.LineSkipPending, intro.LineRequests = true, intro.LineRequests + 1
    local value = request(intro, LineSkip)
    value.nodeUuid, value.sequence = node, intro.LineRequests
    Mods.BG3InGameHarness.IntroLineSkipHarness.Start(intro.Context, value, intro.Active, function(result)
        if not intro.Active() then return end
        intro.LineSkipPending = false
        if result.Executed then intro.LineSkips = intro.LineSkips + 1 end
    end)
end

-- Notes a new instance and offers the crash to its skip. Answers false when the run has ended.
local function adopt(intro, instance, at)
    if intro.InstanceId == instance.Id then return true end
    if intro.Stage == "crash" then intro.CrashId = intro.InstanceId end
    intro.InstanceId, intro.Stage = instance.Id, instance.Stage
    if not intro.Context:Checkpoint("created-avatar-intro-observed", { actor = intro.Actor, dialogId = intro.InstanceId,
        activeResourceUuid = intro.Stage == "wake" and WakeUp.Resource or Crash.Resource,
        initialResourceUuid = instance.InitialResource }) then return false end
    if intro.Stage == "crash" and not intro.SkipRequested then
        intro.SkipRequested, intro.CrashObservedAt = true, at
        Mods.BG3InGameHarness.IntroSkipHarness.Start(intro.Context, request(intro, Crash), intro.Active,
            function(evidence) if intro.Active() then intro.SkipEvidence = evidence end end)
    end
    return true
end

-- Skips the lines of the wake-up and answers it. Answers false when the run has ended.
local function followWakeUp(intro, instance, at)
    local count = 0
    if instance.Selection ~= nil then
        for _ in ipairs(instance.Selection) do count = count + 1; if count > 2 then break end end
    end
    local node = instance.Node or "unavailable"
    local signature = node .. ":" .. tostring(instance.Selection ~= nil and count or "unavailable")
    if intro.WakeSignature ~= signature then
        intro.WakeObservations = intro.WakeObservations + 1
        if intro.WakeObservations > 16 then error("created-avatar-intro-observation-limit") end
        intro.WakeSignature = signature
        if not intro.Context:Checkpoint("created-avatar-intro-wakeup-state", { actor = intro.Actor,
            dialogId = intro.InstanceId, nodeUuid = node, selectionAvailable = instance.Selection ~= nil,
            selectionCount = count, selectionTruncated = count > 2,
            index = intro.WakeObservations, limit = 16, elapsedMs = at - intro.StartedAt }) then return false end
    end
    if instance.Node == WakeUp.Terminal and not intro.TerminalSeen then
        intro.TerminalSeen = true
        if not intro.Context:Checkpoint("created-avatar-intro-terminal-observed", { actor = intro.Actor,
            dialogId = intro.InstanceId, nodeUuid = instance.Node }) then return false end
    end
    -- The answer never overlaps the skip of the crash: its harness bounds the time to its end report.
    if intro.SkipRequested and intro.SkipEvidence == nil then return true end
    skipLine(intro, instance.Node, at)
    if instance.Node == WakeUp.Greeting and not intro.AnswerRequested and not intro.LineSkipPending and count > 0 then
        if count ~= 2 then error("created-avatar-intro-wakeup-answer-count") end
        intro.AnswerRequested = true
        local value = request(intro, WakeUp)
        value.answerUuid = WakeUp.Answer
        Mods.BG3InGameHarness.IntroWakeUpHarness.Start(intro.Context, value, intro.Active,
            function() if intro.Active() then intro.AnswerExecuted = true end end)
    end
    return true
end

-- Counts one sample without either dialogue. Answers what the wait found once two in a row end it.
local function settle(intro, at)
    -- BG3 starts the wake-up some time after the crash ends. That gap does not complete the intro.
    local resolved = intro.InstanceId == nil or intro.Stage == "wake" and intro.AnswerExecuted and intro.TerminalSeen
    intro.ClearSamples = resolved and intro.ClearSamples + 1 or 0
    -- A skipped line must not carry the dialogue past its last node unseen; it would never resolve.
    if intro.LineSkips > 0 and intro.AnswerExecuted and not intro.TerminalSeen then
        intro.UnseenSamples = intro.UnseenSamples + 1
        if intro.UnseenSamples >= 2 then error("created-avatar-intro-terminal-unobserved") end
    end
    if intro.ClearSamples < 2 then return nil end
    local skip = intro.SkipEvidence or {}
    local result = { observed = intro.InstanceId ~= nil, elapsedMs = at - intro.StartedAt, crashStageMs = intro.CrashStageMs,
        crashSkips = skip.Attempts, crashSkipEnd = skip.Reason, answered = intro.AnswerExecuted == true,
        lineRequests = intro.LineRequests, lineSkips = intro.LineSkips }
    local fields = { actor = intro.Actor, dialogId = intro.InstanceId or "absent" }
    for key, value in pairs(result) do fields[key] = value end
    if not intro.Context:Checkpoint("created-avatar-intro-complete", fields) then return nil end
    if intro.Context:GetDeadlineEpochMs() ~= intro.RunDeadline or now() >= intro.Deadline then
        error("created-avatar-intro-timeout")
    end
    return result
end

-- run: RunId, ScenarioId, FastIntro and Active(). Calls ready(result) once, or ends the run with an error.
function Intro.Wait(context, run, actor, ready)
    local startedAt, runDeadline = now(), context:GetDeadlineEpochMs()
    if runDeadline == nil then error("created-avatar-intro-run-expired") end
    local intro = { Context = context, Run = run, Actor = EntityIdentity.Canonical(actor), Profile = profileOf(actor),
        StartedAt = startedAt, RunDeadline = runDeadline, Deadline = math.min(startedAt + Intro.TimeoutMs, runDeadline),
        ClearSamples = 0, UnseenSamples = 0, WakeObservations = 0, LineRequests = 0, LineSkips = 0, Lines = {} }
    if intro.Profile == nil then error("created-avatar-intro-profile-unavailable") end
    function intro.Active() return not intro.Finished and run.Active() end
    local poll
    local function guarded()
        intro.Timer = nil
        if not intro.Active() then return end
        local ok, failure = xpcall(poll, debug.traceback)
        -- Also an error of the callback, which runs when the wait itself has finished.
        if not ok and run.Active() then
            intro.Finished = true
            context:Error(FAILURE, tostring(failure):sub(1, 3500))
        end
    end
    poll = function()
        local at, result = now(), nil
        if context:GetDeadlineEpochMs() ~= runDeadline or at >= intro.Deadline or at < startedAt then
            error("created-avatar-intro-timeout")
        end
        if tostring(Ext.Utils.GetGameState()) ~= "Running" then
            intro.ClearSamples = 0
        else
            if not EntityIdentity.Equals(Osi.GetHostCharacter(), intro.Actor) or Osi.IsPlayer(intro.Actor) ~= 1
                or profileOf(intro.Actor) ~= intro.Profile then
                error("created-avatar-intro-avatar-changed")
            end
            local instance, cleared = readInstance(intro)
            if instance ~= nil then
                intro.ClearSamples = 0
                if not adopt(intro, instance, at) or intro.Stage == "wake" and not followWakeUp(intro, instance, at) then return end
            elseif cleared then
                result = settle(intro, at)
            else
                intro.ClearSamples = 0
            end
        end
        if not intro.Active() then return end
        if result then
            intro.Finished = true
            ready(result)
            return
        end
        intro.Timer = Ext.Timer.WaitForRealtime(math.max(1, math.min(Intro.PollMs, intro.Deadline - at)), guarded)
    end
    context:Defer(function()
        intro.Finished = true
        if intro.Timer then Ext.Timer.Cancel(intro.Timer); intro.Timer = nil end
    end)
    if not context:Checkpoint("created-avatar-intro-started", { actor = intro.Actor,
        deadlineEpochMs = intro.Deadline, timeoutMs = intro.Deadline - startedAt, fastIntro = run.FastIntro == true }) then return end
    guarded()
end

return Intro
