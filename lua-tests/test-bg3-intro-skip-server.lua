ModuleUUID = "41d551b8-e0c1-4c12-8a29-1be03b5f9054"
local ROOT = "mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/"
local MOD = "41d551b8-e0c1-4c12-8a29-1be03b5f9054"
local Protocol = dofile(ROOT .. "IntroSkipProtocol.lua")
local WakeUp = dofile(ROOT .. "IntroWakeUpProtocol.lua")
local ACTOR = "11111111-2222-4333-8444-555555555555"
local PROFILE = "66666666-7777-4888-8999-aaaaaaaaaaaa"
local OTHER = "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff"
local USER = 65537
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

-- Page diagnostics consistent with a hand-built end report: every probe found no Dialogue page and fell
-- back to the line input. Every probe spends the attempt budget, so input-unavailable adds the probe that needed it.
local function diagnostics(reply)
    local attempts = Protocol.ValidAttempts(reply.attempts) and reply.attempts or 0
    local probes = attempts + (reply.reason == "input-unavailable" and 1 or 0)
    return { probes = probes, commandSkips = 0, inputSkips = attempts, answerHolds = 0, pageFound = 0, pageVisible = 0,
        commandFound = 0, canExecuteTrue = 0, canExecuteFalse = 0, answersReadable = 0, commandErrors = 0, probeErrors = 0,
        observationCount = probes > 0 and 1 or 0, observation1 = probes > 0 and "1:absent,none,none,none,input" or nil }
end

local function crashInstance()
    return { DialogId = CRASH, ActiveDialog = { UUID = Protocol.Resource },
        InitialDialogResourceUUID = Protocol.InitialResource }
end

-- Shared native doubles: host, user profile, the avatar's DialogState and the dialog manager.
local function nativeDoubles(state)
    Mods = { BG3InGameHarness = { EntityIdentity = { Equals = function(left, right)
        return type(left) == "string" and type(right) == "string" and left:lower() == right:lower()
    end } } }
    Osi = { GetHostCharacter = function() return state.host end,
        IsPlayer = function(actor) assert(actor == ACTOR); return state.player end,
        IsControlled = function(actor) assert(actor == ACTOR); return state.controlled end,
        GetReservedUserID = function(actor) assert(actor == ACTOR); return state.user end,
        GetUserProfileID = function(user) assert(user == state.user); return state.profile end }
end

