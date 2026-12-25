ModuleUUID = "41d551b8-e0c1-4c12-8a29-1be03b5f9054"
local ROOT = "mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/"
local MOD = ModuleUUID
local Protocol = dofile(ROOT .. "IntroSkipProtocol.lua")
-- The avatar UUID has hex letters, so a native EntityUUID in another case is a different string.
local ACTOR, PROFILE = "1111abcd-2222-4333-8444-5555deadbeef", "22222222-2222-4333-8444-555555555555"
-- Instance ids as BG3 gave them once: crash 2, reserved Wake 26.
local CRASH, WAKE = 2, 26
local tested, failures = 0, {}

local function test(name, run)
    tested = tested + 1
    local ok, failure = xpcall(run, debug.traceback)
    if not ok then failures[#failures + 1] = name .. ": " .. tostring(failure) end
end

local function copy(value)
    local result = {}
    for key, item in pairs(value) do result[key] = item end
    return result
end

-- The client entity carries the replicated DialogState.DialogId. The crash cinematic double follows the
-- files of the game for CRA_Crash:
-- CRA_Crash.lsj has five TagCinematic nodes in a line and one end node, and CRA_Crash.lsx, converted from
-- Timeline/Generated/CRA_Crash.lsf, has one Phase of 76.39 s with PlayCount 1 whose TimelinePhases map sends
-- all five nodes to that phase. A native run measured 77 s. By default the crash is that single phase, so the
-- first effective UISkipDialog ends the whole crash. Segments = 5 is a variant with one segment per node; its
-- even split is a modelling choice, since the source does not time the nodes inside the phase. Only an
-- effective skip received while the avatar is in the crash instance ends the current segment; any other
-- injection is a no-op that the model counts.
local function environment(options)
    options = options or {}
    local env = { Now = 1000, Allowed = true, GameState = "Running", Replies = {}, Timers = {}, Delays = {}, Injections = 0,
        Misdirected = 0, Authorizations = 0, Executions = 0, MisdirectedCommands = 0, CanExecuteCalls = 0, ForeignExecutions = 0,
        Widgets = {} }
    env.Entity = { DialogState = { DialogId = CRASH } }
    local crashMs, segments = options.CrashMs or 77000, options.Segments or 1
    assert(crashMs % segments == 0, "The crash double needs whole segments")
    env.Cinematic = { Remaining = crashMs, Segment = crashMs // segments, Effective = options.Effective == true,
        StartedAt = env.Now, Gap = options.Gap == true }
    local function endCrash(at)
        env.Cinematic.EndedAt = at
        env.Entity.DialogState = not env.Cinematic.Gap and { DialogId = WAKE } or nil
    end
    local channel = {}
    function channel:SetHandler(callback) env.Handler = callback end
    function channel:SendToServer(message) env.Replies[#env.Replies + 1] = copy(message) end
    Ext = {
        Require = function(path) return dofile(ROOT .. path) end,
        Net = { CreateChannel = function(mod, name)
            assert(mod == MOD and name == Protocol.Channel and name ~= "IntroWakeUpHarness")
            return channel
        end },
        -- Native ClockEpoch has second precision.
        Timer = { ClockEpoch = function() return math.floor(env.Now / 1000) end,
            WaitForRealtime = function(delay, callback)
                env.Delays[#env.Delays + 1] = delay
                env.Timers[#env.Timers + 1] = { Delay = delay, Callback = callback }
                return #env.Timers
            end,
            Cancel = function(id) env.Timers[id] = false end },
        Utils = { GetGameState = function() return env.GameState end },
        Entity = { Get = function(actor)
            assert(actor == ACTOR, "The driver read another entity")
            if env.EntityThrows then error("native entity unreadable") end
            return env.Entity
        end }
    }
    -- Ends the current segment when a skip reaches the crash instance; anything else is a misdirected skip.
    local function skipSegment(effective)
        local state = env.Entity and env.Entity.DialogState
        if env.Cinematic.EndedAt or not state or state.DialogId ~= CRASH then return false end
        if effective then
            local segment = env.Cinematic.Segment
            env.Cinematic.Remaining = math.floor((env.Cinematic.Remaining - 1) / segment) * segment
            if env.Cinematic.Remaining <= 0 then endCrash(env.Now) end
        end
        return true
    end
    -- Native visuals expose VisualChild as a 1-based method.
    function env.Node(node)
        node.VisualChild = function(self, index) return self.Children and self.Children[index] end
        return node
    end
    -- The Dialogue page double follows Dialogue.xaml: an ls.UIWidget named Dialogue (Dialogue_c for a controller)
    -- whose gui::DCDialogue DataContext exposes SelectorSkipCommand, bound to UISkipDialog with CommandParameter
    -- CurrentPlayer.PlayerId, and CurrentPlayer.SelectedCharacter.PlayerCharacterProperties.ActiveDialogue.ShowAnswers.
    -- The selected character is the avatar (EntityUUID, IsSelectedCharacter), as the wake runs read it natively.
    -- Spec: Name, Visible, Command, CanExecute (true, false, "throws", "number"), Effective, ExecuteThrows,
    -- ShowAnswers (nil leaves ActiveDialogue unreadable), ContextType (false drops the DataContext), Selected, IsSelected.
    -- An Execute on a page that does not belong to the avatar counts as foreign.
    function env.MakePage(spec)
        local selected = spec.Selected == nil and ACTOR or spec.Selected
        local foreign = spec.ContextType ~= nil or spec.IsSelected == false
            or not (type(selected) == "string" and selected:lower() == ACTOR)
        local command = spec.Command ~= false and {
            CanExecute = function(_, parameter)
                assert(parameter == nil, "SE cannot pass the binding's numeric PlayerId parameter")
                env.CanExecuteCalls = env.CanExecuteCalls + 1
                if spec.CanExecute == "throws" then error("native CanExecute unreadable") end
                if spec.CanExecute == "number" then return 1 end
                return spec.CanExecute ~= false
            end,
            Execute = function(_, parameter)
                assert(parameter == nil, "SE cannot pass the binding's numeric PlayerId parameter")
                env.Executions = env.Executions + 1
                if foreign then env.ForeignExecutions = env.ForeignExecutions + 1 end
                if not skipSegment(spec.Effective == true) then env.MisdirectedCommands = env.MisdirectedCommands + 1 end
                if spec.ExecuteThrows then error("native Execute failed") end
            end
        } or nil
        local dialogue = spec.ShowAnswers ~= nil and { ShowAnswers = spec.ShowAnswers } or nil
        local context = spec.ContextType ~= false and { Type = spec.ContextType or "gui::DCDialogue",
            SelectorSkipCommand = command, CurrentPlayer = { SelectedCharacter = { EntityUUID = selected,
                PlayerCharacterProperties = { IsSelectedCharacter = spec.IsSelected ~= false, ActiveDialogue = dialogue } } } }
            or nil
        return env.Node({ Type = "ls.UIWidget", Name = spec.Name or "Dialogue", IsVisible = spec.Visible ~= false,
            DataContext = context, VisualChildrenCount = 0 })
    end
    -- Spec as MakePage, plus Nested to place the page under the Noesis root instead of the widget list.
    function env.SetPage(spec)
        env.Page, env.Root, env.Widgets = nil, nil, {}
        if not spec then return end
        env.Page = env.MakePage(spec)
        local hud = env.Node({ Type = "ls.UIWidget", Name = "HUD", IsVisible = true, VisualChildrenCount = 0 })
        if spec.Nested then
            env.Widgets = { hud }
            env.Root = env.Node({ Type = "Noesis.Grid", Children = { hud, env.Page }, VisualChildrenCount = 2 })
        else
            env.Widgets = { hud, env.Page }
        end
    end
    local ui = {
        Authorize = function(request)
            env.Authorizations = env.Authorizations + 1
            return env.Allowed and request.runId == env.Request.runId and request.deadlineEpochMs == env.Request.deadlineEpochMs
        end,
        SkipDialogLine = function()
            env.Injections = env.Injections + 1
            if env.InputUnavailable then return false end
            if not skipSegment(env.Cinematic.Effective) then env.Misdirected = env.Misdirected + 1 end
            return true
        end,
        Read = function(object, key)
            if object == nil then return nil end
            if env.OnRead then env.OnRead(object, key) end
            return object[key]
        end,
        TypeName = function(object) return object and object.Type end,
        Widgets = function()
            if env.WidgetsThrow then error("native widgets unreadable") end
            local copy = {}
            for index, widget in ipairs(env.Widgets) do copy[index] = widget end
            return copy
        end,
        Root = function() return env.Root end
    }
    env.SetPage(options.Page)
    env.Request = { version = 1, operation = "start-intro-skip", runId = "run-intro-skip-driver",
        scenarioId = "example.new-campaign", actorUuid = ACTOR, profileUuid = PROFILE, dialogId = CRASH,
        resourceUuid = Protocol.Resource, initialResourceUuid = Protocol.InitialResource,
        deadlineEpochMs = options.Deadline or 121000 }
    dofile(ROOT .. "Client/IntroSkipDriver.lua").Install(ui)
    function env.Start(overrides)
        local request = copy(env.Request)
        for key, value in pairs(overrides or {}) do request[key] = value end
        env.Handler(request)
    end
    function env.Stop(overrides)
        local message = Protocol.Message(env.Request, "stop-intro-skip")
        for key, value in pairs(overrides or {}) do message[key] = value end
        env.Handler(message)
    end
    function env.Advance(delay)
        local cinematic = env.Cinematic
        if not cinematic.EndedAt then
            if cinematic.Remaining <= delay then endCrash(env.Now + cinematic.Remaining)
            else cinematic.Remaining = cinematic.Remaining - delay end
        end
        env.Now = env.Now + delay
    end
    function env.Pending()
        local count = 0
        for _, timer in ipairs(env.Timers) do if timer then count = count + 1 end end
        return count
    end
    function env.Poll()
        for index, timer in ipairs(env.Timers) do
            if timer then
                env.Timers[index] = false
                env.Advance(timer.Delay)
                timer.Callback()
                return true
            end
        end
        return false
    end
    function env.Run(limit)
        local count = 0
        while env.Poll() do
            count = count + 1
            assert(count <= (limit or 1000), "The client skip exceeded its timer budget")
        end
        return count
    end
    function env.Last() return env.Replies[#env.Replies] end
    -- Checks the expected page diagnostics first, then that the server protocol accepts the whole report.
    function env.Diagnosed(reply, expected)
        for key, value in pairs(expected or {}) do
            assert(reply[key] == value, "Expected " .. key .. " " .. tostring(value) .. ", got " .. tostring(reply[key]))
        end
        assert(type(Protocol.ValidDiagnostics) == "function" and Protocol.ValidDiagnostics(reply),
            "The end report broke its page diagnostics")
        return reply
    end
    function env.Ended(reason, attempts)
        local reply = env.Last()
        assert(reply and reply.operation == "intro-skip-report" and reply.status == "ended",
            "The skip did not end with a report: " .. tostring(reply and reply.status))
        assert(reply.reason == reason, "Expected end reason " .. reason .. ", got " .. tostring(reply.reason))
        if attempts then assert(reply.attempts == attempts, "Expected " .. attempts .. " attempts, got " .. tostring(reply.attempts)) end
        assert(Protocol.Same(reply, env.Request), "The report lost the request identity")
        assert(Protocol.ValidDiagnostics(reply), "The end report broke its page diagnostics")
        assert(env.Pending() == 0, "An ended skip retained a producer")
        assert(env.ForeignExecutions == 0, "A command ran on a page that does not belong to the avatar")
        return reply
    end
    return env
end

test("an effective skip ends the single-phase crash at the first attempt and stops at the Wake instance", function()
    local env = environment({ Effective = true })
    env.Start()
    assert(#env.Replies >= 1 and env.Replies[1].status == "started" and env.Replies[1].attempts == 0
        and env.Replies[1].matched == false and env.Replies[1].waits == 0
        and Protocol.Same(env.Replies[1], env.Request), "The client did not acknowledge the accepted skip")
    assert(env.Injections == 1, "The first attempt was not immediate")
    assert(env.Cinematic.EndedAt == env.Cinematic.StartedAt, "The first effective skip did not end the single phase")
    env.Run()
    local reply = env.Ended("dialog-changed", 1)
    assert(env.Injections == 1 and env.Misdirected == 0, "A line skip reached something other than the crash instance")
    assert(reply.matched == true and reply.waits == 0, "The end report lost its match evidence")
    assert(reply.attempts == env.Injections and #env.Replies == 2)
    assert(#env.Delays == 1 and env.Delays[1] == Protocol.IntervalMs and env.Now - 1000 == Protocol.IntervalMs,
        "The Wake instance was not seen at the next attempt")
end)

test("the five node variant ends the crash after one effective attempt per node", function()
    local env = environment({ Effective = true, Segments = 5 })
    env.Start(); env.Run()
    env.Ended("dialog-changed", 5)
    assert(env.Injections == 5 and env.Misdirected == 0, "A node skip reached something other than the crash instance")
    assert(env.Cinematic.EndedAt - env.Cinematic.StartedAt == 4 * Protocol.IntervalMs, "The fifth attempt did not end the crash")
end)

test("a skip without native effect lets the full cinematic play and ends at the Wake instance", function()
    local env = environment({ Effective = false })
    env.Start(); env.Run()
    local reply = env.Ended("dialog-changed", 97)
    assert(env.Cinematic.EndedAt - env.Cinematic.StartedAt == 77000 and env.Misdirected == 0)
    assert(reply.matched == true and reply.waits == 0)
    assert(97 <= Protocol.MaxAttempts, "The attempt budget does not cover the measured crash")
    assert(#env.Delays == 97, "Each attempt must schedule exactly one successor")
    for _, delay in ipairs(env.Delays) do
        assert(delay == Protocol.IntervalMs and delay >= 700 and delay <= 1000, "Skip cadence escaped 700 to 1000 ms")
    end
end)

test("the Wake instance never receives a line skip, even with a gap after the crash", function()
    for _, gap in ipairs({ false, true }) do
        local env = environment({ Effective = true, Gap = gap })
        env.Start(); env.Run()
        env.Ended("dialog-changed", 1)
        local injections = env.Injections
        env.Entity.DialogState = { DialogId = CRASH }
        env.Start(); env.Run()
        assert(env.Injections == injections and env.Misdirected == 0, "A finished run accepted a second skip")
    end
end)

test("replication lag before the first match waits without input", function()
    local env = environment({ Effective = true })
    env.Entity.DialogState = nil
    env.Start()
    for _ = 1, 3 do env.Poll() end
    assert(env.Injections == 0 and env.Last().status == "started", "Input was sent before the client saw the crash instance")
    env.Entity.DialogState = { DialogId = CRASH }
    env.Run()
    local reply = env.Ended("dialog-changed", 1)
    assert(env.Injections == 1 and env.Misdirected == 0)
    assert(reply.matched == true and reply.waits == 4, "The report lost the waits before the match")
    local never = environment()
    never.Entity = nil
    never.Start(); never.Run()
    local unseen = never.Ended("dialog-not-observed", 0)
    assert(never.Injections == 0 and never.Now - 1000 <= 8000, "An unseen crash instance kept the skip waiting")
    assert(unseen.matched == false and unseen.waits == Protocol.MatchWaitLimit + 1 and Protocol.ValidWaits(unseen.waits),
        "The unseen crash report lost its waits or left the protocol bound")
end)

test("replication lag that ends in the Wake instance reports a change without a match", function()
    local env = environment({ Effective = true })
    env.Entity.DialogState = nil
    env.Start(); env.Poll(); env.Poll()
    env.Entity.DialogState = { DialogId = WAKE }
    env.Poll()
    local reply = env.Ended("dialog-changed", 0)
    assert(reply.matched == false and reply.waits == 3 and env.Injections == 0,
        "A lagged crash ending in Wake was not distinguishable from a foreign instance at receipt")
end)

test("a foreign dialog id ends the skip without input", function()
    for _, id in ipairs({ WAKE, 99, CRASH + 1 }) do
        local env = environment()
        env.Entity.DialogState = { DialogId = id }
        env.Start()
        local reply = env.Ended("dialog-changed", 0)
        assert(env.Injections == 0, "A foreign dialog instance received a line skip")
        assert(reply.matched == false and reply.waits == 0, "A foreign instance at receipt reported a match or waits")
    end
end)

test("a state other than Running pauses input without ending the skip", function()
    local env = environment({ Effective = true })
    env.GameState = "Paused"
    env.Start()
    for _ = 1, 4 do env.Poll() end
    assert(env.Injections == 0 and env.Pending() == 1, "A paused client injected or stopped")
    env.GameState = "Running"
    env.Run()
    env.Ended("dialog-changed", 1)
end)

test("a crash that ends before the client is Running reports a match without attempts", function()
    local env = environment({ Effective = true, CrashMs = 4000 })
    env.GameState = "Paused"
    env.Start(); env.Run()
    local reply = env.Ended("dialog-changed", 0)
    assert(reply.matched == true and reply.waits == 0 and env.Injections == 0,
        "A never Running client was not distinguishable from a foreign instance at receipt")
end)

test("the attempt budget bounds a crash that never ends", function()
    local env = environment({ CrashMs = 1000000, Deadline = 1000000 })
    env.Start(); env.Run()
    env.Ended("attempt-budget", Protocol.MaxAttempts)
    assert(env.Injections == Protocol.MaxAttempts)
end)

test("the intro deadline ends the skip", function()
    local env = environment({ Deadline = 6000 })
    env.Start(); env.Run()
    local reply = env.Ended("deadline")
    assert(reply.attempts == env.Injections and env.Injections == 7, "Input crossed the exclusive deadline second")
    local expired = environment({ Deadline = 1000 })
    expired.Start()
    assert(expired.Injections == 0, "An expired request injected input")
end)

test("an explicit stop ends at once; foreign stops are ignored", function()
    local env = environment()
    env.Start(); env.Poll(); env.Poll()
    for _, wrong in ipairs({ { runId = "run-other" }, { scenarioId = "other" }, { dialogId = WAKE }, { actorUuid = PROFILE },
        { profileUuid = ACTOR }, { deadlineEpochMs = 121001 }, { operation = "start-intro-skip" }, { version = 2 } }) do
        env.Stop(wrong)
    end
    assert(env.Last().status == "started" and env.Pending() == 1, "A foreign stop ended the skip")
    env.Stop()
    env.Ended("stopped", 3)
    local count = #env.Replies
    env.Stop(); env.Run()
    assert(#env.Replies == count and env.Injections == 3, "A late stop or timer produced more input or reports")
end)

test("unavailable input ends the skip without failing it", function()
    local env = environment()
    env.InputUnavailable = true
    env.Start()
    env.Ended("input-unavailable", 0)
end)

test("lost authorization ends the skip", function()
    local env = environment()
    env.Start(); env.Poll()
    env.Allowed = false
    env.Run()
    env.Ended("not-authorized", 2)
end)

test("an unauthorized start fails clearly without input", function()
    local env = environment()
    env.Allowed = false
    env.Start()
    assert(#env.Replies == 1 and env.Replies[1].status == "failed"
        and env.Replies[1].errorCode == "intro-skip-not-authorized" and env.Injections == 0 and env.Pending() == 0)
end)

test("malformed, duplicate and concurrent starts are ignored", function()
    local env = environment()
    for _, wrong in ipairs({ { dialogId = "2" }, { dialogId = -1 }, { dialogId = 2.5 }, { actorUuid = "actor" },
        { resourceUuid = PROFILE }, { initialResourceUuid = PROFILE }, { deadlineEpochMs = 1.5 }, { runId = "../run" },
        { version = 2 }, { operation = "skip" } }) do
        env.Start(wrong)
    end
    env.Handler(nil); env.Handler("start")
    assert(#env.Replies == 0 and env.Injections == 0, "A malformed request started a skip")
    env.Start(); env.Start(); env.Start({ runId = "run-intro-skip-other" })
    assert(#env.Replies == 1 and env.Injections == 1, "A concurrent start replaced the active skip")
end)

test("a native read failure fails closed and stops input", function()
    local env = environment()
    env.Start(); env.Poll()
    env.EntityThrows = true
    env.Poll()
    local reply = env.Last()
    assert(reply.status == "failed" and reply.errorCode:find("native entity unreadable", 1, true)
        and #reply.errorCode <= 512 and env.Pending() == 0 and env.Injections == 2)
end)

-- Dialogue page: SelectorSkipCommand with no parameter, falling back to UISkipDialog.
test("without a Dialogue page each attempt falls back to the line input and says so", function()
    local env = environment({ Effective = true })
    env.Start(); env.Run()
    local reply = env.Ended("dialog-changed", 1)
    env.Diagnosed(reply, { probes = 1, commandSkips = 0, inputSkips = 1, answerHolds = 0, pageFound = 0, pageVisible = 0,
        commandFound = 0, canExecuteTrue = 0, canExecuteFalse = 0, answersReadable = 0, commandErrors = 0, probeErrors = 0,
        observationCount = 1, observation1 = "1:absent,none,none,none,input" })
    assert(reply.observation2 == nil and env.Executions == 0 and env.Injections == 1)
end)

test("an executable SelectorSkipCommand replaces the line input and ends the single-phase crash", function()
    local env = environment({ Page = { Effective = true, ShowAnswers = false } })
    env.Start()
    assert(env.Executions == 1 and env.Injections == 0, "The first attempt did not execute the page command instead of the input")
    assert(env.Cinematic.EndedAt == env.Cinematic.StartedAt, "The executed command did not end the single phase")
    env.Run()
    local reply = env.Ended("dialog-changed", 1)
    env.Diagnosed(reply, { probes = 1, commandSkips = 1, inputSkips = 0, answerHolds = 0, pageFound = 1, pageVisible = 1,
        commandFound = 1, canExecuteTrue = 1, canExecuteFalse = 0, answersReadable = 1, commandErrors = 0, probeErrors = 0,
        observationCount = 1, observation1 = "1:visible,present,true,false,command" })
    assert(env.Executions == 1 and env.MisdirectedCommands == 0 and env.Misdirected == 0)
end)

test("the five node variant ends the crash after one executed command per node", function()
    local env = environment({ Segments = 5, Page = { Effective = true, ShowAnswers = false } })
    env.Start(); env.Run()
    local reply = env.Ended("dialog-changed", 5)
    assert(env.Executions == 5 and env.Injections == 0 and env.MisdirectedCommands == 0)
    assert(env.Cinematic.EndedAt - env.Cinematic.StartedAt == 4 * Protocol.IntervalMs, "The fifth command did not end the crash")
    env.Diagnosed(reply, { probes = 5, commandSkips = 5, canExecuteTrue = 5, observationCount = 1 })
end)

test("a command without native effect runs only inside the crash instance while the crash plays in full", function()
    local env = environment({ Page = { Effective = false, ShowAnswers = false } })
    env.Start(); env.Run()
    local reply = env.Ended("dialog-changed", 97)
    assert(env.Executions == 97 and env.Injections == 0 and env.MisdirectedCommands == 0,
        "A command without effect left the crash instance or fell back to input")
    assert(env.Cinematic.EndedAt - env.Cinematic.StartedAt == 77000)
    env.Diagnosed(reply, { probes = 97, commandSkips = 97, inputSkips = 0, canExecuteTrue = 97, observationCount = 1 })
end)

test("a missing page or command, CanExecute false or an unreadable CanExecute falls back to the line input", function()
    for _, case in ipairs({
        { Page = { Name = "DialogueHistory", ShowAnswers = false }, Observation = "1:absent,none,none,none,input",
            Found = 0, Command = 0, False = 0, Readable = 0, Calls = 0 },
        { Page = { Command = false, ShowAnswers = false }, Observation = "1:visible,absent,none,false,input",
            Found = 1, Command = 0, False = 0, Readable = 1, Calls = 0 },
        { Page = { CanExecute = false, ShowAnswers = false }, Observation = "1:visible,present,false,false,input",
            Found = 1, Command = 1, False = 1, Readable = 1, Calls = 1 },
        { Page = { CanExecute = "throws", ShowAnswers = false }, Observation = "1:visible,present,unreadable,false,input",
            Found = 1, Command = 1, False = 0, Readable = 1, Calls = 1 },
        { Page = { CanExecute = "number", ShowAnswers = false }, Observation = "1:visible,present,unreadable,false,input",
            Found = 1, Command = 1, False = 0, Readable = 1, Calls = 1 } }) do
        local env = environment({ Effective = true, Page = case.Page })
        env.Start(); env.Run()
        local reply = env.Ended("dialog-changed", 1)
        assert(env.Executions == 0 and env.Injections == 1 and env.CanExecuteCalls == case.Calls,
            "The input fallback did not replace the command: " .. case.Observation)
        env.Diagnosed(reply, { probes = 1, commandSkips = 0, inputSkips = 1, pageFound = case.Found, commandFound = case.Command,
            canExecuteTrue = 0, canExecuteFalse = case.False, answersReadable = case.Readable, observation1 = case.Observation })
    end
end)

test("a hidden, nested or controller page and unreadable answers keep the command path", function()
    for _, case in ipairs({
        { Page = { Visible = false, ShowAnswers = false, Effective = true }, Observation = "1:hidden,present,true,false,command",
            Visible = 0, Readable = 1 },
        { Page = { Nested = true, ShowAnswers = false, Effective = true }, Observation = "1:visible,present,true,false,command",
            Visible = 1, Readable = 1 },
        { Page = { Name = "Dialogue_c", ShowAnswers = false, Effective = true },
            Observation = "1:visible,present,true,false,command", Visible = 1, Readable = 1 },
        { Page = { Effective = true }, Observation = "1:visible,present,true,unreadable,command", Visible = 1, Readable = 0 } }) do
        local env = environment({ Page = case.Page })
        env.Start(); env.Run()
        local reply = env.Ended("dialog-changed", 1)
        assert(env.Executions == 1 and env.Injections == 0 and env.MisdirectedCommands == 0,
            "The page command was not executed: " .. case.Observation)
        env.Diagnosed(reply, { commandSkips = 1, pageFound = 1, pageVisible = case.Visible, answersReadable = case.Readable,
            observation1 = case.Observation })
    end
end)

test("answers on screen hold both paths, and holds spend the attempt budget", function()
    local env = environment({ Effective = true, Page = { ShowAnswers = true, Effective = true } })
    env.Start()
    for _ = 1, 3 do env.Poll() end
    assert(env.Executions == 0 and env.Injections == 0 and env.Pending() == 1, "A shown answer received a skip")
    env.Stop()
    local reply = env.Ended("stopped", 0)
    env.Diagnosed(reply, { probes = 4, answerHolds = 4, commandSkips = 0, inputSkips = 0, answersReadable = 4,
        canExecuteTrue = 4, observationCount = 1, observation1 = "1:visible,present,true,true,hold" })
    local held = environment({ CrashMs = 1000000, Deadline = 1000000, Page = { ShowAnswers = true } })
    held.Start(); held.Run()
    local budget = held.Ended("attempt-budget", 0)
    assert(held.Executions == 0 and held.Injections == 0)
    held.Diagnosed(budget, { probes = Protocol.MaxAttempts, answerHolds = Protocol.MaxAttempts })
end)

test("an Execute that raises falls back to the line input only while the crash instance remains", function()
    local env = environment({ Effective = true, Page = { ShowAnswers = false, ExecuteThrows = true } })
    env.Start(); env.Run()
    local reply = env.Ended("dialog-changed", 1)
    assert(env.Executions == 1 and env.Injections == 1 and env.Misdirected == 0, "A raised Execute did not fall back once")
    env.Diagnosed(reply, { probes = 1, commandErrors = 1, commandSkips = 0, inputSkips = 1, canExecuteTrue = 1,
        observation1 = "1:visible,present,true,false,command-error" })
    local ended = environment({ Page = { ShowAnswers = false, ExecuteThrows = true, Effective = true } })
    ended.Start(); ended.Run()
    local after = ended.Ended("dialog-changed", 0)
    assert(ended.Executions == 1 and ended.Injections == 0, "Input followed a raised Execute that had left the crash")
    ended.Diagnosed(after, { probes = 1, commandErrors = 1, inputSkips = 0, observation1 = "1:visible,present,true,false,command-error" })
end)

test("a page read error is an observation, not a client failure", function()
    local env = environment({ Effective = true, Page = { ShowAnswers = false, Effective = true } })
    env.WidgetsThrow = true
    env.Start(); env.Run()
    local reply = env.Ended("dialog-changed", 1)
    assert(env.Executions == 0 and env.Injections == 1)
    env.Diagnosed(reply, { probes = 1, probeErrors = 1, pageFound = 0, inputSkips = 1, observation1 = "1:error,none,none,none,input" })
end)

test("the page search is bounded and records the bound", function()
    local env = environment({ Effective = true, Page = { ShowAnswers = false, Effective = true } })
    local page, children = env.Page, {}
    assert(type(Protocol.PageSearchLimit) == "number", "The protocol lacks the page search bound")
    for index = 1, Protocol.PageSearchLimit + 8 do children[index] = env.Node({ Type = "Noesis.Border", VisualChildrenCount = 0 }) end
    children[#children] = page
    env.Widgets, env.Root = {}, env.Node({ Type = "Noesis.Grid", Children = children, VisualChildrenCount = #children })
    local reads = 0
    env.OnRead = function() reads = reads + 1 end
    env.Start()
    assert(env.Executions == 0 and env.Injections == 1, "A page beyond the search bound was used")
    assert(reads <= 3 * Protocol.PageSearchLimit, "The page search exceeded its bound: " .. reads .. " reads")
    env.Run()
    env.Diagnosed(env.Ended("dialog-changed", 1), { pageFound = 0, observation1 = "1:limit,none,none,none,input" })
end)

test("no command ever runs outside the crash instance", function()
    local wake = environment({ Page = { ShowAnswers = false, Effective = true } })
    wake.Entity.DialogState = { DialogId = WAKE }
    wake.Start()
    wake.Ended("dialog-changed", 0)
    assert(wake.Executions == 0 and wake.CanExecuteCalls == 0 and wake.Injections == 0, "The Wake instance was probed or skipped")
    for _, gap in ipairs({ false, true }) do
        local env = environment({ Gap = gap, Page = { ShowAnswers = false, Effective = true } })
        env.Start(); env.Run()
        env.Ended("dialog-changed", 1)
        env.Entity.DialogState = { DialogId = CRASH }
        env.Start(); env.Run()
        assert(env.Executions == 1 and env.MisdirectedCommands == 0, "A command followed the end of the crash")
    end
    -- The probe that read the page and then saw another instance is reported, not lost.
    local changing = environment({ Effective = true, Page = { ShowAnswers = false, Effective = true } })
    changing.OnRead = function(_, key) if key == "ShowAnswers" then changing.Entity.DialogState = { DialogId = WAKE } end end
    changing.Start()
    local changed = changing.Ended("dialog-changed", 0)
    assert(changing.Executions == 0 and changing.Injections == 0 and changing.CanExecuteCalls == 1,
        "A skip reached the instance that replaced the crash during the read")
    changing.Diagnosed(changed, { probes = 1, pageFound = 1, pageVisible = 1, commandFound = 1, canExecuteTrue = 1,
        answersReadable = 1, commandSkips = 0, inputSkips = 0, observationCount = 1,
        observation1 = "1:visible,present,true,false,changed" })
    local stopped = environment({ Page = { ShowAnswers = false } })
    stopped.Start(); stopped.Poll(); stopped.Stop(); stopped.Run()
    assert(stopped.Executions == 2 and stopped.Ended("stopped", 2), "A command ran after the stop")
    local late = environment({ Deadline = 6000, Page = { ShowAnswers = false } })
    late.Start(); late.Run()
    assert(late.Executions == 7 and late.Ended("deadline", 7), "A command crossed the exclusive deadline second")
    local paused = environment({ Page = { ShowAnswers = false } })
    paused.GameState = "Paused"
    paused.Start(); for _ = 1, 3 do paused.Poll() end
    assert(paused.Executions == 0 and paused.CanExecuteCalls == 0, "A paused client read or ran the command")
end)

test("the report keeps the first four distinct observations with their probe index", function()
    local env = environment({ CrashMs = 1000000, Deadline = 1000000 })
    env.Start()
    for _, spec in ipairs({ { CanExecute = false, ShowAnswers = false }, { CanExecute = false, ShowAnswers = false },
        { CanExecute = "throws", ShowAnswers = false }, { Command = false, ShowAnswers = false }, { ShowAnswers = false } }) do
        env.SetPage(spec); env.Poll()
    end
    env.Stop()
    local reply = env.Ended("stopped", 6)
    env.Diagnosed(reply, { probes = 6, observationCount = 5, commandSkips = 1, inputSkips = 5,
        observation1 = "1:absent,none,none,none,input", observation2 = "2:visible,present,false,false,input",
        observation3 = "4:visible,present,unreadable,false,input", observation4 = "5:visible,absent,none,false,input" })
    assert(reply.observation5 == nil, "The report exceeded its observation bound")
end)

test("unavailable input still reports the probe that needed it", function()
    local env = environment()
    env.InputUnavailable = true
    env.Start()
    env.Diagnosed(env.Ended("input-unavailable", 0), { probes = 1, inputSkips = 0, observationCount = 1,
        observation1 = "1:absent,none,none,none,input" })
end)

test("the page search takes a visible Dialogue page over a hidden one and only an ls.UIWidget", function()
    local env = environment({ Page = { ShowAnswers = false } })
    local decoy = env.Node({ Type = "Noesis.Grid", Name = "Dialogue", IsVisible = true, VisualChildrenCount = 0 })
    env.Widgets = { decoy, env.MakePage({ Visible = false, CanExecute = false, ShowAnswers = false }),
        env.MakePage({ ShowAnswers = false, Effective = true }) }
    env.Start(); env.Run()
    local reply = env.Ended("dialog-changed", 1)
    assert(env.Executions == 1 and env.Injections == 0 and env.MisdirectedCommands == 0,
        "The visible Dialogue page did not decide the attempt")
    env.Diagnosed(reply, { probes = 1, commandSkips = 1, pageVisible = 1, canExecuteFalse = 0, observationCount = 1,
        observation1 = "1:visible,present,true,false,command" })
end)

test("a page that is not the avatar's DCDialogue never runs the command", function()
    for _, case in ipairs({
        { Page = { Selected = PROFILE }, Observation = "1:visible,foreign,none,false,input" },
        { Page = { Selected = 0 }, Observation = "1:visible,foreign,none,false,input" },
        { Page = { IsSelected = false }, Observation = "1:visible,foreign,none,false,input" },
        { Page = { ContextType = "gui::DCHotBar" }, Observation = "1:visible,mistyped,none,false,input" },
        { Page = { ContextType = false }, Observation = "1:visible,mistyped,none,unreadable,input" } }) do
        case.Page.ShowAnswers, case.Page.Effective = false, true
        local env = environment({ Effective = true, Page = case.Page })
        env.Start(); env.Run()
        local reply = env.Ended("dialog-changed", 1)
        assert(env.Executions == 0 and env.CanExecuteCalls == 0 and env.Injections == 1 and env.Misdirected == 0,
            "The command of a page that is not the avatar's was queried or run: " .. case.Observation)
        env.Diagnosed(reply, { probes = 1, pageFound = 1, commandFound = 0, canExecuteTrue = 0, commandSkips = 0,
            inputSkips = 1, observationCount = 1, observation1 = case.Observation })
    end
    -- Shown answers on such a page still hold the input.
    local held = environment({ Effective = true, Page = { Selected = PROFILE, ShowAnswers = true, Effective = true } })
    held.Start(); held.Poll(); held.Stop()
    held.Diagnosed(held.Ended("stopped", 0), { probes = 2, answerHolds = 2, observation1 = "1:visible,foreign,none,true,hold" })
    assert(held.Executions == 0 and held.Injections == 0, "A page with shown answers received a skip")
    -- The avatar's own UUID in another case is still the avatar.
    assert(ACTOR:upper() ~= ACTOR)
    local upper = environment({ Page = { Selected = ACTOR:upper(), ShowAnswers = false, Effective = true } })
    upper.Start(); upper.Run()
    upper.Diagnosed(upper.Ended("dialog-changed", 1), { commandSkips = 1, observation1 = "1:visible,present,true,false,command" })
end)

local function describe(reply)
    local keys = {}
    for key in pairs(reply) do keys[#keys + 1] = key end
    table.sort(keys)
    for index, key in ipairs(keys) do keys[index] = key .. "=" .. tostring(reply[key]) end
    return table.concat(keys, " ")
end

-- Random page sequences through the real driver. Every end report must pass ValidDiagnostics and account for each
-- Execute and injection. The seed is fixed, so a failure names a reproducible run.
test("seeded random page sequences end with a report that accounts for every probe", function()
    math.randomseed(20261002)
    local function chance(p) return math.random() < p end
    local function pick(list) return list[math.random(#list)] end
    local function spec(effective)
        local value = { Name = pick({ "Dialogue", "Dialogue", "Dialogue_c", "DialogueHistory" }), Visible = chance(0.8),
            Nested = chance(0.2), Command = chance(0.9), CanExecute = pick({ true, true, false, "throws", "number" }),
            Effective = effective and chance(0.3), ExecuteThrows = chance(0.1), IsSelected = chance(0.9) }
        local answers, selected, context = math.random(5), math.random(20), math.random(20)
        if answers <= 3 then value.ShowAnswers = false elseif answers == 4 then value.ShowAnswers = true end
        if selected == 1 then value.Selected = ACTOR:upper() elseif selected <= 3 then value.Selected = PROFILE
        elseif selected == 4 then value.Selected = 0 end
        if context <= 2 then value.ContextType = "gui::DCHotBar" elseif context == 3 then value.ContextType = false end
        return value
    end
    local reasons, slots = {}, { {}, {}, {}, {}, {} }
    for run = 1, 2000 do
        local rate, effective = pick({ 0, 0.003, 0.03 }), chance(0.5)
        local env = environment({ CrashMs = pick({ 4000, 77000, 1000000 }), Deadline = pick({ 6000, 60000, 1000000 }),
            Segments = pick({ 1, 5 }), Effective = effective and chance(0.5), Page = chance(0.8) and spec(effective) or nil })
        local start = math.random(20)
        if start <= 2 then env.Entity.DialogState = nil elseif start == 3 then env.Entity.DialogState = { DialogId = WAKE } end
        env.Start()
        local polls = 0
        while env.Pending() > 0 do
            polls = polls + 1
            assert(polls <= 1000, "Run " .. run .. " did not end")
            if chance(0.2) then env.SetPage(chance(0.85) and spec(effective) or nil) end
            env.GameState = chance(0.05) and "Paused" or "Running"
            env.WidgetsThrow, env.InputUnavailable, env.OnRead = chance(0.03), chance(rate), nil
            if chance(rate) then env.Allowed = false end
            if env.Entity.DialogState == nil and not env.Cinematic.EndedAt and chance(0.3) then
                env.Entity.DialogState = { DialogId = CRASH }
            end
            if chance(rate * 2) then
                local flip = pick({ "Name", "IsVisible", "DataContext", "EntityUUID", "SelectorSkipCommand", "ShowAnswers" })
                env.OnRead = function(_, key) if key == flip then env.Entity.DialogState = { DialogId = WAKE } end end
            end
            if chance(rate) then env.Stop() else env.Poll() end
        end
        local reply, label = env.Last(), "Run " .. run .. ": "
        assert(reply.status == "ended", label .. "the skip did not end: " .. tostring(reply.errorCode))
        assert(Protocol.ValidDiagnostics(reply), label .. "the driver's report failed ValidDiagnostics: " .. describe(reply))
        assert(env.ForeignExecutions == 0 and env.Misdirected == 0 and env.MisdirectedCommands == 0,
            label .. "an action left the avatar's crash page")
        assert(env.Executions == reply.commandSkips + reply.commandErrors, label .. "an Execute is missing from the report")
        assert(env.Injections == reply.inputSkips + (reply.reason == "input-unavailable" and 1 or 0),
            label .. "an injection is missing from the report")
        reasons[reply.reason] = true
        for index = 1, Protocol.ObservationLimit do
            local observation = reply["observation" .. index]
            if observation then
                for slot, value in ipairs({ observation:match("^%d+:(%a+),(%a+),(%a+),(%a+),([%a%-]+)$") }) do
                    slots[slot][value] = true
                end
            end
        end
    end
    for reason in pairs(Protocol.Reasons) do assert(reasons[reason], "No random run ended with " .. reason) end
    for slot, values in ipairs({ { "visible", "hidden", "absent", "error" }, { "present", "absent", "none", "foreign", "mistyped" },
        { "true", "false", "unreadable", "none" }, { "true", "false", "unreadable", "none" },
        { "command", "input", "hold", "command-error", "changed" } }) do
        for _, value in ipairs(values) do assert(slots[slot][value], "No random run observed " .. value .. " in slot " .. slot) end
    end
end)

if #failures > 0 then error(table.concat(failures, "\n\n"), 0) end
print("BG3 intro cinematic skip client driver tests passed (" .. tested .. " cases)")
