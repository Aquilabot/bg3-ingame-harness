-- The wait for the intro of a new campaign: the crash cinematic, the wake-up that follows it and the
-- exact answer, with the dialogues of BG3 and the three client drivers doubled.
local ROOT = "mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/"
local HOST, OTHER = "11111111-1111-4111-8111-111111111111", "99999999-9999-4999-8999-999999999999"
local PROFILE = "22222222-2222-4222-8222-222222222222"
local FIRST, REPLY, REPLY_END = "12339ba3-afe2-b203-e564-504f42ac198f", "5a6d9f65-cc43-4d8c-d818-e79322043086",
    "02f2660e-fdcd-c1a8-085a-7507e705ebee"
Ext = { Require = function(path) return dofile(ROOT .. path) end }
local Crash, WakeUp, Line = dofile(ROOT .. "IntroSkipProtocol.lua"), dofile(ROOT .. "IntroWakeUpProtocol.lua"), dofile(ROOT .. "IntroLineSkipProtocol.lua")
local count = 0
local function test(name, run)
    local ok, failure = xpcall(run, debug.traceback)
    if not ok then error(name .. ": " .. tostring(failure), 0) end
    count = count + 1
end

local function crash(id)
    return { DialogId = id, ActiveDialog = { UUID = Crash.Resource }, Speakers = { HOST }, InitialDialogResourceUUID = Crash.InitialResource }
end
local function wake(id, node)
    return { DialogId = id, ActiveDialog = { UUID = WakeUp.Resource, FileName = WakeUp.File }, Speakers = { HOST },
        InitialDialogResourceUUID = WakeUp.InitialResource, DialogResourceUUID = WakeUp.InitialResource,
        CurrentNode = { UUID = node or WakeUp.Greeting },
        NodeSelection = { { Node = { UUID = WakeUp.Answer } }, { Node = { UUID = WakeUp.Alternative } } } }
end
local function reserved(id)
    local instance = wake(id, "")
    instance.ActiveDialog, instance.NodeSelection = nil, nil
    instance.AutomatedDialog, instance.IsWorld, instance.IsTimelineEnabled = false, false, true
    instance.IsPlayerWatchingTimeline, instance.TimelineConfirmed = false, false
    instance.StartPaused, instance.IsPaused, instance.UnloadRequested = false, false, false
    return instance
end

