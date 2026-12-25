ModuleUUID = "41d551b8-e0c1-4c12-8a29-1be03b5f9054"
local ROOT = "mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/"
local Protocol = dofile(ROOT .. "IntroWakeUpProtocol.lua")
local ACTOR, PROFILE = "11111111-2222-4333-8444-555555555555", "22222222-2222-4333-8444-555555555555"
local maximumCandidateCheckpointBytes
local maximumModelProbeBytes
local function encoded(value, depth)
    if type(value) == "string" then return string.format("%q", value) end
    if type(value) ~= "table" then return tostring(value) end
    depth = depth or 0
    local fields, keys = {}, {}
    for key in pairs(value) do keys[#keys + 1] = key end
    table.sort(keys)
    for _, key in ipairs(keys) do
        fields[#fields + 1] = string.rep("    ", depth + 1) .. string.format("%q", key) .. ": " .. encoded(value[key], depth + 1)
    end
    return "{\n" .. table.concat(fields, ",\n") .. "\n" .. string.rep("    ", depth) .. "}"
end
local function environment()
    local env = { Now = 1000, Allowed = true, Replies = {}, Files = {}, Records = {}, Timers = {}, Executions = 0 }
    local function visual(kind, fields, children)
        fields = fields or {}; fields.Type = kind; fields.IsVisible = true
        children = children or {}; fields.VisualChildrenCount = #children
        fields.VisualChild = function(_, index) return children[index] end
        return fields
    end
    local officialText = { "<i>Check yourself for injuries.</i>", "<i>Orient yourself - where did you land?</i>" }
    env.OfficialText = officialText
    env.Answers = {}
    for index, body in ipairs(officialText) do
        env.Answers[index] = { Type = "gui::VMDialogueAnswer", AnswerIdx = index - 1, Enabled = true, BodyText = body,
            CtxAnswer = { Type = "ls.VMContextTransString", Text = "[1]" } }
    end
    env.Dialogue = { ShowAnswers = true, Answers = env.Answers }
    env.Character = { EntityUUID = ACTOR, PlayerCharacterProperties = { IsSelectedCharacter = true, ActiveDialogue = env.Dialogue } }
    env.Command = {
        CanExecute = function(_, value) assert(value == env.Answers[1]); return not env.BlockCommand end,
        Execute = function(_, value)
            assert(value == env.Answers[1], "Must pass the exact native answer object")
            env.Executions = env.Executions + 1
            if env.CloseOnExecute then env.Entity.DialogState = nil end
            if env.ExecuteThrows then error("Native Execute failed after invocation") end
        end
    }
    env.Texts, env.Buttons = {}, {}
    for index, text in ipairs(officialText) do
        env.Texts[index] = visual("TextBlock", { Name = "AnswerText", Text = text })
        env.Buttons[index] = visual("ls.LSButton", { DataContext = env.Answers[index], Command = env.Command,
            CommandParameter = env.Answers[index], IsEnabled = true }, { env.Texts[index] })
    end
    env.Context = { Type = "gui::DCDialogue", CurrentPlayer = { SelectedCharacter = env.Character }, SelectAnswerCommand = env.Command }
    env.Page = visual("ls.UIWidget", { Name = "Dialogue", DataContext = env.Context }, env.Buttons)
    env.Root = visual("Canvas", {}, { env.Page })
    env.Entity = { DialogState = { DialogId = 8 } }
    local channel = {}
    function channel:SetHandler(callback) env.Handler = callback end
    function channel:SendToServer(message) env.Replies[#env.Replies + 1] = message end
    Ext = {
        Require = function(path) return dofile(ROOT .. path) end,
        Net = { CreateChannel = function(_, name) assert(name == "IntroWakeUpHarness"); return channel end },
        Timer = { ClockEpoch = function() return env.Now / 1000 end,
            WaitForRealtime = function(delay, callback) env.Timers[#env.Timers + 1] = { Delay = delay, Callback = callback }; return #env.Timers end,
            Cancel = function(id) env.Timers[id] = false end },
        Utils = { GetGameState = function() return "Running" end },
        Entity = { Get = function(actor) assert(actor == ACTOR); return env.Entity end },
        UI = { GetRoot = function() return env.Root end },
        Loca = { GetTranslatedString = function(handle, fallback)
            if env.MissingTranslation then return fallback end
            if env.AmbiguousTranslation then return "Same" end
            if handle == Protocol.Handle then return officialText[1] end
            assert(handle == Protocol.AlternativeHandle); return officialText[2]
        end },
        Json = { Stringify = function(record)
            env.Records[#env.Records + 1] = record
            return encoded(record)
        end },
        IO = { SaveFile = function(path, value)
            local record = env.Records[#env.Records]
            if env.OnWrite then env.OnWrite(record) end
            if env.FailWrite == record.phase then return false end
            env.Files[path] = value; return true
        end, LoadFile = function(path)
            if env.ModelProbeReadMismatch and path:find("intro-wakeup-models-", 1, true) then return "incomplete" end
            return env.Files[path]
        end }
    }
    local ui = { Authorize = function() return env.Allowed end,
        Read = function(object, name)
            if object == nil then return nil end
            local indexed, value = pcall(function() return object[name] end)
            if indexed and value ~= nil then return value end
            local ok, fallback = pcall(function() return object:GetProperty(name) end)
            if ok then return fallback end
        end,
        TypeName = function(value) return value and value.Type end, Widgets = function() return env.Widgets or { env.Page } end }
    env.Request = { version = 1, operation = "select-wakeup-answer", runId = "run-wakeup-driver", scenarioId = "example.new-campaign",
        actorUuid = ACTOR, profileUuid = PROFILE, dialogId = 8, resourceUuid = Protocol.Resource,
        initialResourceUuid = Protocol.InitialResource, answerUuid = Protocol.Answer, deadlineEpochMs = 21000 }
    dofile(ROOT .. "Client/IntroWakeUpDriver.lua").Install(ui)
    function env.Start() env.Handler(env.Request) end
    function env.Grant(overrides)
        local message = Protocol.Message(env.Request, "execute-wakeup-answer")
        for key, value in pairs(overrides or {}) do message[key] = value end
        env.Handler(message)
    end
    function env.Poll()
        for index, timer in pairs(env.Timers) do
            if timer then env.Timers[index] = false; env.Now = env.Now + timer.Delay; timer.Callback(); return end
        end
        error("No client timer")
    end
    return env
end

do
    local env = environment(); env.Start()
    assert(#env.Replies == 1 and env.Replies[1].status == "ready" and env.Executions == 0)
    for _, wrong in ipairs({ { actorUuid = PROFILE }, { runId = "other" }, { scenarioId = "other" }, { dialogId = 9 },
        { deadlineEpochMs = 21001 }, { answerUuid = Protocol.Alternative }, { profileUuid = ACTOR } }) do
        env.Grant(wrong); assert(env.Executions == 0)
    end
    env.Grant(); env.Grant(); env.Start()
    assert(env.Executions == 1 and #env.Replies == 2 and env.Replies[2].status == "executed" and env.Replies[2].executed)
    assert(#env.Records == 4 and env.Records[3].phase == "before-execute" and env.Records[4].phase == "after-execute")
    for _, timer in pairs(env.Timers) do assert(timer == false, "Successful driver left a producer") end
end

for _, failure in ipairs({ "actor", "dialog-id", "text", "alternative-text", "answer-count", "answer-order", "replacement", "answer-model",
    "binding", "ambiguous-page", "missing-translation", "ambiguous-translation", "expired", "revoked", "tree-error",
    "before-write", "write-expired", "write-replaced", "native-throws", "after-write" }) do
    local env = environment(); env.Start()
    if failure == "actor" then env.Character.EntityUUID = PROFILE
    elseif failure == "dialog-id" then env.Entity.DialogState.DialogId = 9
    elseif failure == "text" then env.Answers[1].BodyText = "Another answer"
    elseif failure == "alternative-text" then env.Answers[2].BodyText = "Another alternative"
    elseif failure == "answer-model" then env.Answers[1].Type = "OtherAnswerModel"
    elseif failure == "answer-count" then env.Answers[3] = { AnswerIdx = 2 }
    elseif failure == "answer-order" then env.Answers[1].AnswerIdx = 1
    elseif failure == "replacement" then
        local replacement = {}
        for name, value in pairs(env.Answers[1]) do replacement[name] = value end
        env.Answers[1] = replacement; env.Buttons[1].DataContext = replacement
    elseif failure == "binding" then env.Buttons[1].DataContext = env.Answers[2]
    elseif failure == "ambiguous-page" then
        env.Root.VisualChildrenCount = 2
        env.Root.VisualChild = function(_, index)
            if index == 1 then return env.Page end
            return { Type = "ls.UIWidget", Name = "Dialogue", IsVisible = true, DataContext = env.Context, VisualChildrenCount = 0 }
        end
    elseif failure == "missing-translation" then env.MissingTranslation = true
    elseif failure == "ambiguous-translation" then env.AmbiguousTranslation = true
    elseif failure == "expired" then env.Now = 21000
    elseif failure == "revoked" then env.Allowed = false
    elseif failure == "tree-error" then env.Root.VisualChildrenCount = 513
    elseif failure == "before-write" then env.FailWrite = "before-execute"
    elseif failure == "write-expired" then env.OnWrite = function(record) if record.phase == "before-execute" then env.Now = 21000 end end
    elseif failure == "write-replaced" then env.OnWrite = function(record)
        if record.phase == "before-execute" then
            local replacement = {}
            for name, value in pairs(env.Answers[1]) do replacement[name] = value end
            env.Answers[1] = replacement; env.Buttons[1].DataContext = replacement
        end
    end
    elseif failure == "native-throws" then env.ExecuteThrows = true
    elseif failure == "after-write" then env.FailWrite = "after-execute" end
    env.Grant(); env.Grant(); env.Start()
    local invoked = failure == "native-throws" or failure == "after-write"
    assert(env.Executions == (invoked and 1 or 0), "Unexpected native invocation for " .. failure)
    assert(env.Replies[#env.Replies].status == "failed", "Failure did not stop driver: " .. failure)
    for _, timer in pairs(env.Timers) do assert(timer == false, "Failure retained a producer: " .. failure) end
end

do
    local env = environment(); env.Dialogue.ShowAnswers = false; env.Start()
    assert(#env.Replies == 0)
    assert(#env.Records == 1 and env.Records[1].observation.reason == "answers-not-visible")
    for _ = 1, 4 do env.Poll() end
    assert(#env.Records == 1, "Repeated readiness wrote duplicate observations")
    env.Dialogue.ShowAnswers = true; env.Poll()
    assert(env.Replies[1].status == "ready")
    env.Grant(); assert(env.Executions == 1)
end

do
    local env = environment(); env.FailWrite = "readiness-changed"; env.Start(); env.Grant()
    assert(env.Executions == 0 and env.Replies[#env.Replies].status == "failed",
        "A missing readiness artifact allowed a native answer")
end

do
    local env = environment(); env.Dialogue.ShowAnswers = false; env.Start()
    for index = 1, 30 do
        env.Dialogue.ShowAnswers = index % 2 == 1
        env.Poll()
        if env.Replies[#env.Replies] and env.Replies[#env.Replies].status == "failed" then break end
    end
    env.Grant()
    assert(env.Executions == 0 and #env.Records <= 16 and env.Replies[#env.Replies].status == "failed",
        "Changing readiness exhausted the reserved Execute capacity without stopping")
end

do
    local env = environment(); env.Start(); env.Now = env.Request.deadlineEpochMs; env.Poll()
    env.Grant(); assert(env.Executions == 0 and env.Replies[#env.Replies].status == "failed")
end

do
    local env = environment(); env.CloseOnExecute = true; env.Start(); env.Grant()
    assert(env.Executions == 1 and env.Replies[#env.Replies].status == "executed",
        "A successful native answer that closes its dialog lost its acknowledgement")
    assert(env.Records[#env.Records].phase == "after-execute" and env.Records[#env.Records].executed)
end

for _, gate in ipairs({ "text-hidden", "button-hidden", "model-disabled", "button-type", "ownership", "context-wrapper", "text-name" }) do
    local env = environment()
    if gate == "text-hidden" then env.Texts[1].IsVisible = false
    elseif gate == "button-hidden" then env.Buttons[1].IsVisible = false
    elseif gate == "model-disabled" then env.Answers[1].Enabled = false
    elseif gate == "button-type" then env.Buttons[1].Type = "gui::OtherButton"
    elseif gate == "ownership" then env.Widgets = { env.Texts[1], env.Texts[2], env.Page }
    elseif gate == "context-wrapper" then
        env.Buttons[1].DataContext = setmetatable({ Type = "gui::VMDialogueAnswer" }, { __tostring = function() return "Noesis::BaseObject (0x1234)" end })
        setmetatable(env.Answers[1], { __tostring = function() return "Noesis::BaseComponent (0x1234)" end })
    elseif gate == "text-name" then env.Texts[1].Name = "OtherAnswerName" end
    env.Start(); env.Grant()
    assert(env.Executions == 0, "Diagnostic relaxed the acceptance gate: " .. gate)
    local observation = env.Records[#env.Records].observation
    assert(observation.bindingReadErrors == 0 and observation.answerTextCandidates >= 1,
        "Diagnostic lost native candidates: " .. gate)
    if gate == "text-hidden" then assert(observation.candidate1Visible == true and observation.candidate2Visible == false)
    elseif gate == "button-hidden" then assert(observation.candidate1ButtonVisible == false)
    elseif gate == "model-disabled" then assert(observation.answer1Enabled == false)
    elseif gate == "button-type" then assert(not observation.candidate1ExactButtonType and observation.candidate1ButtonType == "gui::OtherButton")
    elseif gate == "ownership" then assert(not observation.candidate1Owned and not observation.candidate1OwnedKey)
    elseif gate == "context-wrapper" then assert(not observation.matched1)
    else assert(observation.answerTextCandidates == 1 and observation.answerNamedElements:find("OtherAnswerName", 1, true)) end
end

do
    local env = environment()
    local extra = {}
    for index = 1, 8 do
        extra[index] = { Type = string.rep("T", 500), Name = "AnswerText", IsVisible = false,
            Text = string.rep("X", 5000), VisualChildrenCount = 0 }
    end
    local original = env.Page.VisualChild
    env.Page.VisualChildrenCount = 10
    env.Page.VisualChild = function(_, index) return index <= 2 and original(env.Page, index) or extra[index - 2] end
    env.Start(); env.Grant()
    assert(env.Executions == 1, "Bounded diagnostic changed valid native acceptance")
    for _, record in ipairs(env.Records) do
        local observation = record.observation
        assert(observation.bindingCandidatesTruncated and observation.answerTextCandidates == 10)
        assert(observation.candidate4Type == nil and #encoded(record) <= 8192,
            "Candidate diagnostic exceeded the artifact bound")
        for _, value in pairs(observation) do
            assert(type(value) == "boolean" or type(value) == "number" or type(value) == "string", "Diagnostic retained a native object")
        end
    end
end

do
    local env = environment()
    env.Request.runId, env.Request.scenarioId = string.rep("r", 128), string.rep("s", 128)
    env.Now, env.Request.deadlineEpochMs = 1790700000000, 9007199254740991
    local function longKey(object, prefix)
        setmetatable(object, { __tostring = function() return prefix .. string.rep('"\\', 2000) end })
    end
    longKey(env.Page, "page"); longKey(env.Command, "command")
    env.Command.Type = string.rep('"\\', 2000)
    for index, answer in ipairs(env.Answers) do
        longKey(answer, "answer" .. index)
        answer.CtxAnswer = string.rep('"\\', 2000)
        env.OfficialText[index] = tostring(index) .. string.rep('"\\', 2000)
        answer.BodyText = env.OfficialText[index]
    end
    env.Start()
    assert(env.Replies[1].status == "ready", "Long official text failed before the maximal capture")
    local children = {}
    for index = 1, 3 do
        local text = { Name = "AnswerText", Type = string.rep('"\\', 2000), Text = string.rep('"\\', 2000),
            IsVisible = true, VisualChildrenCount = 0 }
        local parameter = env.Answers[index] or { Type = string.rep('"\\', 2000) }
        if index == 3 then longKey(parameter, "thirdParameter") end
        local button = { Type = "OtherButton" .. string.rep('"\\', 2000), IsVisible = true, IsEnabled = false,
            Command = env.Command, CommandParameter = parameter, VisualChildrenCount = 1,
            VisualChild = function() return text end }
        longKey(button, "button" .. index)
        local top = button
        for depth = 1, 8 do
            local child = top
            top = { Type = string.rep('"\\', 2000), Name = string.rep('"\\', 2000), IsVisible = true,
                VisualChildrenCount = 1, VisualChild = function() return child end }
        end
        children[index] = top
    end
    env.Page.VisualChildrenCount = #children
    env.Page.VisualChild = function(_, index) return children[index] end
    env.Poll()
    assert(env.Executions == 0 and #env.Records == 3, "Oversized candidate metadata caused an action or diagnostic failure")
    local record = env.Records[3]
    assert(record.observation.reason == "native-answer-bindings-unavailable" and record.observation.answerTextCandidates == 3)
    for index = 1, 3 do
        local prefix = "candidate" .. index
        assert(#record.observation[prefix .. "Text"] == 96 and #record.observation[prefix .. "Ancestors"] == 96
            and #record.observation[prefix .. "ButtonKey"] == 48 and #record.observation[prefix .. "CommandType"] == 32,
            "Maximal candidate fields were not actually exercised")
    end
    assert(#record.observation.answer1Text == 96 and #record.observation.answer2Text == 96 and #record.nativeAnswerKey == 48,
        "Maximal candidate capture omitted the validated body or retained answer identity")
    maximumCandidateCheckpointBytes = #encoded(record)
    assert(maximumCandidateCheckpointBytes < 8192, "Maximal diagnostic exceeded the real formatted JSON budget")
end

for _, mode in ipairs({ "native-properties", "disabled", "missing-enabled", "missing-context", "unreadable-context", "missing-text" }) do
    local env = environment()
    local reads = {}
    local function exposeProperties(object, names)
        local values = {}
        for _, name in ipairs(names) do values[name], object[name] = object[name], nil end
        object.GetProperty = function(_, name)
            reads[name] = (reads[name] or 0) + 1
            if mode == "unreadable-context" and name == "DataContext" then error("Native context unreadable") end
            return values[name]
        end
        return values
    end
    for index, button in ipairs(env.Buttons) do
        local values = exposeProperties(button, { "DataContext" })
        local model = exposeProperties(env.Answers[index], { "Enabled", "BodyText" })
        -- Reproduce the native dependency-property reads without inferring defaults.
        button.IsEnabled, button.CommandParameter, env.Texts[index].Text = nil, nil, nil
        button.Command = { Type = "Noesis::ICommand" }
        if mode == "disabled" then model.Enabled = false end
        if mode == "missing-enabled" then model.Enabled = nil end
        if mode == "missing-context" then values.DataContext = nil end
        if mode == "missing-text" then model.BodyText = nil end
        setmetatable(env.Answers[index], { __eq = function(left, right)
            assert(type(left) ~= "nil" and type(right) ~= "nil", "Native equality received nil")
            return rawequal(left, right)
        end })
    end
    env.Start(); env.Grant()
    assert(reads.Enabled and reads.BodyText, "Driver bypassed native model GetProperty reads: " .. mode)
    if mode == "native-properties" then
        assert(env.Executions == 1 and env.Replies[#env.Replies].status == "executed")
        local observation = env.Records[1].observation
        assert(reads.DataContext and observation.answer1Enabled and observation.matched1 and observation.matched2
            and not observation.candidate1ParameterAvailable and not observation.candidate1CommandEquals
            and observation.candidate1ButtonEnabled == "unavailable")
    else
        assert(env.Executions == 0, "Unavailable or false native model value authorized Execute: " .. mode)
        local observation = env.Records[#env.Records].observation
        if mode == "missing-context" or mode == "unreadable-context" then
            assert(observation.candidate1ParameterAvailable == false and observation.candidate1ParameterEquals1 == false
                and observation.candidate1ParameterKey == "unavailable" and observation.bindingUnavailableReads > 0,
                "A missing native parameter was compared unsafely or lost its unavailable marker")
        elseif mode == "disabled" then assert(observation.answer1Enabled == false)
        elseif mode == "missing-enabled" then assert(observation.answer1Enabled == "unavailable") end
    end
end

for _, gate in ipairs({ "enabled-string", "enabled-number", "alternative-disabled", "markup-removed", "markup-added", "text-space",
    "can-execute-false", "can-execute-nil", "can-execute-throws", "third-owned-button" }) do
    local env = environment()
    if gate == "enabled-string" then env.Answers[1].Enabled = "true"
    elseif gate == "enabled-number" then env.Answers[1].Enabled = 1
    elseif gate == "alternative-disabled" then env.Answers[2].Enabled = false
    elseif gate == "markup-removed" then env.Answers[1].BodyText = "Check yourself for injuries."
    elseif gate == "markup-added" then env.Answers[1].BodyText = "<b>" .. env.Answers[1].BodyText .. "</b>"
    elseif gate == "text-space" then env.Answers[1].BodyText = env.Answers[1].BodyText .. " "
    elseif gate == "can-execute-false" then env.BlockCommand = true
    elseif gate == "can-execute-nil" then env.Command.CanExecute = function() return nil end
    elseif gate == "can-execute-throws" then env.Command.CanExecute = function() error("Native command unavailable") end
    else
        env.Page.VisualChildrenCount = 3
        env.Buttons[3] = { Type = "ls.LSButton", IsVisible = true, DataContext = env.Answers[1], VisualChildrenCount = 1,
            VisualChild = function() return { Type = "TextBlock", Name = "AnswerText", IsVisible = true, VisualChildrenCount = 0 } end }
    end
    env.Start(); env.Grant(); env.Grant()
    assert(env.Executions == 0, "Native VM acceptance ignored a failed guard: " .. gate)
    for _, reply in ipairs(env.Replies) do assert(reply.status ~= "ready", "Invalid VM emitted readiness: " .. gate) end
end

for _, changed in ipairs({ "model-disabled", "body-changed", "context-changed", "command-blocked" }) do
    local env = environment(); env.Start()
    env.OnWrite = function(record)
        if record.phase ~= "before-execute" then return end
        if changed == "model-disabled" then env.Answers[1].Enabled = false
        elseif changed == "body-changed" then env.Answers[1].BodyText = "Changed after authorization"
        elseif changed == "context-changed" then env.Buttons[1].DataContext = env.Answers[2]
        else env.BlockCommand = true end
    end
    env.Grant(); env.Grant()
    assert(env.Executions == 0 and env.Replies[#env.Replies].status == "failed",
        "Checkpoint IO bypassed the final native revalidation: " .. changed)
end

local function exposeProbeModels(env, propertyCount)
    local properties = {}
    for index = 1, propertyCount do
        properties[index] = { Name = tostring(index) .. string.rep('"\\', 50), ContentType = { Name = string.rep('"\\', 200) } }
    end
    for index, answer in ipairs(env.Answers) do
        local context = { Type = "ls.VMContextTransString" }
        answer.Type, answer.CtxAnswer = "gui::VMDialogueAnswer", context
        for _, model in ipairs({ answer, context }) do
            model.TypeInfo = function() return { Properties = properties } end
            model.GetProperty = function(_, name)
                for _, property in ipairs(properties) do if name == property.Name then return string.rep('"\\', 200) end end
            end
        end
        env.Buttons[index].DataContext = answer
    end
end

do
    local env = environment(); exposeProbeModels(env, 65)
    env.Request.runId, env.Request.scenarioId = string.rep("r", 128), string.rep("s", 128)
    env.Now, env.Request.deadlineEpochMs = 1790700000000, 9007199254740991
    for index, answer in ipairs(env.Answers) do
        setmetatable(answer, { __tostring = function() return "answer" .. index .. string.rep('"\\', 200) end })
        setmetatable(answer.CtxAnswer, { __tostring = function() return "context" .. index .. string.rep('"\\', 200) end })
    end
    env.Buttons[1].CommandParameter, env.Buttons[2].CommandParameter = nil, nil
    env.Answers[1].BodyText = nil
    env.Start(); env.Grant(); env.Start()
    assert(env.Executions == 0 and env.Replies[#env.Replies].status == "failed"
        and env.Replies[#env.Replies].errorCode:find("wakeup-model-probe-complete", 1, true))
    local pages, rows, buttons, largest = 0, 0, nil, 0
    for _, record in ipairs(env.Records) do
        if record.phase == "answer-model-properties" then
            pages = pages + 1
            rows = rows + #record.capture.properties
            assert(record.capture.inspected == 64 and record.capture.truncated and record.capture.pageCount == 6)
            assert(#record.capture.properties <= 11 and record.classIndex <= 2)
            for _, row in ipairs(record.capture.properties) do
                assert(#row.name == 32 and #row.contentType == 32 and #row.first == 48 and #row.second == 48 and row.clipped == "nt12")
            end
        elseif record.phase == "answer-button-contexts" then buttons = record end
        if record.probeIndex then largest = math.max(largest, #encoded(record)) end
    end
    assert(pages == 12 and rows == 128 and buttons and buttons.probeIndex == 13 and #buttons.capture.buttons == 2)
    assert(buttons.capture.buttons[1].contextEquals1 == "true" and buttons.capture.buttons[2].contextEquals2 == "true"
        and buttons.capture.buttons[1].parameterAvailable == false and buttons.capture.buttons[1].parameterEquals1 == "false")
    assert(largest < 8192, "Maximal model page escaped its persisted JSON budget")
    maximumModelProbeBytes = largest
    for path, contents in pairs(env.Files) do assert(#contents < 8192, "Oversized persisted artifact: " .. path) end
end

for _, failure in ipairs({ "write", "reread", "deadline" }) do
    local env = environment(); exposeProbeModels(env, 24)
    env.Answers[1].BodyText = nil
    if failure == "write" then env.FailWrite = "answer-model-properties"
    elseif failure == "reread" then env.ModelProbeReadMismatch = true
    else env.OnWrite = function(record) if record.phase == "answer-model-properties" then env.Now = env.Request.deadlineEpochMs end end end
    env.Start(); env.Grant()
    assert(env.Executions == 0 and env.Replies[#env.Replies].status == "failed")
    local attempted = 0
    for _, record in ipairs(env.Records) do if record.phase == "answer-model-properties" then attempted = attempted + 1 end end
    assert(attempted == 1, "A model probe retried or continued after a failed barrier: " .. failure)
end

do
    local env = environment(); exposeProbeModels(env, 24)
    env.Start(); env.Grant()
    assert(env.Executions == 1 and env.Replies[#env.Replies].status == "executed",
        "Read-only model capture replaced the already verified native route")
    for _, record in ipairs(env.Records) do assert(record.probeIndex == nil, "Resolved native bindings triggered a probe") end
end

print("BG3 intro wake-up client driver tests passed (maximal candidate checkpoint: " .. maximumCandidateCheckpointBytes
    .. " bytes; maximal model page: " .. maximumModelProbeBytes .. " bytes)")