local function timers(state)
    return {
        ClockEpoch = function() return math.floor(state.now / 1000) end,
        WaitForRealtime = function(delay, callback)
            state.timers[#state.timers + 1] = { Due = state.now + delay, Delay = delay, Callback = callback }
            return #state.timers
        end,
        Cancel = function(id) state.timers[id] = false end
    }
end

-- Run every timer due up to the target time, in due order.
local function advance(state, ms, before)
    local target = state.now + ms
    while true do
        local index, selected
        for candidate, timer in ipairs(state.timers) do
            if timer and timer.Due <= target and (not selected or timer.Due < selected.Due) then index, selected = candidate, timer end
        end
        if not selected then break end
        state.timers[index] = false
        if before then before(selected.Due - state.now) end
        state.now = selected.Due
        selected.Callback()
    end
    if before then before(target - state.now) end
    state.now = target
end

local function environment()
    local state = { now = 1000, active = true, host = ACTOR, profile = PROFILE, user = USER, player = 1, controlled = 1,
        sent = {}, checkpoints = {}, defers = {}, errors = {}, observed = {}, timers = {} }
    state.entity = { DialogState = { DialogId = CRASH } }
    state.instance = crashInstance()
    state.manager = { Dialogs = { [CRASH] = state.instance } }
    local channel = {}
    function channel:SetHandler(handler) state.handler = handler end
    function channel:SendToClient(message, user)
        if state.sendFails then error("intro-skip-network-unavailable") end
        state.sent[#state.sent + 1] = { message = copy(message), user = user }
    end
    Ext = {
        Require = function(path) assert(path == "IntroSkipProtocol.lua"); return Protocol end,
        Timer = timers(state),
        Net = { CreateChannel = function(mod, name)
            assert(mod == MOD and name == Protocol.Channel and name ~= "IntroWakeUpHarness")
            return channel
        end },
        Entity = { Get = function(actor) assert(actor == ACTOR); return state.entity end },
        Utils = { GetDialogManager = function() return state.manager end }
    }
    nativeDoubles(state)
    state.context = {}
    function state.cleanup()
        state.active = false
        for _, callback in ipairs(state.defers) do callback() end
    end
    function state.context:Defer(callback) state.defers[#state.defers + 1] = callback end
    function state.context:Error(code, message)
        state.errors[#state.errors + 1] = { code = code, message = message }
        state.cleanup()
    end
    function state.context:Checkpoint(phase, fields) dofile('lua-tests/fixtures/harness-context.lua').Checkpoint(self, phase, fields)
        for key, value in pairs(fields) do
            local kind = type(value)
            assert(type(key) == "string" and (kind == "string" or kind == "boolean"
                or kind == "number" and value == value and value > -math.huge and value < math.huge),
                "Checkpoint field is not a bounded scalar: " .. tostring(key))
        end
        state.checkpoints[#state.checkpoints + 1] = { phase = phase, fields = copy(fields) }
        if state.onCheckpoint then state.onCheckpoint(phase) end
        if phase == state.failedCheckpoint then
            self:Error("checkpoint-write-failed", "Could not persist " .. phase)
            return false
        end
        return state.active
    end
    state.request = { version = 1, runId = "run-intro-skip", scenarioId = "example.new-campaign",
        actorUuid = ACTOR, profileUuid = PROFILE, dialogId = CRASH, resourceUuid = Protocol.Resource,
        initialResourceUuid = Protocol.InitialResource, deadlineEpochMs = 121000 }
    state.module = dofile(ROOT .. "Server/IntroSkipHarness.lua")
    function state.start()
        return state.module.Start(state.context, state.request, function() return state.active end,
            function(evidence) state.observed[#state.observed + 1] = copy(evidence) end)
    end
    function state.reply(status, overrides, user, remove)
        local reply = Protocol.Message(state.request, "intro-skip-report")
        reply.status = status
        if status == "started" then reply.attempts = 0 end
        if status == "ended" then reply.attempts, reply.reason, reply.matched, reply.waits = 1, "dialog-changed", true, 0 end
        for key, value in pairs(overrides or {}) do reply[key] = value end
        if status == "ended" then
            for key, value in pairs(diagnostics(reply)) do if reply[key] == nil then reply[key] = value end end
        end
        for _, key in ipairs(remove or {}) do reply[key] = nil end
        state.handler(reply, user or USER)
    end
    function state.advance(ms) advance(state, ms) end
    function state.operations()
        local result = {}
        for _, item in ipairs(state.sent) do result[#result + 1] = item.message.operation end
        return table.concat(result, ",")
    end
    function state.expectFailure(fragment)
        assert(#state.errors == 1 and state.errors[1].code == "created-avatar-intro-skip-failed"
            and state.errors[1].message:find(fragment, 1, true), "Expected one skip failure containing " .. fragment
            .. ", got " .. tostring(state.errors[1] and state.errors[1].message))
        assert(#state.observed == 0, "A failed skip reported evidence")
        local count = #state.sent
        state.reply("started"); state.reply("ended"); state.advance(60000)
        assert(#state.errors == 1 and #state.observed == 0 and #state.sent == count, "Late replies changed a failed skip")
    end
    return state
end

test("the request persists before dispatch and one report resolves it", function()
    local state = environment(); state.start()
    assert(#state.checkpoints == 1 and state.checkpoints[1].phase == "created-avatar-intro-skip-requested")
    local fields = state.checkpoints[1].fields
    assert(fields.actor == ACTOR and fields.dialogId == CRASH and fields.deadlineEpochMs == 121000
        and fields.intervalMs == Protocol.IntervalMs and fields.attemptLimit == Protocol.MaxAttempts
        and fields.inputEvent == "UISkipDialog", "The request checkpoint lost the skip bounds")
    assert(#state.sent == 1 and state.sent[1].user == USER and state.sent[1].message.operation == "start-intro-skip"
        and Protocol.Same(state.sent[1].message, state.request))
    state.reply("started")
    assert(#state.checkpoints == 1 and #state.observed == 0 and #state.errors == 0)
    state.advance(1000)
    state.reply("ended")
    assert(#state.checkpoints == 2 and state.checkpoints[2].phase == "created-avatar-intro-skip-ended")
    local ended = state.checkpoints[2].fields
    assert(ended.actor == ACTOR and ended.dialogId == CRASH and ended.attempts == 1 and ended.reason == "dialog-changed"
        and ended.matched == true and ended.waits == 0
        and ended.elapsedMs == 1000 and ended.stopRequested == false, "The end checkpoint lost the skip evidence")
    assert(#state.observed == 1 and state.observed[1].Attempts == 1 and state.observed[1].Reason == "dialog-changed")
    state.reply("started"); state.reply("ended", { attempts = 2 })
    state.advance(60000)
    assert(#state.observed == 1 and #state.checkpoints == 2 and #state.errors == 0 and #state.sent == 1,
        "A resolved skip accepted duplicate reports or fired a bound")
    state.cleanup()
    assert(#state.sent == 1, "Cleanup stopped a client that had already ended")
end)

test("every allowed end reason resolves the skip", function()
    for reason in pairs(Protocol.Reasons) do
        local state = environment(); state.start(); state.reply("started")
        -- Every probe spends the budget, so input-unavailable ends one probe short of the full budget. An unseen
        -- crash ends before any probe.
        local overrides = { reason = reason, attempts = Protocol.MaxAttempts }
        if reason == "input-unavailable" then overrides.attempts = Protocol.MaxAttempts - 1
        elseif reason == "dialog-not-observed" then
            overrides.attempts, overrides.matched, overrides.waits = 0, false, Protocol.MatchWaitLimit + 1
        end
        state.reply("ended", overrides)
        assert(#state.observed == 1 and state.observed[1].Reason == reason and #state.errors == 0, "Reason rejected: " .. reason)
    end
    -- The driver ends an unseen crash after MatchWaitLimit + 1 waits; that report must stay valid.
    local state = environment(); state.start(); state.reply("started")
    state.reply("ended", { reason = "dialog-not-observed", attempts = 0, matched = false, waits = Protocol.MatchWaitLimit + 1 })
    assert(#state.errors == 0 and state.observed[1].Reason == "dialog-not-observed", "The longest replication wait was rejected")
    local ended = state.checkpoints[2].fields
    assert(ended.matched == false and ended.waits == Protocol.MatchWaitLimit + 1, "The end checkpoint lost the waits")
end)

test("wrong correlation, sender, operation or status is ignored", function()
    local state = environment(); state.start()
    for _, status in ipairs({ "started", "ended" }) do
        for _, key in ipairs(Protocol.Identity) do
            local wrong = type(state.request[key]) == "number" and state.request[key] + 1 or "different"
            state.reply(status, { [key] = wrong })
            state.reply(status, nil, nil, { key })
        end
        state.reply(status, nil, USER + 1)
        state.reply(status, { operation = "start-intro-skip" })
        state.reply("unknown")
        state.handler(nil, USER); state.handler(false, USER); state.handler(status, USER)
        assert(#state.errors == 0 and #state.observed == 0 and #state.checkpoints == 1)
        state.reply(status)
    end
    assert(#state.observed == 1 and #state.errors == 0, "Ignored messages invalidated the correlated exchange")
end)

test("an end before the acknowledged start is a protocol failure", function()
    local state = environment(); state.start(); state.reply("ended")
    state.expectFailure("intro-skip-report-out-of-order")
    assert(state.operations() == "start-intro-skip,stop-intro-skip", "The failed skip did not stop its client")
end)

for _, invalid in ipairs({ { attempts = -1 }, { attempts = 1.5 }, { attempts = Protocol.MaxAttempts + 1 }, { attempts = "3" },
    { attempts = math.huge }, { attempts = 0 / 0 }, { reason = "other" }, { reason = 3 }, { reason = string.rep("x", 600) },
    { matched = "true" }, { matched = 1 }, { waits = -1 }, { waits = 1.5 }, { waits = Protocol.MatchWaitLimit + 2 },
    { waits = "0" }, { waits = math.huge }, { waits = 0 / 0 } }) do
    local key = next(invalid)
    test("an invalid end report fails clearly: " .. key .. " " .. tostring(invalid[key]):sub(1, 16), function()
        local state = environment(); state.start(); state.reply("started"); state.reply("ended", invalid)
        state.expectFailure("intro-skip-report-invalid")
        assert(#state.checkpoints == 1, "An invalid report reached a checkpoint")
    end)
end

for _, missing in ipairs({ "attempts", "reason", "matched", "waits" }) do
    test("an end report without " .. missing .. " fails clearly", function()
        local state = environment(); state.start(); state.reply("started"); state.reply("ended", nil, nil, { missing })
        state.expectFailure("intro-skip-report-invalid")
    end)
end

test("a start acknowledgement with attempts fails clearly", function()
    local state = environment(); state.start(); state.reply("started", { attempts = 1 })
    state.expectFailure("intro-skip-start-invalid")
end)

test("client failure is bounded and terminal", function()
    local state = environment(); state.start(); state.reply("started")
    state.reply("failed", { errorCode = string.rep("x", 10000) })
    state.expectFailure("intro-skip-client-failed: " .. string.rep("x", 512))
    assert(#state.errors[1].message <= 3500 and not state.errors[1].message:find(string.rep("x", 513), 1, true))
end)

local nativeChanges = {
    { "host", function(s) s.host = OTHER end, "intro-skip-avatar-changed" },
    { "player", function(s) s.player = 0 end, "intro-skip-avatar-changed" },
    { "control", function(s) s.controlled = 0 end, "intro-skip-avatar-changed" },
    { "profile", function(s) s.profile = OTHER end, "intro-skip-profile-changed" },
    { "missing user", function(s) s.user = nil end, "intro-skip-profile-changed" },
    { "entity", function(s) s.entity = nil end, "intro-skip-dialogue-changed" },
    { "dialog state", function(s) s.entity.DialogState = nil end, "intro-skip-dialogue-changed" },
    { "wake dialog id", function(s) s.entity.DialogState.DialogId = WAKE end, "intro-skip-dialogue-changed" },
    { "manager", function(s) s.manager = nil end, "intro-skip-dialogue-changed" },
    { "instance", function(s) s.manager.Dialogs[CRASH] = nil end, "intro-skip-dialogue-changed" },
    { "instance id", function(s) s.instance.DialogId = WAKE end, "intro-skip-dialogue-changed" },
    { "active dialog", function(s) s.instance.ActiveDialog = nil end, "intro-skip-dialogue-changed" },
    { "wake resource", function(s) s.instance.ActiveDialog.UUID = WakeUp.Resource end, "intro-skip-dialogue-changed" },
    { "initial resource", function(s) s.instance.InitialDialogResourceUUID = WakeUp.InitialResource end,
        "intro-skip-dialogue-changed" }
}
for _, change in ipairs(nativeChanges) do
    test("dispatch rejects changed " .. change[1], function()
        local state = environment(); change[2](state)
        local ok, failure = pcall(state.start)
        assert(not ok and tostring(failure):find(change[3], 1, true), "Expected " .. change[3] .. ", got " .. tostring(failure))
        assert(#state.sent == 0 and #state.checkpoints == 0, "A changed native identity dispatched a skip")
    end)
    test("dispatch revalidates changed " .. change[1] .. " after request persistence", function()
        local state = environment()
        state.onCheckpoint = function(phase) if phase == "created-avatar-intro-skip-requested" then change[2](state) end end
        local ok = pcall(state.start)
        assert(not ok and #state.sent == 0, "A changed native identity was dispatched after persisting the request")
    end)
end

test("the crash resource is matched case-insensitively", function()
    local state = environment(); state.instance.ActiveDialog.UUID = Protocol.Resource:upper()
    state.start()
    assert(#state.sent == 1)
end)

test("an expired or inactive request never dispatches", function()
    for _, condition in ipairs({ "expired", "inactive", "expired-during-checkpoint" }) do
        local state = environment()
        if condition == "expired" then state.now = state.request.deadlineEpochMs
        elseif condition == "inactive" then state.active = false
        else state.onCheckpoint = function() state.now = state.request.deadlineEpochMs end end
        local ok, failure = pcall(state.start)
        assert(not ok and tostring(failure):find("intro-skip-request-expired", 1, true) and #state.sent == 0)
    end
end)

test("a failed request checkpoint blocks dispatch", function()
    local state = environment(); state.failedCheckpoint = "created-avatar-intro-skip-requested"
    state.start()
    assert(#state.sent == 0 and #state.errors == 1 and state.errors[1].code == "checkpoint-write-failed")
end)

test("an unacknowledged start fails after its bound and stops the client", function()
    local state = environment(); state.start()
    state.advance(state.module.AcknowledgeTimeoutMs - 1)
    assert(#state.errors == 0, "The acknowledgement bound fired early")
    state.advance(1)
    state.expectFailure("intro-skip-unacknowledged")
    assert(state.operations() == "start-intro-skip,stop-intro-skip")
end)

test("an acknowledged start disarms its bound", function()
    local state = environment(); state.start(); state.reply("started")
    state.advance(state.module.AcknowledgeTimeoutMs * 3)
    assert(#state.errors == 0 and state.operations() == "start-intro-skip")
end)

test("an explicit stop is sent once and must be answered", function()
    for _, answered in ipairs({ true, false }) do
        local state = environment(); state.start(); state.reply("started")
        state.advance(76000)
        assert(state.module.Stop(state.context) == true and state.module.Stop(state.context) == false)
        assert(state.operations() == "start-intro-skip,stop-intro-skip")
        assert(Protocol.Same(state.sent[2].message, state.request) and state.sent[2].user == USER)
        if answered then
            state.reply("ended", { reason = "stopped", attempts = 95 })
            state.advance(state.module.StopTimeoutMs * 2)
            assert(#state.errors == 0 and state.observed[1].Reason == "stopped")
            assert(state.checkpoints[2].fields.stopRequested == true and state.checkpoints[2].fields.attempts == 95
                and state.checkpoints[2].fields.matched == true)
        else
            state.advance(state.module.StopTimeoutMs - 1)
            assert(#state.errors == 0, "The stop bound fired early")
            state.advance(1)
            state.expectFailure("intro-skip-stop-unacknowledged")
        end
    end
end)

test("a stop after the client ended, for another run or without a skip does nothing", function()
    local state = environment()
    assert(state.module.Stop(state.context) == false and #state.sent == 0)
    state.start(); state.reply("started")
    assert(state.module.Stop({}) == false and #state.sent == 1)
    state.reply("ended")
    assert(state.module.Stop(state.context) == false and #state.sent == 1)
    state.advance(60000)
    assert(#state.errors == 0)
end)

test("a stop transport failure surfaces to the caller", function()
    local state = environment(); state.start(); state.reply("started")
    state.sendFails = true
    local ok, failure = pcall(state.module.Stop, state.context)
    assert(not ok and tostring(failure):find("intro-skip-network-unavailable", 1, true))
end)

test("a start transport failure surfaces to the caller", function()
    local state = environment(); state.sendFails = true
    local ok, failure = pcall(state.start)
    assert(not ok and tostring(failure):find("intro-skip-network-unavailable", 1, true))
    state.sendFails = false
    state.cleanup()
    state.active = true
    local ok2, failure2 = pcall(state.start)
    assert(ok2, "Cleanup did not release a request whose dispatch failed: " .. tostring(failure2))
end)

test("cleanup stops an active client and late reports are ignored", function()
    for _, started in ipairs({ false, true }) do
        local state = environment(); state.start()
        if started then state.reply("started") end
        state.cleanup()
        assert(state.operations() == "start-intro-skip,stop-intro-skip", "Cleanup left the client injecting")
        state.reply("started"); state.reply("ended"); state.reply("failed"); state.advance(60000)
        assert(#state.errors == 0 and #state.observed == 0 and #state.sent == 2)
    end
end)

test("a second pending skip is rejected without dispatch", function()
    local state = environment(); state.start()
    local ok, failure = pcall(state.start)
    assert(not ok and tostring(failure):find("intro-skip-request-already-active", 1, true) and #state.sent == 1)
end)

test("the protocol rejects malformed identifiers, fixed resources and numeric bounds", function()
    local state = environment()
    assert(Protocol.Validate(state.request))
    assert(not Protocol.Validate(nil) and not Protocol.Validate(false) and not Protocol.Validate("request"))
    local invalid = {
        { "version", 2 }, { "actorUuid", "actor" }, { "profileUuid", "profile" },
        { "dialogId", -1 }, { "dialogId", 1.5 }, { "dialogId", "2" }, { "dialogId", math.huge },
        { "deadlineEpochMs", 0 }, { "deadlineEpochMs", 1.5 }, { "deadlineEpochMs", math.huge },
        { "deadlineEpochMs", 0 / 0 }, { "deadlineEpochMs", 9007199254740992 },
        { "resourceUuid", WakeUp.Resource }, { "initialResourceUuid", WakeUp.InitialResource },
        { "runId", "" }, { "runId", "../run" }, { "runId", string.rep("r", 129) },
        { "scenarioId", "" }, { "scenarioId", "has space" }, { "scenarioId", string.rep("s", 129) }
    }
    for _, entry in ipairs(invalid) do
        local request = copy(state.request); request[entry[1]] = entry[2]
        assert(not Protocol.Validate(request), "Invalid protocol field accepted: " .. entry[1])
    end
    for _, key in ipairs(Protocol.Identity) do
        local request = copy(state.request); request[key] = nil
        assert(not Protocol.Validate(request), "Missing protocol field accepted: " .. key)
    end
    assert(Protocol.Channel ~= "IntroWakeUpHarness" and Protocol.Event == "UISkipDialog")
    -- CRA_Crash active and initial resources from CRA_Crash.lsj and Act1_CRA_Escape_WakeUp.txt, as literals.
    assert(Protocol.Resource == "14252b06-9d32-43ff-476b-2b2f5f998da0"
        and Protocol.InitialResource == "c6870e25-3c45-386c-0264-965c48731036", "The crash resources are not CRA_Crash")
    assert(Protocol.IntervalMs >= 700 and Protocol.IntervalMs <= 1000 and Protocol.MaxAttempts * Protocol.IntervalMs < 120000)
end)

-- Page diagnostics: three probes, one per path. The first found no page and used the input, the second ran the
-- command, the third held on shown answers. Each relation below breaks exactly one bound of this report.
local function diagnosedReport()
    return { attempts = 2, reason = "stopped", probes = 3, commandSkips = 1, inputSkips = 1, answerHolds = 1,
        pageFound = 2, pageVisible = 1, commandFound = 2, canExecuteTrue = 1, canExecuteFalse = 1, answersReadable = 2,
        commandErrors = 0, probeErrors = 0, observationCount = 3,
        observation1 = "1:absent,none,none,none,input", observation2 = "2:visible,present,true,false,command",
        observation3 = "3:hidden,present,false,true,hold" }
end
local COUNTERS = { "probes", "commandSkips", "inputSkips", "answerHolds", "pageFound", "pageVisible", "commandFound",
    "canExecuteTrue", "canExecuteFalse", "answersReadable", "commandErrors", "probeErrors", "observationCount" }

test("the end checkpoint carries the page diagnostics and the request names the command", function()
    local state = environment(); state.start()
    assert(state.checkpoints[1].fields.skipCommand == "SelectorSkipCommand" and Protocol.Command == "SelectorSkipCommand",
        "The request checkpoint does not name the page command")
    state.reply("started")
    local report = diagnosedReport()
    state.reply("ended", report)
    assert(#state.errors == 0, "A consistent diagnostic report failed: " .. tostring(state.errors[1] and state.errors[1].message))
    local fields = state.checkpoints[2].fields
    for key, value in pairs(report) do
        assert(fields[key] == value, "The end checkpoint lost " .. key .. ": " .. tostring(fields[key]))
    end
    local count = 0
    for _ in pairs(fields) do count = count + 1 end
    assert(fields.observation4 == nil and count <= 32, "The end checkpoint exceeded its bounds: " .. count .. " fields")
    local evidence = state.observed[1]
    assert(evidence.Attempts == 2 and evidence.Reason == "stopped" and next(evidence, next(evidence, next(evidence))) == nil,
        "The intro wait must keep receiving only attempts and reason")
end)

test("the page diagnostic counters and observations are pinned literals", function()
    assert(type(Protocol.Counters) == "table" and #Protocol.Counters == #COUNTERS, "The protocol counter list changed")
    for index, key in ipairs(COUNTERS) do assert(Protocol.Counters[index] == key, "Counter " .. index .. " is not " .. key) end
    assert(Protocol.ObservationLimit == 4 and Protocol.PageSearchLimit >= 64 and Protocol.PageSearchLimit <= 1024)
    assert(Protocol.Pages.Dialogue == true and Protocol.Pages.Dialogue_c == true)
    assert(Protocol.DialogueContext == "gui::DCDialogue", "The skip must only run the command of a DCDialogue")
    assert(type(Protocol.Pools) == "table" and #Protocol.Pools == 5, "The protocol lacks its five observation slots")
    for slot, values in ipairs({ { "visible", "hidden", "absent", "limit", "error" },
        { "present", "absent", "none", "foreign", "mistyped" }, { "true", "false", "unreadable", "none" },
        { "true", "false", "unreadable", "none" }, { "command", "input", "hold", "command-error", "changed" } }) do
        local count = 0
        for _ in pairs(Protocol.Pools[slot]) do count = count + 1 end
        assert(count == #values, "Slot " .. slot .. " changed its values")
        for _, value in ipairs(values) do
            assert(type(Protocol.Pools[slot][value]) == "string", "Slot " .. slot .. " lacks " .. value)
        end
    end
end)

for _, key in ipairs(COUNTERS) do
    test("an end report with an invalid " .. key .. " fails clearly", function()
        for _, value in ipairs({ -1, 1.5, "1", Protocol.MaxAttempts + 1, 0 / 0, math.huge, false }) do
            local state = environment(); state.start(); state.reply("started")
            local report = diagnosedReport(); report[key] = value
            state.reply("ended", report)
            state.expectFailure("intro-skip-report-invalid")
        end
        local state = environment(); state.start(); state.reply("started")
        state.reply("ended", diagnosedReport(), nil, { key })
        state.expectFailure("intro-skip-report-invalid")
    end)
end

for _, case in ipairs({
    { "paths that do not add up to the attempts", { inputSkips = 2 } },
    { "fewer probes than attempts and holds", { answerHolds = 2 } },
    { "more than one probe without a skip or hold", { probes = 5 } },
    { "a visible page that was not found", { pageVisible = 3 } },
    { "found pages and read errors beyond the probes", { probeErrors = 2 } },
    { "a command without a page", { commandFound = 3 } },
    { "CanExecute readings beyond the commands", { canExecuteFalse = 2 } },
    { "readable answers without a page", { answersReadable = 3 } },
    { "a hold without readable answers", { answersReadable = 0 } },
    { "commands beyond CanExecute true", { commandErrors = 1 } },
    -- Four well formed readings, one per probe, and a fifth distinct one: only the observation count exceeds the probes.
    { "more distinct observations than probes", { attempts = 3, probes = 4, inputSkips = 2, probeErrors = 1,
        observationCount = 5, observation4 = "4:error,none,none,none,input" } },
    { "no observation for a probe", { observationCount = 0 }, { "observation1", "observation2", "observation3" } },
    { "a missing observation", nil, { "observation2" } },
    { "an observation beyond the count", { observation4 = "4:absent,none,none,none,input" } },
    { "observations out of order", { observation2 = "1:visible,present,true,false,command" } },
    { "an observation beyond the probes", { observation3 = "9:hidden,present,false,true,hold" } },
    { "a first observation after the first probe", { observationCount = 2, observation1 = "2:absent,none,none,none,input",
        observation2 = "3:visible,present,true,false,command" }, { "observation3" } },
    { "a probe index of zero", { observation1 = "0:absent,none,none,none,input" } },
    { "a probe index with a leading zero", { observation1 = "01:absent,none,none,none,input" } },
    { "a missing slot", { observation1 = "1:absent,none,none,none" } },
    { "an extra slot", { observation1 = "1:absent,none,none,none,input,input" } },
    { "an unknown page value", { observation1 = "1:gone,none,none,none,input" } },
    { "an unknown path", { observation1 = "1:absent,none,none,none,select" } },
    { "padding", { observation1 = " 1:absent,none,none,none,input" } },
    { "a non-string observation", { observation1 = 1 } },
    { "an oversized observation", { observation1 = "1:" .. string.rep("a", 600) } },
    { "a command on an absent page", { observation1 = "1:absent,present,true,none,command" } },
    { "answers on an absent page", { observation1 = "1:error,none,none,false,input" } },
    { "a found page without its command reading", { observation1 = "1:visible,none,none,false,input" } },
    { "a found page without its answers reading", { observation1 = "1:visible,absent,none,none,input" } },
    { "CanExecute without a command", { observation1 = "1:visible,absent,true,false,command" } },
    { "a command without CanExecute", { observation1 = "1:visible,present,none,false,input" } },
    { "the input while the command could run", { observation1 = "1:visible,present,true,false,input" } },
    { "the command while CanExecute was false", { observation1 = "1:visible,present,false,false,command" } },
    { "a skip while answers were shown", { observation3 = "3:hidden,present,true,true,command" } },
    { "a hold without shown answers", { observation3 = "3:hidden,present,false,false,hold" } } }) do
    test("an end report with " .. case[1] .. " fails clearly", function()
        local state = environment(); state.start(); state.reply("started")
        local report = diagnosedReport()
        for key, value in pairs(case[2] or {}) do report[key] = value end
        state.reply("ended", report, nil, case[3])
        state.expectFailure("intro-skip-report-invalid")
        assert(#state.checkpoints == 1, "An inconsistent diagnostic report reached a checkpoint")
    end)
end

-- An end report from zero counters, for reports whose counters are all in range but contradict the rest.
local function bare(overrides)
    local report = { attempts = 0, reason = "stopped", matched = true, waits = 0 }
    for _, key in ipairs(COUNTERS) do report[key] = 0 end
    for key, value in pairs(overrides) do report[key] = value end
    return report
end
local ABSENT = "1:absent,none,none,none,input"
-- Five probes with five distinct readings and four kept, so no pool must show in a reading.
local function fiveProbes(overrides)
    local report = bare({ probes = 5, observationCount = 5, observation1 = ABSENT,
        observation2 = "2:limit,none,none,none,input", observation3 = "3:error,none,none,none,input" })
    for key, value in pairs(overrides) do report[key] = value end
    return report
end
-- Only the pool that absent and limit share decides.
local function sharedPool(errors)
    return fiveProbes({ attempts = 5, inputSkips = 5, pageFound = 1, pageVisible = 1, answersReadable = 1,
        probeErrors = errors, observation4 = "4:visible,absent,none,false,input" })
end

for _, case in ipairs({
    -- Reported on 8b436ca: each was accepted, and no driver run can produce it.
    { "a command reading that no counter saw", bare({ attempts = 1, inputSkips = 1, probes = 1, observationCount = 1,
        observation1 = "1:visible,present,true,false,command" }) },
    { "a hold that no counter saw", bare({ probes = 1, observationCount = 1, observation1 = "1:visible,present,true,true,hold" }) },
    { "one reading that every probe contradicts", bare({ attempts = 97, probes = 97, commandSkips = 97, canExecuteTrue = 97,
        commandFound = 97, pageFound = 97, pageVisible = 97, observationCount = 1, observation1 = ABSENT }) },
    { "probes in an unseen crash without a match", bare({ matched = false, reason = "dialog-not-observed", attempts = 1,
        inputSkips = 1, probes = 1, observationCount = 1, observation1 = ABSENT }) },
    { "an attempt budget spent by one probe", bare({ reason = "attempt-budget", attempts = 1, inputSkips = 1, probes = 1,
        observationCount = 1, observation1 = ABSENT }) },
    { "unavailable input after every probe delivered", bare({ reason = "input-unavailable", attempts = 2, inputSkips = 2,
        probes = 2, observationCount = 1, observation1 = ABSENT }) },
    -- One rule each.
    { "probes without a match", bare({ matched = false, reason = "dialog-changed", attempts = 1, inputSkips = 1, probes = 1,
        observationCount = 1, observation1 = ABSENT }) },
    { "an unseen crash with probes", bare({ reason = "dialog-not-observed", attempts = 1, inputSkips = 1, probes = 1,
        observationCount = 1, observation1 = ABSENT }) },
    { "an undelivered probe that ends with stopped", bare({ attempts = 1, inputSkips = 1, probes = 2, observationCount = 1,
        observation1 = ABSENT }) },
    { "a hidden reading when every found page was visible", diagnosedReport(), { pageVisible = 2 } },
    { "an error reading without a read error", diagnosedReport(), { observation1 = "1:error,none,none,none,input" } },
    { "one reading that leaves a found page unobserved", bare({ attempts = 2, inputSkips = 2, probes = 2, pageFound = 1,
        pageVisible = 1, observationCount = 1, observation1 = ABSENT }) },
    { "two distinct readings in one probe", sharedPool(3) },
    { "a hold and an input skip in one probe", bare({ attempts = 1, inputSkips = 1, answerHolds = 1, probes = 1, pageFound = 1,
        pageVisible = 1, commandFound = 1, canExecuteTrue = 1, answersReadable = 1, observationCount = 1,
        observation1 = "1:visible,present,true,true,hold" }) },
    { "a command skip beyond CanExecute true", fiveProbes({ attempts = 5, commandSkips = 1, inputSkips = 4, pageFound = 2,
        pageVisible = 2, probeErrors = 1, commandFound = 2, canExecuteFalse = 1, answersReadable = 2,
        observation4 = "4:visible,present,false,false,input" }) },
    { "a hold without shown answers", fiveProbes({ attempts = 4, inputSkips = 4, answerHolds = 1, pageFound = 2,
        pageVisible = 2, probeErrors = 1, commandFound = 2, canExecuteFalse = 2, answersReadable = 2,
        observation4 = "4:visible,present,false,false,hold" }) },
    { "a repeated reading", bare({ attempts = 2, inputSkips = 2, probes = 2, observationCount = 2, observation1 = ABSENT,
        observation2 = "2:absent,none,none,none,input" }) },
    { "command errors beyond the input skips and the undelivered probe", bare({ attempts = 1, commandSkips = 1, probes = 2,
        answerHolds = 1, pageFound = 2, pageVisible = 2, commandFound = 2, canExecuteTrue = 2, answersReadable = 2,
        commandErrors = 1, observationCount = 2, observation1 = "1:visible,present,true,false,command",
        observation2 = "2:visible,present,true,true,hold" }) },
    -- A page that is not the avatar's DCDialogue has no command reading.
    { "a foreign page with a CanExecute reading", bare({ attempts = 1, commandSkips = 1, probes = 1, pageFound = 1,
        pageVisible = 1, canExecuteTrue = 1, answersReadable = 1, observationCount = 1,
        observation1 = "1:visible,foreign,true,false,command" }) },
    { "a foreign page counted as a found command", bare({ reason = "dialog-changed", attempts = 1, inputSkips = 1, probes = 1,
        pageFound = 1, pageVisible = 1, commandFound = 1, answersReadable = 1, observationCount = 1,
        observation1 = "1:visible,foreign,none,false,input" }) },
    -- The instance changed after the read: the last probe, no skip, no hold, and only dialog-changed.
    { "a changed reading with shown answers", bare({ reason = "dialog-changed", probes = 1, pageFound = 1, pageVisible = 1,
        commandFound = 1, canExecuteTrue = 1, answersReadable = 1, observationCount = 1,
        observation1 = "1:visible,present,true,true,changed" }) },
    { "a changed reading before the last probe", bare({ reason = "dialog-changed", attempts = 1, inputSkips = 1, probes = 2,
        pageFound = 1, pageVisible = 1, commandFound = 1, canExecuteTrue = 1, answersReadable = 1, observationCount = 2,
        observation1 = "1:visible,present,true,false,changed", observation2 = "2:absent,none,none,none,input" }) },
    { "a changed reading that ends with unavailable input", bare({ reason = "input-unavailable", probes = 1, pageFound = 1,
        pageVisible = 1, commandFound = 1, canExecuteTrue = 1, answersReadable = 1, observationCount = 1,
        observation1 = "1:visible,present,true,false,changed" }) },
    { "a changed reading without an undelivered probe", bare({ reason = "dialog-changed", attempts = 1, inputSkips = 1,
        probes = 2, answerHolds = 1, pageFound = 2, pageVisible = 2, commandFound = 2, canExecuteTrue = 2, answersReadable = 2,
        observationCount = 2, observation1 = "1:visible,present,true,true,hold",
        observation2 = "2:visible,present,true,false,changed" }) } }) do
    test("an end report with " .. case[1] .. " fails clearly", function()
        local report = case[2]
        for key, value in pairs(case[3] or {}) do report[key] = value end
        assert(not Protocol.ValidDiagnostics(report), "ValidDiagnostics accepted " .. case[1])
        local state = environment(); state.start(); state.reply("started")
        state.reply("ended", report)
        state.expectFailure("intro-skip-report-invalid")
        assert(#state.checkpoints == 1, "A contradictory diagnostic report reached a checkpoint")
    end)
end

for _, case in ipairs({
    { "the probe that saw the instance change after the read", bare({ reason = "dialog-changed", probes = 1, pageFound = 1,
        pageVisible = 1, commandFound = 1, canExecuteTrue = 1, answersReadable = 1, observationCount = 1,
        observation1 = "1:visible,present,true,false,changed" }) },
    { "a page whose character is not the avatar", bare({ reason = "dialog-changed", attempts = 1, inputSkips = 1, probes = 1,
        pageFound = 1, pageVisible = 1, answersReadable = 1, observationCount = 1,
        observation1 = "1:visible,foreign,none,false,input" }) },
    { "a page whose DataContext is not a DCDialogue", bare({ reason = "dialog-changed", attempts = 1, inputSkips = 1,
        probes = 1, pageFound = 1, observationCount = 1, observation1 = "1:hidden,mistyped,none,unreadable,input" }) },
    { "a shared pool with one probe per reading", sharedPool(2) } }) do
    test("an end report with " .. case[1] .. " is accepted and copied", function()
        local state = environment(); state.start(); state.reply("started")
        state.reply("ended", case[2])
        assert(#state.errors == 0, "A consistent report failed: " .. tostring(state.errors[1] and state.errors[1].message))
        local fields = state.checkpoints[2].fields
        for index = 1, Protocol.ObservationLimit do
            assert(fields["observation" .. index] == case[2]["observation" .. index], "The end checkpoint lost observation " .. index)
        end
    end)
end

-- End to end: the real server harness and client driver over a queued channel. The server polls the
-- avatar every 250 ms like the intro wait and stops the skip when the crash instance leaves it.
-- The crash follows the files of the game for CRA_Crash: CRA_Crash.lsj has five TagCinematic nodes in a line, and CRA_Crash.lsx has one
-- Phase of 76.39 s with PlayCount 1 that TimelinePhases maps to all five nodes. A native run measured 77 s. With
-- one segment the first effective UISkipDialog ends the crash. Five segments, one per node, split the phase evenly;
-- that split is a modelling choice, since the source does not time the nodes inside the phase.
local function pair(effective, segments, page)
    local world = { now = 1000, host = ACTOR, profile = PROFILE, user = USER, player = 1, controlled = 1, timers = {},
        queue = {}, checkpoints = {}, errors = {}, observed = {}, defers = {}, active = true, injections = 0, misdirected = 0,
        executions = 0, misdirectedCommands = 0 }
    world.entity = { DialogState = { DialogId = CRASH } }
    world.manager = { Dialogs = { [CRASH] = crashInstance() } }
    world.cinematic = { Remaining = 77000, Segment = 77000 // (segments or 1), StartedAt = world.now }
    local function endCrash(at)
        world.cinematic.EndedAt = at
        world.manager.Dialogs[CRASH] = nil
        world.entity.DialogState = { DialogId = WAKE }
    end
    local channels, side = {}, "client"
    local function channel(name)
        local value = { Side = name }
        function value:SetHandler(handler) self.Handler = handler end
        function value:SendToClient(message, user)
            assert(self.Side == "server" and user == USER)
            world.queue[#world.queue + 1] = { To = "client", Message = copy(message) }
        end
        function value:SendToServer(message)
            assert(self.Side == "client")
            world.queue[#world.queue + 1] = { To = "server", Message = copy(message) }
        end
        channels[name] = value
        return value
    end
    Ext = {
        Require = function(path) return dofile(ROOT .. path) end,
        Net = { CreateChannel = function(mod, name) assert(mod == MOD and name == Protocol.Channel); return channel(side) end },
        Timer = timers(world),
        Utils = { GetGameState = function() return "Running" end, GetDialogManager = function() return world.manager end },
        Entity = { Get = function(actor) assert(actor == ACTOR); return world.entity end }
    }
    nativeDoubles(world)
    local request = { version = 1, runId = "run-intro-skip-pair", scenarioId = "example.new-campaign",
        actorUuid = ACTOR, profileUuid = PROFILE, dialogId = CRASH, resourceUuid = Protocol.Resource,
        initialResourceUuid = Protocol.InitialResource, deadlineEpochMs = 121000 }
    -- A skip that reaches the crash instance ends its current segment when effective.
    local function skip(isEffective)
        local state = world.entity.DialogState
        if world.cinematic.EndedAt or not state or state.DialogId ~= CRASH then return false end
        if isEffective then
            local segment = world.cinematic.Segment
            world.cinematic.Remaining = math.floor((world.cinematic.Remaining - 1) / segment) * segment
            if world.cinematic.Remaining <= 0 then endCrash(world.now) end
        end
        return true
    end
    -- Dialogue.xaml: the gui::DCDialogue page DataContext exposes SelectorSkipCommand and, for the selected avatar,
    -- ActiveDialogue.ShowAnswers. page.Selected replaces the selected character's EntityUUID.
    local widgets = {}
    if page then
        local command = {
            CanExecute = function(_, parameter) assert(parameter == nil); return true end,
            Execute = function(_, parameter)
                assert(parameter == nil)
                world.executions = world.executions + 1
                if not skip(page.Effective) then world.misdirectedCommands = world.misdirectedCommands + 1 end
            end
        }
        widgets[1] = { Type = "ls.UIWidget", Name = "Dialogue", IsVisible = true, VisualChildrenCount = 0,
            DataContext = { Type = "gui::DCDialogue", SelectorSkipCommand = command, CurrentPlayer = { SelectedCharacter = {
                EntityUUID = page.Selected or ACTOR, PlayerCharacterProperties = { IsSelectedCharacter = true,
                    ActiveDialogue = { ShowAnswers = false } } } } } }
    end
    dofile(ROOT .. "Client/IntroSkipDriver.lua").Install({
        Authorize = function(value)
            return value.runId == request.runId and math.floor(world.now / 1000) * 1000 < value.deadlineEpochMs
        end,
        SkipDialogLine = function()
            world.injections = world.injections + 1
            if not skip(effective) then world.misdirected = world.misdirected + 1 end
            return true
        end,
        Read = function(object, key) if object ~= nil then return object[key] end end,
        TypeName = function(object) return object and object.Type end,
        Widgets = function() return { table.unpack(widgets) } end,
        Root = function() return nil end
    })
    side = "server"
    local module = dofile(ROOT .. "Server/IntroSkipHarness.lua")
    local context = {}
    function context:Defer(callback) world.defers[#world.defers + 1] = callback end
    function context:Error(code, message)
        world.errors[#world.errors + 1] = { code = code, message = message }
        world.active = false
        for _, callback in ipairs(world.defers) do callback() end
    end
    function context:Checkpoint(phase, fields) dofile('lua-tests/fixtures/harness-context.lua').Checkpoint(self, phase, fields)
        world.checkpoints[#world.checkpoints + 1] = { phase = phase, fields = copy(fields) }
        return world.active
    end
    local function deliver()
        while #world.queue > 0 do
            local item = table.remove(world.queue, 1)
            if item.To == "client" then channels.client.Handler(item.Message)
            else channels.server.Handler(item.Message, USER) end
        end
    end
    local function serverPoll()
        local id = world.entity.DialogState and world.entity.DialogState.DialogId
        if id ~= CRASH and not world.crashStageMs then
            world.crashStageMs = math.floor(world.now / 1000) * 1000 - math.floor(world.cinematic.StartedAt / 1000) * 1000
            module.Stop(context)
        end
        if not world.observed[1] then Ext.Timer.WaitForRealtime(250, serverPoll) end
    end
    module.Start(context, request, function() return world.active end,
        function(evidence) world.observed[#world.observed + 1] = copy(evidence) end)
    Ext.Timer.WaitForRealtime(250, serverPoll)
    deliver()
    local steps = 0
    while not world.observed[1] and #world.errors == 0 do
        steps = steps + 1
        assert(steps <= 2000, "The end-to-end skip did not settle")
        local nextDue
        for _, timer in ipairs(world.timers) do if timer and (not nextDue or timer.Due < nextDue) then nextDue = timer.Due end end
        assert(nextDue, "The end-to-end skip stopped without a producer or a report")
        advance(world, nextDue - world.now, function(delta)
            if not world.cinematic.EndedAt and delta > 0 then
                if world.cinematic.Remaining <= delta then endCrash(world.now + world.cinematic.Remaining)
                else world.cinematic.Remaining = world.cinematic.Remaining - delta end
            end
        end)
        deliver()
    end
    advance(world, 60000); deliver()
    return world
end

test("end to end: an effective skip ends the single-phase crash at the first attempt", function()
    local world = pair(true)
    assert(#world.errors == 0, "Unexpected failure: " .. tostring(world.errors[1] and world.errors[1].message))
    assert(world.cinematic.EndedAt == world.cinematic.StartedAt and world.crashStageMs <= 1000,
        "The first effective skip did not end the crash stage")
    local ended = world.checkpoints[#world.checkpoints]
    assert(ended.phase == "created-avatar-intro-skip-ended" and ended.fields.attempts == 1
        and ended.fields.matched == true and ended.fields.waits == 0
        and (ended.fields.reason == "stopped" or ended.fields.reason == "dialog-changed"))
    assert(world.observed[1].Attempts == 1 and world.misdirected == 0 and world.injections == 1)
    assert(#world.observed == 1 and #world.errors == 0, "Settled pair reported twice or failed late")
end)

test("end to end: the five node variant ends the crash after one effective attempt per node", function()
    local world = pair(true, 5)
    assert(#world.errors == 0, "Unexpected failure: " .. tostring(world.errors[1] and world.errors[1].message))
    assert(world.cinematic.EndedAt - world.cinematic.StartedAt == 4 * Protocol.IntervalMs and world.crashStageMs <= 4000,
        "The fifth effective skip did not end the crash stage")
    local ended = world.checkpoints[#world.checkpoints]
    assert(ended.phase == "created-avatar-intro-skip-ended" and ended.fields.attempts == 5
        and (ended.fields.reason == "stopped" or ended.fields.reason == "dialog-changed"))
    assert(world.misdirected == 0 and world.injections == 5 and #world.observed == 1)
end)

test("end to end: a skip without effect lets the full crash play and still resolves", function()
    local world = pair(false)
    assert(#world.errors == 0, "Unexpected failure: " .. tostring(world.errors[1] and world.errors[1].message))
    assert(world.cinematic.EndedAt - world.cinematic.StartedAt == 77000 and world.crashStageMs >= 77000)
    local ended = world.checkpoints[#world.checkpoints]
    assert(ended.phase == "created-avatar-intro-skip-ended" and ended.fields.attempts == 97
        and ended.fields.matched == true and ended.fields.waits == 0
        and (ended.fields.reason == "stopped" or ended.fields.reason == "dialog-changed"))
    assert(world.misdirected == 0 and world.injections == 97 and #world.observed == 1)
end)

test("end to end: an executable page command replaces the input and ends the crash at the first attempt", function()
    local world = pair(false, 1, { Effective = true })
    assert(#world.errors == 0, "Unexpected failure: " .. tostring(world.errors[1] and world.errors[1].message))
    assert(world.executions == 1 and world.injections == 0 and world.misdirectedCommands == 0,
        "The page command did not replace the line input inside the crash")
    assert(world.cinematic.EndedAt == world.cinematic.StartedAt and world.crashStageMs <= 1000)
    local ended = world.checkpoints[#world.checkpoints]
    assert(ended.phase == "created-avatar-intro-skip-ended" and ended.fields.attempts == 1
        and ended.fields.commandSkips == 1 and ended.fields.inputSkips == 0 and ended.fields.pageFound == 1
        and ended.fields.canExecuteTrue == 1 and ended.fields.observation1 == "1:visible,present,true,false,command",
        "The end checkpoint lost the command path")
    assert(#world.observed == 1 and world.observed[1].Attempts == 1)
end)

test("end to end: a page command without effect runs only inside the crash and the crash plays in full", function()
    local world = pair(false, 1, { Effective = false })
    assert(#world.errors == 0, "Unexpected failure: " .. tostring(world.errors[1] and world.errors[1].message))
    assert(world.executions == 97 and world.injections == 0 and world.misdirectedCommands == 0,
        "A command without effect left the crash instance")
    assert(world.cinematic.EndedAt - world.cinematic.StartedAt == 77000 and world.crashStageMs >= 77000)
    local ended = world.checkpoints[#world.checkpoints]
    assert(ended.fields.commandSkips == 97 and ended.fields.inputSkips == 0 and ended.fields.probes == 97
        and ended.fields.observationCount == 1, "The end checkpoint lost the command count")
end)

test("end to end: a page whose character is not the avatar keeps its command and falls back to the input", function()
    local world = pair(false, 1, { Effective = true, Selected = OTHER })
    assert(#world.errors == 0, "Unexpected failure: " .. tostring(world.errors[1] and world.errors[1].message))
    assert(world.executions == 0 and world.injections == 97 and world.misdirected == 0,
        "The command of another character's page ran")
    local ended = world.checkpoints[#world.checkpoints]
    assert(ended.fields.commandSkips == 0 and ended.fields.inputSkips == 97 and ended.fields.commandFound == 0
        and ended.fields.observation1 == "1:visible,foreign,none,false,input", "The end checkpoint lost the foreign page")
end)

test("end to end: without a page every attempt is a counted line input", function()
    local world = pair(false)
    local ended = world.checkpoints[#world.checkpoints]
    assert(ended.fields.inputSkips == 97 and ended.fields.commandSkips == 0 and ended.fields.pageFound == 0
        and ended.fields.observation1 == "1:absent,none,none,none,input", "The end checkpoint lost the input path")
end)

-- Wake-up line skip of an arm with fastIntro: the real server harness and client driver over a queued channel.
-- world.page follows the same Dialogue.xaml double; world.onExecute is the native effect of the command.
local FIRST = "12339ba3-afe2-b203-e564-504f42ac198f"
local function lineWorld()
    local world = { now = 1000, host = ACTOR, profile = PROFILE, user = USER, player = 1, controlled = 1, timers = {},
        queue = {}, checkpoints = {}, errors = {}, observed = {}, defers = {}, active = true, executions = 0,
        gameState = "Running", authorized = true }
    world.instance = { DialogId = WAKE, ActiveDialog = { UUID = WakeUp.Resource, FileName = WakeUp.File },
        InitialDialogResourceUUID = WakeUp.InitialResource, CurrentNode = { UUID = FIRST } }
    world.entity = { DialogState = { DialogId = WAKE } }
    world.page = { IsVisible = true, Can = true, ShowAnswers = false, Selected = ACTOR }
    local channels, side = {}, "client"
    Ext = {
        Require = function(path) return dofile(ROOT .. path) end,
        Net = { CreateChannel = function(mod, name)
            assert(mod == MOD and name == "IntroLineSkip")
            local value, own = {}, side
            function value:SetHandler(handler) self.Handler = handler end
            function value:SendToClient(message, user)
                assert(own == "server" and user == USER)
                if world.sendFails then error("line-skip-network-unavailable") end
                world.queue[#world.queue + 1] = { To = "client", Message = copy(message) }
            end
            function value:SendToServer(message)
                assert(own == "client")
                world.queue[#world.queue + 1] = { To = "server", Message = copy(message) }
            end
            channels[own] = value
            return value
        end },
        Timer = timers(world),
        Utils = { GetGameState = function() return world.gameState end,
            GetDialogManager = function() return { Dialogs = { [WAKE] = world.instance } } end },
        Entity = { Get = function(actor)
            assert(actor == ACTOR)
            return side == "client" and world.clientEntity or world.entity
        end }
    }
    nativeDoubles(world)
    local Line = dofile(ROOT .. "IntroLineSkipProtocol.lua")
    world.Line = Line
    local command = {
        CanExecute = function(_, parameter) assert(parameter == nil); return world.page.Can end,
        Execute = function(_, parameter)
            assert(parameter == nil and not world.page.ShowAnswers and world.page.IsVisible, "The command ran on a closed gate")
            world.executions = world.executions + 1
            if world.executeThrows then error("native Execute failed") end
        end
    }
    dofile(ROOT .. "Client/IntroLineSkipDriver.lua").Install({
        Authorize = function() return world.authorized end,
        Read = function(object, key) if object ~= nil then return object[key] end end,
        TypeName = function(object) return object and object.Type end,
        Widgets = function()
            world.probes = (world.probes or 0) + 1
            if world.onProbe then world.onProbe(world.probes) end
            if world.page.Missing then return {} end
            return { { Type = "ls.UIWidget", Name = "Dialogue", IsVisible = world.page.IsVisible, VisualChildrenCount = 0,
                DataContext = { Type = "gui::DCDialogue", SelectorSkipCommand = command, CurrentPlayer = { SelectedCharacter = {
                    EntityUUID = world.page.Selected, PlayerCharacterProperties = { IsSelectedCharacter = true,
                        ActiveDialogue = { ShowAnswers = world.page.ShowAnswers } } } } } } }
        end,
        Root = function() return nil end
    })
    side = "server"
    world.module = dofile(ROOT .. "Server/IntroLineSkipHarness.lua")
    world.context = {}
    function world.context:Defer(callback) world.defers[#world.defers + 1] = callback end
    function world.context:Error(code, message)
        world.errors[#world.errors + 1] = { code = code, message = message }
        world.active = false
        for _, callback in ipairs(world.defers) do callback() end
    end
    function world.context:Checkpoint(phase, fields) dofile('lua-tests/fixtures/harness-context.lua').Checkpoint(self, phase, fields)
        world.checkpoints[#world.checkpoints + 1] = { phase = phase, fields = copy(fields) }
        return world.active
    end
    world.request = { version = 1, runId = "run-line-skip", scenarioId = "example.new-campaign", actorUuid = ACTOR,
        profileUuid = PROFILE, dialogId = WAKE, resourceUuid = WakeUp.Resource, initialResourceUuid = WakeUp.InitialResource,
        nodeUuid = FIRST, sequence = 1, deadlineEpochMs = 121000 }
    function world.start()
        return world.module.Start(world.context, world.request, function() return world.active end,
            function(result) world.observed[#world.observed + 1] = copy(result) end)
    end
    -- Delivers queued messages, running each side's code with that side's entity view.
    function world.deliver()
        while #world.queue > 0 do
            local item = table.remove(world.queue, 1)
            if world.intercept then world.intercept(item) end
            if item.To == "client" then side = "client"; channels.client.Handler(item.Message); side = "server"
            elseif not item.Dropped then channels.server.Handler(item.Message, item.User or USER) end
        end
    end
    function world.settle(ms)
        world.deliver()
        for _ = 1, (ms or 4000) // 250 do
            side = "client"; advance(world, 250); side = "server"
            world.deliver()
        end
    end
    function world.last() return world.checkpoints[#world.checkpoints] end
    return world
end

test("line skip: a ready page executes its command once and reports the reading that allowed it", function()
    local world = lineWorld(); world.start(); world.settle()
    local ended = world.last()
    assert(world.executions == 1 and #world.errors == 0 and #world.observed == 1 and world.observed[1].Executed == true)
    assert(world.checkpoints[1].phase == "created-avatar-intro-line-skip-requested" and #world.checkpoints == 2
        and world.checkpoints[1].fields.nodeUuid == FIRST and world.checkpoints[1].fields.sequence == 1)
    assert(ended.phase == "created-avatar-intro-line-skip-ended" and ended.fields.executed == true
        and ended.fields.reason == "executed" and ended.fields.probes == 1 and ended.fields.elapsedMs == 0
        and ended.fields.observation == "visible,present,true,false", "The end checkpoint lost its evidence")
    world.settle(15000)
    assert(world.executions == 1 and #world.errors == 0, "A settled line skip acted or failed later")
    -- The next request is a new sequence; a repeated one is ignored by the client and fails as unreported.
    world.request.sequence = 2; world.start(); world.settle()
    assert(world.executions == 2 and #world.observed == 2)
    world.start(); world.settle(11000)
    assert(world.executions == 2 and world.errors[1].message:find("intro-line-skip-unreported", 1, true))
end)

test("line skip: it waits for the page, the replicated instance and the running state within its probes", function()
    for _, blocked in ipairs({ "missing", "hidden", "cannot", "unreadable", "foreign", "instance", "state" }) do
        local world = lineWorld()
        local function set(open)
            world.page.Missing = blocked == "missing" and not open or nil
            world.page.IsVisible = blocked ~= "hidden" or open
            world.page.Can = blocked ~= "cannot" or open
            world.page.ShowAnswers = false
            if blocked == "unreadable" and not open then world.page.ShowAnswers = nil end
            world.page.Selected = (blocked ~= "foreign" or open) and ACTOR or OTHER
            world.clientEntity = blocked == "instance" and not open and { DialogState = { DialogId = CRASH } } or nil
            world.gameState = (blocked ~= "state" or open) and "Running" or "Paused"
        end
        set(false); world.start(); world.settle(1000)
        assert(world.executions == 0 and #world.observed == 0, "The command ran while blocked: " .. blocked)
        set(true); world.settle(1000)
        assert(world.executions == 1 and world.observed[1].Executed == true and world.last().fields.probes == 6,
            "The skip did not resume after " .. blocked)
        local never = lineWorld()
        world = never; set(false); world.start(); world.settle(4000)
        assert(world.executions == 0 and #world.errors == 0 and world.observed[1].Executed == false
            and world.observed[1].Reason == "probe-budget" and world.last().fields.probes == world.Line.MaxProbes,
            "A closed page did not end as evidence: " .. blocked)
    end
end)

test("line skip: shown answers, a changed instance, lost authorization and a failed command never act twice", function()
    for reason, arrange in pairs({
        ["answers-shown"] = function(world) world.page.ShowAnswers = true end,
        ["dialog-changed"] = function(world)
            world.onProbe = function() world.clientEntity = { DialogState = { DialogId = WAKE + 1 } } end
        end,
        ["not-authorized"] = function(world) world.authorized = false end,
        ["command-error"] = function(world) world.executeThrows = true end,
    }) do
        local world = lineWorld(); arrange(world); world.start(); world.settle()
        assert(#world.errors == 0 and #world.observed == 1 and world.observed[1].Executed == false
            and world.observed[1].Reason == reason and world.executions == (reason == "command-error" and 1 or 0),
            "Wrong end for " .. reason .. ": " .. tostring(world.observed[1] and world.observed[1].Reason))
    end
    local world = lineWorld()
    world.page.Can, world.request.deadlineEpochMs = false, 3000
    world.start(); world.settle(2500)
    assert(world.observed[1].Reason == "deadline" and world.executions == 0, "The skip outlived its deadline")
end)

test("line skip: only the named line of the avatar's wake instance is offered to the client", function()
    for name, change in pairs({
        host = function(world) world.host = OTHER end, control = function(world) world.controlled = 0 end,
        player = function(world) world.player = 0 end, profile = function(world) world.profile = OTHER end,
        user = function(world) world.user = nil end, dialog = function(world) world.entity.DialogState.DialogId = CRASH end,
        resource = function(world) world.instance.ActiveDialog.UUID = Protocol.Resource end,
        file = function(world) world.instance.ActiveDialog.FileName = "other.lsj" end,
        initial = function(world) world.instance.InitialDialogResourceUUID = OTHER end,
        moved = function(world) world.instance.CurrentNode.UUID = WakeUp.Greeting end,
        greeting = function(world)
            world.instance.CurrentNode.UUID, world.request.nodeUuid = WakeUp.Greeting, WakeUp.Greeting
        end,
        answer = function(world) world.instance.CurrentNode.UUID, world.request.nodeUuid = WakeUp.Answer, WakeUp.Answer end,
        crash = function(world) world.request.resourceUuid = Protocol.Resource end,
        sequence = function(world) world.request.sequence = world.Line.MaxRequests + 1 end,
        expired = function(world) world.request.deadlineEpochMs = 1000 end,
        network = function(world) world.sendFails = true end,
    }) do
        local world = lineWorld(); change(world)
        assert(not pcall(world.start) and #world.queue == 0 and world.executions == 0, "An invalid line was offered: " .. name)
    end
end)

test("line skip: a malformed, foreign or missing report never counts as a skip", function()
    for name, change in pairs({
        executed = function(message) message.executed = false end,
        reason = function(message) message.reason = "stopped" end,
        probes = function(message) message.probes = 13 end,
        observation = function(message) message.observation = "hidden,present,true,false" end,
        status = function(message) message.status = "started" end,
        failed = function(message) message.status, message.errorCode = "failed", "native" end,
    }) do
        local world = lineWorld()
        world.intercept = function(item) if item.To == "server" then change(item.Message) end end
        world.start(); world.settle()
        assert(#world.observed == 0 and #world.errors == 1 and world.errors[1].code == "created-avatar-intro-line-skip-failed",
            "A bad report was accepted: " .. name)
    end
    for name, change in pairs({
        node = function(item) item.Message.nodeUuid = WakeUp.Terminal end,
        sequence = function(item) item.Message.sequence = 2 end,
        user = function(item) item.User = USER + 1 end,
        dropped = function(item) item.Dropped = true end,
    }) do
        local world = lineWorld()
        world.intercept = function(item) if item.To == "server" then change(item) end end
        world.start(); world.settle(9000)
        assert(#world.observed == 0 and #world.errors == 0, "A foreign report settled the request: " .. name)
        world.settle(2000)
        assert(world.errors[1].message:find("intro-line-skip-unreported", 1, true), "A lost report did not fail: " .. name)
    end
    local world = lineWorld(); world.start(); world.active = false
    for _, callback in ipairs(world.defers) do callback() end
    world.settle(12000)
    assert(#world.errors == 0 and #world.observed == 0, "A finished run accepted or awaited a line report")
end)

if #failures > 0 then error(table.concat(failures, "\n\n"), 0) end
print("BG3 intro cinematic skip server tests passed (" .. tested .. " cases)")