-- options: Crash = false starts without dialogue; Fast; Deadline; FailCheckpoint; OnCheckpoint(phase);
-- DelaySkip, DelayAnswer and DelayLine keep the answer of a driver until the case gives it.
local function world(options)
    options = options or {}
    local w = { Now = 0, Dialogs = {}, Checkpoints = {}, Skips = {}, Stops = {}, Answers = {}, Lines = {}, Ready = {}, Deferred = {}, Timer = nil,
        Character = { InDialog = false, ReservedForDialog = false }, Host = HOST, Profile = PROFILE, State = "Running", Active = true }
    if options.Crash ~= false then w.Dialogs[7], w.DialogState = crash(7), { DialogId = 7 } end
    w.Manager = { Dialogs = w.Dialogs }
    Osi = { GetHostCharacter = function() return "Human_" .. w.Host end, IsPlayer = function() return w.Player or 1 end,
        GetReservedUserID = function() return 65537 end, GetUserProfileID = function() return w.Profile end }
    Ext = {
        Entity = { Get = function() if not w.Gone then return { ServerCharacter = w.Character, DialogState = w.DialogState } end end,
            HandleToUuid = function(handle) if w.SpeakerFails then error("speaker") end; return handle end },
        Timer = { ClockEpoch = function() return w.Now / 1000 end, Cancel = function() w.Timer = nil end,
            WaitForRealtime = function(ms, fn)
                assert(w.Timer == nil, "Two polls at once")
                w.Timer = { At = w.Now + ms, Fn = fn }
                return w.Timer
            end },
        Utils = { GetGameState = function() return w.State end, GetDialogManager = function()
            if w.ManagerFails then error("manager") end
            return w.Manager
        end },
    }
    local function guarded(value, protocol)
        assert(protocol.Validate(value) and value.runId == "run-intro" and value.actorUuid == HOST and value.profileUuid == PROFILE
            and value.deadlineEpochMs <= 120000, "A request lost its identity")
    end
    Mods = { BG3InGameHarness = { EntityIdentity = dofile(ROOT .. "Server/EntityIdentity.lua"),
        IntroSkipProtocol = Crash, IntroWakeUpProtocol = WakeUp, IntroLineSkipProtocol = Line,
        IntroSkipHarness = {
            Start = function(_, value, _, observe)
                guarded(value, Crash)
                if options.SkipFails then error("intro-skip-transport") end
                w.Skips[#w.Skips + 1] = { DialogId = value.dialogId, At = w.Now, Observe = observe }
            end,
            Stop = function()
                w.Stops[#w.Stops + 1] = w.Now
                if not options.DelaySkip and not w.SkipReported then w.Skips[1].Observe({ Attempts = 1, Reason = "stopped" }) end
            end },
        IntroWakeUpHarness = { Start = function(_, value, _, ready)
            guarded(value, WakeUp)
            w.Answers[#w.Answers + 1] = { DialogId = value.dialogId, Ready = ready }
            if not options.DelayAnswer then ready() end
        end },
        IntroLineSkipHarness = { Start = function(_, value, _, observe)
            guarded(value, Line)
            w.Lines[#w.Lines + 1] = { Node = value.nodeUuid, Sequence = value.sequence, At = w.Now, Observe = observe }
        end } } }
    local context = {}
    function context:Checkpoint(phase, fields)
        dofile("lua-tests/fixtures/harness-context.lua").Checkpoint(self, phase, fields)
        if options.FailCheckpoint == phase then w.Active, w.Error = false, "checkpoint-write-failed"; return false end
        w.Checkpoints[#w.Checkpoints + 1] = { Phase = phase, Fields = fields }
        if options.OnCheckpoint then options.OnCheckpoint(phase, w) end
        return true
    end
    function context:Error(code, message) w.Code, w.Error, w.Active = code, message, false end
    function context:Defer(fn) w.Deferred[#w.Deferred + 1] = fn end
    function context:GetDeadlineEpochMs()
        local deadline = options.Deadline or 600000
        return w.Active and w.Now < deadline and deadline or nil
    end
    function w.Step(ms)
        local timer = assert(w.Timer, "Nothing polls: " .. tostring(w.Error))
        w.Timer, w.Now = nil, ms and w.Now + ms or timer.At
        timer.Fn()
    end
    function w.Steps(n) for _ = 1, n do w.Step() end end
    function w.Phase(phase)
        local found
        for _, row in ipairs(w.Checkpoints) do if row.Phase == phase then found = row.Fields end end
        return found
    end
    function w.Leave()
        for id in pairs(w.Dialogs) do w.Dialogs[id] = nil end
        w.DialogState, w.Character = nil, { InDialog = false, ReservedForDialog = false }
    end
    function w.Wake(node)
        w.Dialogs[8], w.DialogState = wake(8, node), { DialogId = 8 }
        w.Character = { InDialog = true, ReservedForDialog = false }
    end
    function w.Refused(name)
        assert(w.Error ~= nil and w.Timer == nil and #w.Ready == 0, "Accepted: " .. name)
    end
    w.Options, w.Context = options, context
    local Intro = dofile(ROOT .. "Server/CreatedAvatarIntro.lua")
    Intro.Wait(context, { RunId = "run-intro", ScenarioId = "example.new-campaign", FastIntro = options.Fast,
        Active = function() return w.Active end }, "Human_" .. HOST, function(result)
            w.Ready[#w.Ready + 1] = result
            if options.ReadyFails then error("the callback failed") end
        end)
    return w
end

test("the crash is skipped, the reserved wake-up waits, its exact answer ends the intro", function()
    local w = world()
    assert(#w.Skips == 1 and w.Skips[1].DialogId == 7 and w.Skips[1].At == 0)
    w.Steps(3)
    assert(#w.Skips == 1 and #w.Stops == 0, "An unchanged crash repeated or stopped the skip")
    w.Dialogs[8], w.DialogState, w.Character = reserved(8), { DialogId = 8 }, { InDialog = false, ReservedForDialog = true }
    w.Step()
    assert(#w.Stops == 1 and w.Stops[1] == 1000 and w.Phase("created-avatar-intro-wakeup-pending").crashStageMs == 1000)
    local checkpoints = #w.Checkpoints
    w.Steps(2)
    assert(#w.Checkpoints == checkpoints and #w.Answers == 0, "A reserved wake-up was answered or flooded the checkpoints")
    w.Wake()
    w.Step()
    assert(#w.Answers == 1 and w.Answers[1].DialogId == 8 and #w.Lines == 0)
    w.Dialogs[8].CurrentNode.UUID = WakeUp.Terminal
    w.Step()
    w.Leave()
    w.Step()
    assert(#w.Ready == 0, "One clear sample ended the wait")
    w.Step()
    local result = w.Ready[1]
    assert(#w.Ready == 1 and w.Timer == nil and w.Error == nil and result.observed and result.answered and result.crashStageMs == 1000
        and result.crashSkips == 1 and result.crashSkipEnd == "stopped" and result.lineRequests == 0 and result.elapsedMs == w.Now)
end)
test("an intro that is already over ends the wait after two samples", function()
    local w = world({ Crash = false })
    assert(#w.Ready == 0)
    w.Step()
    assert(#w.Ready == 1 and w.Ready[1].observed == false and w.Ready[1].answered == false and #w.Skips == 0 and w.Timer == nil)
end)
test("the whole crash may play, and the gap before the wake-up is not the end", function()
    local w = world()
    w.Skips[1].Observe({ Attempts = 0, Reason = "input-unavailable" })
    w.SkipReported = true
    w.Steps(305)
    assert(w.Now == 76250 and #w.Ready == 0)
    w.DialogState = nil
    w.Step()
    w.Dialogs[7] = nil
    w.Steps(4)
    assert(#w.Ready == 0 and #w.Stops == 1, "The gap between both dialogues ended the wait")
    w.Wake(); w.Step()
    w.Dialogs[8].CurrentNode.UUID = WakeUp.Terminal; w.Step()
    w.DialogState = nil
    w.Steps(3)
    assert(#w.Ready == 0, "Leaving the avatar was taken for the end of the dialogue")
    w.Leave(); w.Steps(2)
    assert(#w.Ready == 1 and w.Ready[1].crashSkips == 0 and w.Ready[1].crashSkipEnd == "input-unavailable")
end)
test("the answer waits for the end report of the crash skip", function()
    local w = world({ DelaySkip = true })
    w.Dialogs[7] = nil
    w.Wake(); w.Steps(2)
    assert(#w.Stops == 1 and #w.Answers == 0)
    w.Skips[1].Observe({ Attempts = 97, Reason = "dialog-changed" })
    w.Step()
    assert(#w.Answers == 1)
end)
test("what cannot be read is not the end of a dialogue", function()
    for name, hide in pairs({
        ["in-dialog"] = function(w) w.Character = { InDialog = true, ReservedForDialog = false } end,
        reserved = function(w) w.Character = { InDialog = false, ReservedForDialog = true } end,
        ["no-character"] = function(w) w.Character = nil end,
        ["no-flag"] = function(w) w.Character = { InDialog = false } end,
        ["no-id"] = function(w) w.DialogState = {} end,
        ["no-manager"] = function(w) w.Manager = nil end,
        ["not-running"] = function(w) w.State = "Paused" end,
    }) do
        local w = world({ Crash = false })
        hide(w)
        w.Steps(3)
        assert(#w.Ready == 0 and w.Error == nil, name)
        w.Character, w.DialogState, w.Manager, w.State = { InDialog = false, ReservedForDialog = false }, nil, { Dialogs = w.Dialogs }, "Running"
        w.Step()
        assert(#w.Ready == 0, "The samples were not counted anew: " .. name)
        w.Step()
        assert(#w.Ready == 1, name)
    end
end)
test("another dialogue, another avatar or an unreadable state ends the run", function()
    for name, change in pairs({
        ["foreign-dialogue"] = function(w) w.Dialogs[7].ActiveDialog.UUID = OTHER end,
        ["instance-changed"] = function(w) w.Dialogs[8], w.DialogState = crash(8), { DialogId = 8 } end,
        ["resource-changed"] = function(w) w.Dialogs[7].InitialDialogResourceUUID = OTHER end,
        ["instance-mismatch"] = function(w) w.Dialogs[7].DialogId = 8 end,
        ["no-speakers"] = function(w) w.Dialogs[7].Speakers = nil end,
        ["foreign-speaker"] = function(w) w.Dialogs[7].Speakers = { OTHER } end,
        ["speaker-read"] = function(w) w.SpeakerFails = true end,
        ["manager-read"] = function(w) w.ManagerFails = true end,
        ["fractional-id"] = function(w) w.DialogState = { DialogId = 7.5 } end,
        host = function(w) w.Host = OTHER end,
        profile = function(w) w.Profile = OTHER end,
        player = function(w) w.Player = 0 end,
        gone = function(w) w.Gone = true end,
    }) do
        local w = world()
        change(w)
        w.Step()
        w.Refused(name)
        assert(w.Code == "created-avatar-intro-failed", name)
    end
end)
test("a reserved wake-up must be exact and stay the same one", function()
    for name, change in pairs({
        id = function(w, d) d.DialogId = 9 end, initial = function(_, d) d.InitialDialogResourceUUID = OTHER end,
        resource = function(_, d) d.DialogResourceUUID = OTHER end, foreign = function(_, d) d.Speakers = { OTHER } end,
        extra = function(_, d) d.Speakers = { HOST, OTHER } end, speakers = function(_, d) d.Speakers = nil end,
        partial = function(_, d) d.ActiveDialog = {} end, node = function(_, d) d.CurrentNode.UUID = WakeUp.Greeting end,
        flag = function(_, d) d.UnloadRequested = true end, missing = function(_, d) d.TimelineConfirmed = nil end,
        character = function(w) w.Character = nil end, ["not-reserved"] = function(w) w.Character.ReservedForDialog = false end,
    }) do
        local w = world()
        w.Dialogs[8], w.DialogState, w.Character = reserved(8), { DialogId = 8 }, { InDialog = false, ReservedForDialog = true }
        change(w, w.Dialogs[8])
        w.Step()
        w.Refused(name)
        assert(w.Checkpoints[#w.Checkpoints].Phase == "created-avatar-intro-instance-change", name)
    end
    for name, change in pairs({
        another = function(w) w.Dialogs[9], w.DialogState = reserved(9), { DialogId = 9 } end,
        old = function(w) w.DialogState = { DialogId = 7 } end, lost = function(w) w.DialogState = nil end,
        absent = function(w) w.Dialogs[8] = nil end, manager = function(w) w.Manager = nil end,
        path = function(w) w.Wake(); w.Dialogs[8].ActiveDialog.FileName = "another.lsj" end,
        speaker = function(w) w.Wake(); w.Dialogs[8].Speakers = { HOST, OTHER } end,
    }) do
        local w = world()
        w.Dialogs[8], w.DialogState, w.Character = reserved(8), { DialogId = 8 }, { InDialog = false, ReservedForDialog = true }
        w.Step()
        assert(w.Error == nil)
        change(w)
        w.Step()
        w.Refused(name)
        assert(#w.Answers == 0)
    end
end)
test("the wake-up must follow its path to the end that was seen", function()
    for name, change in pairs({
        alternative = function(w) w.Dialogs[8].CurrentNode.UUID = WakeUp.Alternative end,
        origin = function(w) w.Dialogs[8].CurrentNode.UUID = OTHER end,
        second = function(w) w.Dialogs[9], w.DialogState = wake(9), { DialogId = 9 } end,
        ["no-terminal"] = function(w) w.Leave() end,
        ["no-answer"] = function(w) w.Dialogs[8].CurrentNode.UUID = WakeUp.Terminal; w.Step(); w.Leave() end,
    }) do
        local w = world({ DelayAnswer = name == "no-answer" })
        w.Dialogs[7] = nil
        w.Wake(); w.Step()
        change(w)
        while w.Timer do w.Step() end
        w.Refused(name)
        assert(w.Now <= 120000)
    end
    local w = world()
    w.Dialogs[7] = nil
    w.Wake(); w.Dialogs[8].NodeSelection = { { Node = { UUID = WakeUp.Answer } } }
    w.Step()
    w.Refused("one answer")
end)
test("a replaced dialogue leaves bounded plain values behind", function()
    local w = world()
    local other = crash(8)
    other.ActiveDialog = { UUID = OTHER, FileName = string.rep("x", 900) }
    for _ = 1, 20 do other.Speakers[#other.Speakers + 1] = OTHER end
    w.Dialogs[8], w.DialogState = other, { DialogId = 8 }
    w.Step()
    local fields = w.Phase("created-avatar-intro-instance-change")
    assert(fields.expectedDialogId == 7 and fields.incomingDialogId == 8 and fields.activeResourceUuid == OTHER
        and #fields.activeResourceFile == 512 and fields.speakersInspected == 8 and fields.speakersTruncated
        and fields.actorSpeakerMatches == 1 and fields.previousInstancePresent == true and fields.readErrors == 0)
    w = world()
    w.Dialogs[8], w.DialogState = setmetatable({}, { __index = function() error("unreadable") end }), { DialogId = 8 }
    w.Step()
    fields = w.Phase("created-avatar-intro-instance-change")
    assert(fields.activeResourceUuid == "unavailable" and fields.speakerUuids == "unavailable" and fields.readErrors > 0)
end)
test("the wait has 120 s and never outlives the run", function()
    for _, deadline in ipairs({ 600000, 750 }) do
        local w = world({ Deadline = deadline })
        while w.Timer do w.Step() end
        w.Refused("deadline")
        assert(w.Now == math.min(deadline, 120000) and w.Error:find("created-avatar-intro-timeout", 1, true))
    end
    local late = world({ Crash = false })
    late.Step(120000)
    late.Refused("a late timer")
    late = world({ Crash = false, OnCheckpoint = function(phase, w) if phase == "created-avatar-intro-complete" then w.Now = 120000 end end })
    late.Step()
    late.Refused("a slow last checkpoint")
end)
test("a run that ends stops the wait, and an error of the callback is not lost", function()
    local w = world()
    w.Active = false
    for _, fn in ipairs(w.Deferred) do fn() end
    assert(w.Timer == nil and #w.Ready == 0)
    w = world({ Crash = false, ReadyFails = true })
    w.Step()
    assert(#w.Ready == 1 and w.Code == "created-avatar-intro-failed" and w.Error:find("the callback failed", 1, true) and w.Timer == nil)
end)
test("nothing is asked of the client after a checkpoint or a request that failed", function()
    local w = world({ FailCheckpoint = "created-avatar-intro-observed" })
    assert(#w.Skips == 0 and w.Timer == nil)
    w = world({ FailCheckpoint = "created-avatar-intro-started" })
    assert(#w.Skips == 0 and w.Timer == nil)
    w = world({ SkipFails = true })
    w.Refused("a failed request")
    assert(w.Error:find("intro-skip-transport", 1, true))
end)
test("an unchanged wake-up writes one checkpoint, and a restless one is stopped", function()
    local w = world()
    w.Dialogs[7] = nil
    w.Wake(FIRST); w.Dialogs[8].NodeSelection = {}
    w.Step()
    local checkpoints = #w.Checkpoints
    w.Steps(5)
    assert(#w.Checkpoints == checkpoints)
    for index = 1, 16 do
        w.Dialogs[8].NodeSelection = index % 2 == 0 and {} or wake(8).NodeSelection
        w.Step()
        if w.Error then break end
    end
    w.Refused("restless")
    assert(#w.Answers == 0)
end)

-- The wake-up as measured: first line 13.15 s, greeting until its answer, reply 8.96 s over two nodes,
-- last line 5.86 s. An effective line skip ends the current phase.
local function play(settings)
    local w = world({ Fast = settings.Fast, DelayAnswer = true })
    local instance = wake(8)
    local answers = instance.NodeSelection
    local phases = { { Node = FIRST, Ms = 13150 }, { Node = WakeUp.Greeting }, { Node = REPLY, Ms = 4480 },
        { Node = REPLY_END, Ms = 4480 }, { Node = WakeUp.Terminal, Ms = 5860 } }
    if settings.JumpTerminal then phases[5] = nil end
    local phase, since, reported, answered = 0, 0, 0, false
    local function enter(index)
        phase, since = index, w.Now
        if phases[index] == nil then return w.Leave() end
        instance.CurrentNode.UUID = phases[index].Node
        instance.NodeSelection = phases[index].Node == WakeUp.Greeting and answers or {}
    end
    w.Dialogs[7], w.Dialogs[8], w.DialogState = nil, instance, { DialogId = 8 }
    w.Character = { InDialog = true, ReservedForDialog = false }
    enter(1)
    while w.Timer do
        w.Step()
        local line = w.Lines[reported + 1]
        if line and not settings.Silent then
            reported = reported + 1
            assert(phases[phase].Node == line.Node, "The skip named a line that is not current")
            local executed = settings.Executed ~= false
            if executed and settings.Effective ~= false then
                enter(phases[phase].Node == REPLY and not settings.PerNode and 5 or phase + 1)
            end
            line.Observe({ Executed = executed, Reason = executed and "executed" or "probe-budget" })
        elseif w.Answers[1] and not answered then
            answered = true
            w.Answers[1].Ready()
            enter(3)
        elseif phases[phase] and phases[phase].Ms and w.Now - since >= phases[phase].Ms then
            enter(phase + 1)
        end
    end
    return w
end
for _, case in ipairs({
    { Name = "without the flag", Within = { 28000, 31000 }, Requests = 0, Skips = 0 },
    { Name = "one command per phase", Fast = true, Within = { 0, 5000 }, Requests = 3, Skips = 3 },
    { Name = "one command per node", Fast = true, PerNode = true, Within = { 0, 5000 }, Requests = 4, Skips = 4 },
    -- Two requests per node, RetryMs apart, and the dialogue still plays to its end.
    { Name = "a command without effect", Fast = true, Effective = false, Within = { 28000, 31000 }, Requests = 8, Skips = 8 },
    { Name = "a page that never allowed it", Fast = true, Executed = false, Within = { 28000, 31000 }, Requests = 8, Skips = 0 },
}) do
    test("the lines around the answer, " .. case.Name, function()
        local w = play(case)
        local result = w.Ready[1]
        assert(w.Error == nil and #w.Ready == 1 and #w.Answers == 1, w.Error)
        assert(result.elapsedMs >= case.Within[1] and result.elapsedMs <= case.Within[2], result.elapsedMs)
        assert(#w.Lines == case.Requests and result.lineRequests == case.Requests and result.lineSkips == case.Skips, #w.Lines)
        local previous = {}
        for index, line in ipairs(w.Lines) do
            assert(line.Sequence == index and (not previous[line.Node] or line.At - previous[line.Node] >= Line.RetryMs), "Retried early")
            previous[line.Node] = line.At
        end
    end)
end
test("a skipped last line that nobody saw ends the run at once", function()
    local w = play({ Fast = true, PerNode = true, JumpTerminal = true })
    w.Refused("an unseen end")
    assert(w.Error:find("created-avatar-intro-terminal-unobserved", 1, true) and w.Now < 5000)
end)
test("a line skip without report keeps the answer closed", function()
    local w = play({ Fast = true, Silent = true })
    w.Refused("a silent client")
    assert(#w.Answers == 0 and #w.Lines == 1)
end)
print("Created avatar intro: " .. count .. " tests passed")
