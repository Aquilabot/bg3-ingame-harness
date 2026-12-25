ModuleUUID = "41d551b8-e0c1-4c12-8a29-1be03b5f9054"
local ROOT = "mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/"
local Protocol = dofile(ROOT .. "IntroWakeUpProtocol.lua")
local ACTOR = "11111111-2222-4333-8444-555555555555"
local PROFILE = "66666666-7777-4888-8999-aaaaaaaaaaaa"
local OTHER = "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff"
local USER = 65537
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

local function environment()
    local state = { now = 1000, active = true, host = ACTOR, profile = PROFILE, user = USER,
        player = 1, controlled = 1, sent = {}, checkpoints = {}, defers = {}, errors = {}, ready = 0 }
    state.entity = { DialogState = { DialogId = 3 } }
    state.instance = { DialogId = 3, ActiveDialog = { UUID = Protocol.Resource, FileName = Protocol.File },
        InitialDialogResourceUUID = Protocol.InitialResource, CurrentNode = { UUID = Protocol.Greeting },
        Speakers = { OTHER, ACTOR }, NodeSelection = {
            { Node = { UUID = Protocol.Alternative } }, { Node = { UUID = Protocol.Answer } }
        } }
    state.manager = { Dialogs = { [3] = state.instance } }
    local channel = {}
    function channel:SetHandler(handler) state.handler = handler end
    function channel:SendToClient(message, user)
        state.sent[#state.sent + 1] = { message = copy(message), user = user }
    end
    Ext = {
        Require = function(path) assert(path == "IntroWakeUpProtocol.lua"); return Protocol end,
        Timer = { ClockEpoch = function() return state.now / 1000 end },
        Net = { CreateChannel = function(mod, name)
            assert(mod == "41d551b8-e0c1-4c12-8a29-1be03b5f9054" and name == "IntroWakeUpHarness")
            return channel
        end },
        Entity = { Get = function(actor) assert(actor == ACTOR); return state.entity end,
            HandleToUuid = function(handle)
                if state.handleReadFails then error("speaker read failed") end
                return handle
            end },
        Utils = { GetDialogManager = function() return state.manager end }
    }
    Mods = { BG3InGameHarness = { EntityIdentity = { Equals = function(left, right)
        return type(left) == "string" and type(right) == "string" and left:lower() == right:lower()
    end } } }
    Osi = { GetHostCharacter = function() return state.host end,
        IsPlayer = function(actor) assert(actor == ACTOR); return state.player end,
        IsControlled = function(actor) assert(actor == ACTOR); return state.controlled end,
        GetReservedUserID = function(actor) assert(actor == ACTOR); return state.user end,
        GetUserProfileID = function(user) assert(user == state.user); return state.profile end }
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
        state.checkpoints[#state.checkpoints + 1] = { phase = phase, fields = copy(fields) }
        if state.onCheckpoint then state.onCheckpoint(phase) end
        if phase == state.failedCheckpoint then
            self:Error("checkpoint-write-failed", "Could not persist " .. phase)
            return false
        end
        return state.active
    end
    state.request = { version = 1, runId = "run-wakeup", scenarioId = "example.new-campaign",
        actorUuid = ACTOR, profileUuid = PROFILE, dialogId = 3, resourceUuid = Protocol.Resource,
        initialResourceUuid = Protocol.InitialResource, answerUuid = Protocol.Answer, deadlineEpochMs = 21000 }
    state.module = dofile(ROOT .. "Server/IntroWakeUpHarness.lua")
    function state.start()
        return state.module.Start(state.context, state.request, function() return state.active end,
            function() state.ready = state.ready + 1 end)
    end
    function state.reply(status, overrides, user, remove)
        local reply = Protocol.Message(state.request, "select-wakeup-answer")
        reply.status = status
        if status == "executed" then reply.executed = true end
        for key, value in pairs(overrides or {}) do reply[key] = value end
        for _, key in ipairs(remove or {}) do reply[key] = nil end
        state.handler(reply, user or USER)
    end
    function state.expectFailure(fragment, expectedMessages)
        assert(state.ready == 0, "A failed exchange resumed the scenario")
        assert(#state.sent == (expectedMessages or 1), "A failed exchange dispatched an extra command")
        assert(#state.errors == 1 and state.errors[1].message:find(fragment, 1, true),
            "Expected one failure containing " .. fragment)
        state.reply("ready"); state.reply("executed")
        assert(#state.errors == 1 and state.ready == 0 and #state.sent == (expectedMessages or 1),
            "Late replies changed a failed exchange")
    end
    return state
end

test("correlated request grants once and resumes only after execution", function()
    local state = environment(); state.start()
    assert(#state.sent == 1 and state.sent[1].user == USER
        and state.sent[1].message.operation == "select-wakeup-answer")
    assert(Protocol.Same(state.sent[1].message, state.request))
    state.reply("executed")
    assert(state.ready == 0 and #state.sent == 1, "Execution before authorization was accepted")
    state.reply("ready")
    assert(#state.sent == 2 and state.sent[2].user == USER
        and state.sent[2].message.operation == "execute-wakeup-answer" and state.ready == 0)
    assert(Protocol.Same(state.sent[2].message, state.request))
    state.reply("ready")
    assert(#state.sent == 2, "Duplicate readiness repeated Execute authorization")
    state.reply("executed")
    assert(state.ready == 1 and #state.errors == 0 and #state.checkpoints == 3)
    assert(state.checkpoints[1].phase == "created-avatar-intro-answer-request"
        and state.checkpoints[2].phase == "created-avatar-intro-answer-authorized"
        and state.checkpoints[3].phase == "created-avatar-intro-answer-executed"
        and state.checkpoints[3].fields.executed == true)
    for _, checkpoint in ipairs(state.checkpoints) do
        assert(checkpoint.fields.actor == ACTOR and checkpoint.fields.dialogId == 3
            and checkpoint.fields.answerUuid == Protocol.Answer)
    end
    state.reply("executed"); state.reply("ready")
    assert(state.ready == 1 and #state.sent == 2 and #state.checkpoints == 3)
end)

test("wrong correlation, phase, operation or sender is ignored", function()
    local state = environment(); state.start()
    for _, key in ipairs(Protocol.Identity) do
        local wrong = type(state.request[key]) == "number" and state.request[key] + 1 or "different"
        state.reply("ready", { [key] = wrong })
        state.reply("ready", nil, nil, { key })
    end
    state.reply("ready", nil, USER + 1)
    state.reply("ready", { operation = "execute-wakeup-answer" })
    state.reply("unknown"); state.reply("executed")
    state.handler(nil, USER); state.handler(false, USER); state.handler("ready", USER)
    assert(#state.sent == 1 and #state.checkpoints == 1 and #state.errors == 0 and state.ready == 0)
    state.reply("ready"); state.reply("executed")
    assert(state.ready == 1, "Ignored messages invalidated the correlated exchange")
end)

local nativeChanges = {
    { "host", function(s) s.host = OTHER end, "wakeup-avatar-changed" },
    { "player", function(s) s.player = 0 end, "wakeup-avatar-changed" },
    { "control", function(s) s.controlled = 0 end, "wakeup-avatar-changed" },
    { "profile", function(s) s.profile = OTHER end, "wakeup-profile-changed" },
    { "user", function(s) s.user = USER + 1 end, "wakeup-user-changed" },
    { "missing user", function(s) s.user = nil end, "wakeup-profile-changed" },
    { "entity", function(s) s.entity = nil end, "wakeup-dialogue-changed" },
    { "dialogue id", function(s) s.entity.DialogState.DialogId = 4 end, "wakeup-dialogue-changed" },
    { "manager", function(s) s.manager = nil end, "wakeup-dialogue-changed" },
    { "instance", function(s) s.manager.Dialogs[3] = nil end, "wakeup-dialogue-changed" },
    { "instance id", function(s) s.instance.DialogId = 4 end, "wakeup-dialogue-changed" },
    { "resource", function(s) s.instance.ActiveDialog.UUID = OTHER end, "wakeup-dialogue-changed" },
    { "path", function(s) s.instance.ActiveDialog.FileName = "another.lsj" end, "wakeup-dialogue-changed" },
    { "initial resource", function(s) s.instance.InitialDialogResourceUUID = OTHER end, "wakeup-dialogue-changed" },
    { "greeting", function(s) s.instance.CurrentNode.UUID = Protocol.Terminal end, "wakeup-dialogue-changed" },
    { "missing speakers", function(s) s.instance.Speakers = nil end, "wakeup-native-state-unavailable" },
    { "foreign speakers", function(s) s.instance.Speakers = { OTHER } end, "wakeup-speaker-changed" },
    { "duplicate actor", function(s) s.instance.Speakers = { ACTOR, ACTOR } end, "wakeup-speaker-changed" },
    { "unknown speaker", function(s) s.instance.Speakers = { ACTOR, false } end, "wakeup-speaker-unavailable" },
    { "speaker read failure", function(s) s.handleReadFails = true end, "speaker read failed" },
    { "speaker limit", function(s)
        s.instance.Speakers = { ACTOR }
        for index = 2, 33 do s.instance.Speakers[index] = OTHER end
    end, "wakeup-speaker-limit" },
    { "missing answers", function(s) s.instance.NodeSelection = nil end, "wakeup-native-state-unavailable" },
    { "empty answers", function(s) s.instance.NodeSelection = {} end, "wakeup-answer-set-unavailable" },
    { "missing alternative", function(s) s.instance.NodeSelection = { { Node = { UUID = Protocol.Answer } } } end,
        "wakeup-answer-set-unavailable" },
    { "duplicate answer", function(s) s.instance.NodeSelection[1].Node.UUID = Protocol.Answer end,
        "wakeup-answer-set-changed" },
    { "foreign answer", function(s) s.instance.NodeSelection[1].Node.UUID = OTHER end, "wakeup-answer-set-changed" },
    { "missing node", function(s) s.instance.NodeSelection[1] = {} end, "wakeup-answer-set-changed" },
    { "extra answer", function(s) s.instance.NodeSelection[3] = { Node = { UUID = OTHER } } end,
        "wakeup-answer-set-changed" }
}
for _, change in ipairs(nativeChanges) do
    test("ready rejects changed " .. change[1], function()
        local state = environment(); state.start(); change[2](state); state.reply("ready")
        state.expectFailure(change[3])
    end)
end

for _, phase in ipairs({ "request", "authorized", "executed" }) do
    test("expiry during " .. phase .. " checkpoint blocks the next action", function()
        local state = environment()
        state.onCheckpoint = function(value)
            if value == "created-avatar-intro-answer-" .. phase then state.now = state.request.deadlineEpochMs end
        end
        if phase == "request" then
            local ok, failure = pcall(state.start)
            assert(not ok and tostring(failure):find("wakeup-request-expired", 1, true))
            assert(#state.sent == 0 and state.ready == 0)
        else
            state.start(); state.reply("ready")
            if phase == "executed" then state.reply("executed") end
            state.expectFailure(phase == "authorized" and "wakeup-authorization-expired" or "wakeup-execution-expired",
                phase == "authorized" and 1 or 2)
        end
    end)
    test("failed " .. phase .. " checkpoint blocks the next action", function()
        local state = environment(); state.failedCheckpoint = "created-avatar-intro-answer-" .. phase
        state.start()
        if phase ~= "request" then state.reply("ready") end
        if phase == "executed" then state.reply("executed") end
        state.expectFailure("Could not persist", phase == "request" and 0 or phase == "authorized" and 1 or 2)
    end)
    test("cleanup during " .. phase .. " checkpoint prevents continuation", function()
        local state = environment()
        state.onCheckpoint = function(value)
            if value == "created-avatar-intro-answer-" .. phase then state.cleanup() end
        end
        state.start(); state.reply("ready"); state.reply("executed")
        assert(state.ready == 0 and #state.sent == (phase == "request" and 0 or phase == "authorized" and 1 or 2))
    end)
end

for _, phase in ipairs({ "request", "authorized" }) do
    for _, change in ipairs({ nativeChanges[1], nativeChanges[4], nativeChanges[5], nativeChanges[13], nativeChanges[26] }) do
        test("revalidates " .. change[1] .. " after " .. phase .. " persistence", function()
            local state = environment()
            state.onCheckpoint = function(value)
                if value == "created-avatar-intro-answer-" .. phase then change[2](state) end
            end
            if phase == "request" then
                local ok = pcall(state.start)
                assert(not ok and #state.sent == 0 and state.ready == 0,
                    "Changed native identity was dispatched after persisting request")
            else
                state.start(); state.reply("ready")
                state.expectFailure(change[3])
            end
        end)
    end
end

test("already expired or inactive request never dispatches", function()
    for _, condition in ipairs({ "expired", "inactive" }) do
        local state = environment()
        if condition == "expired" then state.now = state.request.deadlineEpochMs else state.active = false end
        local ok, failure = pcall(state.start)
        assert(not ok and tostring(failure):find("wakeup-request-expired", 1, true)
            and #state.sent == 0 and state.ready == 0)
    end
end)

for _, phase in ipairs({ "ready", "executed" }) do
    test("deadline is exclusive for " .. phase .. " reply", function()
        local state = environment(); state.start()
        if phase == "executed" then state.reply("ready") end
        state.now = state.request.deadlineEpochMs; state.reply(phase)
        state.expectFailure("wakeup-reply-expired", phase == "ready" and 1 or 2)
    end)
end

for _, proof in ipairs({ "missing", "false", "numeric", "text" }) do
    test("executed acknowledgement requires boolean proof: " .. proof, function()
        local state = environment(); state.start(); state.reply("ready")
        local values = { ["false"] = false, numeric = 1, text = "true" }
        state.reply("executed", proof ~= "missing" and { executed = values[proof] } or nil,
            nil, proof == "missing" and { "executed" } or nil)
        state.expectFailure("wakeup-execution-not-proven", 2)
    end)
end

test("cleanup removes pending exchange and late messages cannot resume it", function()
    for _, granted in ipairs({ false, true }) do
        local state = environment(); state.start()
        if granted then state.reply("ready") end
        local count = #state.sent
        state.cleanup(); state.reply("ready"); state.reply("executed"); state.reply("failed")
        assert(#state.sent == count and #state.errors == 0 and state.ready == 0)
        state.active = true; state.request.runId = "run-wakeup-next"; state.start()
        assert(#state.sent == count + 1, "Cleanup retained the old request")
        state.reply("executed", { runId = "run-wakeup" })
        assert(state.ready == 0)
    end
end)

test("a second pending exchange is rejected without dispatch", function()
    local state = environment(); state.start()
    local ok, failure = pcall(state.start)
    assert(not ok and tostring(failure):find("wakeup-request-already-active", 1, true) and #state.sent == 1)
end)

test("client failure is bounded and terminal", function()
    local state = environment(); state.start(); state.reply("failed", { errorCode = string.rep("x", 10000) })
    state.expectFailure("wakeup-client-failed: " .. string.rep("x", 512))
    assert(#state.errors[1].message <= 3500 and not state.errors[1].message:find(string.rep("x", 513), 1, true))
end)

test("protocol rejects malformed identifiers, fixed resources and numeric bounds", function()
    local state = environment()
    assert(Protocol.Validate(state.request))
    assert(not Protocol.Validate(nil) and not Protocol.Validate(false) and not Protocol.Validate("request"))
    local invalid = {
        { "version", 2 }, { "actorUuid", "actor" }, { "profileUuid", "profile" },
        { "dialogId", -1 }, { "dialogId", 1.5 }, { "dialogId", "3" }, { "dialogId", math.huge },
        { "deadlineEpochMs", 0 }, { "deadlineEpochMs", 1.5 }, { "deadlineEpochMs", math.huge },
        { "deadlineEpochMs", 0 / 0 }, { "deadlineEpochMs", 9007199254740992 },
        { "resourceUuid", OTHER }, { "initialResourceUuid", OTHER }, { "answerUuid", Protocol.Alternative },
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
end)

test("native dialogue accepts absolute or relative exact resource paths", function()
    for _, path in ipairs({ Protocol.File, "S:/common/Baldurs Gate 3/Data/" .. Protocol.File,
        (("S:/common/Baldurs Gate 3/Data/" .. Protocol.File):gsub("/", "\\")) }) do
        assert(Protocol.MatchesFile(path), "Valid resource path rejected: " .. path)
        local state = environment(); state.instance.ActiveDialog.FileName = path
        state.start(); state.reply("ready"); state.reply("executed")
        assert(state.ready == 1 and #state.errors == 0)
    end
    for _, path in ipairs({ "prefix" .. Protocol.File, Protocol.File .. ".other",
        "S:/common/Baldurs Gate 3/Data/" .. Protocol.File .. ".other", false, 1 }) do
        assert(not Protocol.MatchesFile(path), "Nonmatching resource path accepted")
        local state = environment(); state.start(); state.instance.ActiveDialog.FileName = path
        state.reply("ready"); state.expectFailure("wakeup-dialogue-changed")
    end
    assert(not Protocol.MatchesFile(nil))
end)

if #failures > 0 then error(table.concat(failures, "\n\n"), 0) end
print("BG3 intro wake-up server tests passed (" .. tested .. " cases)")
