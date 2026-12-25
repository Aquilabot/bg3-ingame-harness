local Protocol = Ext.Require("IntroWakeUpProtocol.lua")
local ModelProbe = Ext.Require("Client/IntroWakeUpProbe.lua")
local Driver = {}
local function now() return tonumber(Ext.Timer.ClockEpoch()) * 1000 end
local function sameNative(left, right)
    if type(left) == "nil" or type(right) == "nil" then return false end
    return left == right
end
local function keyOf(value)
    local key = tostring(value)
    if key:find("DEAD REFERENCE", 1, true) then error("wakeup-expired-reference") end
    return key:sub(1, 512)
end

function Driver.Install(ui)
    local function read(object, key)
        if type(object) ~= "nil" then return ui.Read(object, key) end
    end
    local channel = Ext.Net.CreateChannel(ModuleUUID, "IntroWakeUpHarness")
    local active, seen = nil, {}
    local function allowed(state)
        if not ui.Authorize(state.Request) or now() < state.Started or now() >= state.Request.deadlineEpochMs then
            error("wakeup-authorization-expired")
        end
        if tostring(Ext.Utils.GetGameState()) ~= "Running" then error("wakeup-client-not-running") end
        local entity = Ext.Entity.Get(state.Request.actorUuid)
        if not entity or not state.Executed and (not entity.DialogState or entity.DialogState.DialogId ~= state.Request.dialogId) then
            error("wakeup-client-dialogue-changed")
        end
    end
    local function checkpoint(state, phase)
        if state.Checkpoints >= 16 then error("wakeup-checkpoint-limit") end
        allowed(state)
        state.Checkpoints = state.Checkpoints + 1
        local record = Protocol.Message(state.Request, "select-wakeup-answer")
        record.phase, record.index, record.limit = phase, state.Checkpoints, 16
        record.capturedAtEpochMs, record.executed = now(), state.Executed == true
        record.answerHandle = Protocol.Handle
        record.nativeAnswerKey = state.AnswerKey and state.AnswerKey:gsub("%c", " "):sub(1, 48) or nil
        record.observation = state.Observation
        local encoded = Ext.Json.Stringify(record)
        if type(encoded) ~= "string" or #encoded > 8192 then error("wakeup-checkpoint-too-large") end
        local path = "BG3InGameHarness/TestHarness/runs/" .. state.Request.runId
            .. "/intro-wakeup-client-" .. tostring(state.Checkpoints) .. ".json"
        if Ext.IO.SaveFile(path, encoded) ~= true or Ext.IO.LoadFile(path) ~= encoded then error("wakeup-checkpoint-write-failed") end
    end
    local function reply(state, status, failure)
        local message = Protocol.Message(state.Request, "select-wakeup-answer")
        message.status, message.executed = status, state.Executed == true
        message.errorCode = failure and tostring(failure):sub(1, 512) or nil
        channel:SendToServer(message)
    end
    local function fail(state, failure)
        if state.Finished then return end
        if state.Checkpoints < 16 then pcall(checkpoint, state, "failed") end
        state.Finished = true
        if state.Timer then Ext.Timer.Cancel(state.Timer); state.Timer = nil end
        if active == state then active = nil end
        reply(state, "failed", failure)
    end

    -- Walk the current tree in this callback. Never retain native proxies across polls.
    local function walk(roots)
        local entries, visited, index = {}, {}, 1
        for _, root in ipairs(roots) do
            if #entries >= 5000 then error("wakeup-ui-search-limit") end
            entries[#entries + 1] = { Object = root }
        end
        while index <= #entries do
            if index > 5000 then error("wakeup-ui-search-limit") end
            local entry = entries[index]
            local object = entry.Object
            local key = keyOf(object)
            if not visited[key] then
                visited[key] = true
                entry.Unique = true
                local count = read(object, "VisualChildrenCount")
                if type(count) ~= "number" or count < 0 or count % 1 ~= 0 or count > 512 then error("wakeup-ui-tree-unavailable") end
                for child = 1, count do
                    local value = object:VisualChild(child)
                    if type(value) == "nil" then error("wakeup-ui-child-unavailable") end
                    if #entries >= 5000 then error("wakeup-ui-search-limit") end
                    entries[#entries + 1] = { Object = value, Parent = entry }
                end
            end
            index = index + 1
        end
        return entries
    end
    local function translated(handle)
        local missing = "__HARNESS_WAKEUP_MISSING_TRANSLATION__"
        local text = Ext.Loca.GetTranslatedString(handle, missing)
        if type(text) ~= "string" or text == missing or text == "" then error("wakeup-answer-translation-unavailable") end
        return text
    end
    local function changed(state, reason)
        state.Observation.reason = reason
        local keys, signature = {}, {}
        for key in pairs(state.Observation) do keys[#keys + 1] = key end
        table.sort(keys)
        for _, key in ipairs(keys) do signature[#signature + 1] = key .. "=" .. tostring(state.Observation[key]) end
        signature = table.concat(signature, "|")
        if signature ~= state.ObservationSignature then
            -- Leave room for ready and both mandatory Execute checkpoints.
            if state.Checkpoints >= 13 then error("wakeup-observation-capacity") end
            state.ObservationSignature = signature
            checkpoint(state, "readiness-changed")
        end
    end
    -- Diagnostic reads do not participate in acceptance. Keep native wrappers within this callback.
    local function captureBindings(observation, entries, page, answers, command)
        observation.bindingReadErrors, observation.bindingUnavailableReads, observation.answerTextCandidates = 0, 0, 0
        observation.bindingCandidateLimit, observation.bindingCandidatesTruncated = 3, false
        local function attempt(callback)
            local ok, value = pcall(callback)
            if not ok then observation.bindingReadErrors = observation.bindingReadErrors + 1; return nil end
            return value
        end
        local function property(object, name)
            if type(object) == "nil" then return nil end
            local value = attempt(function() return read(object, name) end)
            if type(value) == "nil" then observation.bindingUnavailableReads = observation.bindingUnavailableReads + 1 end
            return value
        end
        local function text(value, maximum)
            return type(value) == "string" and value:gsub("%c", " "):sub(1, maximum) or "unavailable"
        end
        local function key(object)
            if type(object) == "nil" then return "unavailable" end
            return text(attempt(function() return tostring(object) end), 48)
        end
        local function nativeType(object)
            if type(object) == "nil" then return "unavailable" end
            return text(attempt(function() return ui.TypeName(object) end), 32)
        end
        local function bool(value)
            if type(value) == "boolean" then return value end
            return "unavailable"
        end
        observation.pageNativeKey, observation.pageNativeType = key(page), nativeType(page)
        observation.selectCommandKey, observation.selectCommandType = key(command), nativeType(command)
        for index, answer in ipairs(answers) do
            local prefix = "answer" .. index
            observation[prefix .. "NativeKey"], observation[prefix .. "NativeType"] = key(answer), nativeType(answer)
            local ctx = property(answer, "CtxAnswer")
            observation[prefix .. "CtxValueType"], observation[prefix .. "CtxNativeType"] = type(ctx), nativeType(ctx)
            observation[prefix .. "CtxScalar"] = text(ctx, 48)
        end
        local named, namedCount = {}, 0
        -- Prefer visible answer candidates within the diagnostic cap, including hidden clones in the total count.
        local ordered, remainder = {}, {}
        for _, entry in ipairs(entries) do
            if entry.Unique and property(entry.Object, "Name") == "AnswerText" and property(entry.Object, "IsVisible") == true then
                ordered[#ordered + 1] = entry
            else remainder[#remainder + 1] = entry end
        end
        for _, entry in ipairs(remainder) do ordered[#ordered + 1] = entry end
        for _, entry in ipairs(ordered) do
            local object = entry.Object
            local name = property(object, "Name")
            if entry.Unique and type(name) == "string" and (name:find("Answer", 1, true) or name == "answerList") then
                namedCount = namedCount + 1
                if #named < 8 then named[#named + 1] = name:sub(1, 32) end
            end
            if entry.Unique and name == "AnswerText" then
                observation.answerTextCandidates = observation.answerTextCandidates + 1
                if observation.answerTextCandidates <= observation.bindingCandidateLimit then
                    local prefix = "candidate" .. observation.answerTextCandidates
                    observation[prefix .. "Type"], observation[prefix .. "Text"] = nativeType(object), text(property(object, "Text"), 96)
                    observation[prefix .. "Visible"] = bool(property(object, "IsVisible"))
                    local parent, exactButton, candidateButton = entry.Parent, nil, nil
                    local owned, ownedKey, chain = false, false, {}
                    while parent do
                        local value, valueType = parent.Object, nativeType(parent.Object)
                        if #chain < 8 then chain[#chain + 1] = valueType .. ":" .. text(property(value, "Name"), 24) end
                        if sameNative(value, page) then owned = true end
                        if key(value) == observation.pageNativeKey then ownedKey = true end
                        if type(exactButton) == "nil" and valueType == "ls.LSButton" then exactButton = value end
                        if type(candidateButton) == "nil" and valueType:find("Button", 1, true) then candidateButton = value end
                        parent = parent.Parent
                    end
                    observation[prefix .. "Ancestors"] = table.concat(chain, ">"):sub(1, 96)
                    observation[prefix .. "Owned"], observation[prefix .. "OwnedKey"] = owned, ownedKey
                    observation[prefix .. "ExactButtonType"] = type(exactButton) ~= "nil"
                    local button = exactButton or candidateButton
                    observation[prefix .. "ButtonKey"], observation[prefix .. "ButtonType"] = key(button), nativeType(button)
                    observation[prefix .. "ButtonVisible"] = bool(property(button, "IsVisible"))
                    observation[prefix .. "ButtonEnabled"] = bool(property(button, "IsEnabled"))
                    local parameter, bound = property(button, "CommandParameter"), property(button, "Command")
                    observation[prefix .. "ParameterAvailable"] = type(parameter) ~= "nil"
                    observation[prefix .. "CommandAvailable"] = type(bound) ~= "nil"
                    observation[prefix .. "ParameterKey"], observation[prefix .. "ParameterType"] = key(parameter), nativeType(parameter)
                    observation[prefix .. "ParameterEquals1"] = bool(attempt(function() return sameNative(parameter, answers[1]) end))
                    observation[prefix .. "ParameterEquals2"] = bool(attempt(function() return sameNative(parameter, answers[2]) end))
                    observation[prefix .. "CommandKey"], observation[prefix .. "CommandType"] = key(bound), nativeType(bound)
                    observation[prefix .. "CommandEquals"] = bool(attempt(function() return sameNative(bound, command) end))
                else observation.bindingCandidatesTruncated = true end
            end
        end
        observation.answerNamedElements = text(table.concat(named, ","), 160)
        observation.answerNamedElementCount = namedCount
    end
    local function observe(state)
        allowed(state)
        local observation = { pagePresent = false, showAnswers = false, answerCount = 0,
            matched1 = false, matched2 = false, canExecute = false }
        state.Observation = observation
        local roots = ui.Widgets()
        if type(roots) ~= "table" then error("wakeup-ui-roots-unavailable") end
        local root = Ext.UI.GetRoot()
        if root then roots[#roots + 1] = root end
        local entries = walk(roots)
        local page, context
        for _, entry in ipairs(entries) do
            local object = entry.Object
            if entry.Unique and read(object, "IsVisible") == true and ui.TypeName(object) == "ls.UIWidget"
                and (read(object, "Name") == "Dialogue" or read(object, "Name") == "Dialogue_c")
                and ui.TypeName(read(object, "DataContext")) == "gui::DCDialogue" then
                if page then error("wakeup-dialogue-ui-ambiguous") end
                page, context = object, read(object, "DataContext")
            end
        end
        if not page then changed(state, "page-unavailable"); return nil end
        observation.pagePresent = true
        local player = read(context, "CurrentPlayer")
        local character = read(player, "SelectedCharacter")
        local actor = read(character, "EntityUUID")
        if type(actor) ~= "string" or actor:lower() ~= state.Request.actorUuid then error("wakeup-selected-avatar-changed") end
        local properties = read(character, "PlayerCharacterProperties")
        if read(properties, "IsSelectedCharacter") ~= true then error("wakeup-selected-avatar-unavailable") end
        local dialogue = read(properties, "ActiveDialogue")
        if type(dialogue) == "nil" or read(dialogue, "ShowAnswers") ~= true then changed(state, "answers-not-visible"); return nil end
        observation.showAnswers = true
        local answers = read(dialogue, "Answers")
        if type(answers) == "nil" then error("wakeup-answers-unavailable") end
        local expected = { translated(Protocol.Handle), translated(Protocol.AlternativeHandle) }
        if expected[1] == expected[2] then error("wakeup-translations-ambiguous") end
        local objects, count = {}, 0
        for index, answer in ipairs(answers) do
            observation.answerCount = index
            if index > 2 or read(answer, "AnswerIdx") ~= index - 1 then error("wakeup-answer-order-changed") end
            objects[index], count = answer, count + 1
        end
        if count ~= 2 then error("wakeup-answer-count-changed") end
        local command = read(context, "SelectAnswerCommand")
        if type(command) == "nil" then error("wakeup-native-command-unavailable") end
        captureBindings(observation, entries, page, objects, command)
        local ownButtons, seenButtons = {}, {}
        for _, entry in ipairs(entries) do
            if entry.Unique and read(entry.Object, "Name") == "AnswerText" and read(entry.Object, "IsVisible") == true then
                local parent, button, owned = entry.Parent, nil, false
                while parent do
                    if sameNative(parent.Object, page) then owned = true; break end
                    if type(button) == "nil" and ui.TypeName(parent.Object) == "ls.LSButton" then button = parent.Object end
                    parent = parent.Parent
                end
                if owned and button and read(button, "IsVisible") == true then
                    local key = keyOf(button)
                    if not seenButtons[key] then seenButtons[key] = true; ownButtons[#ownButtons + 1] = button end
                end
            end
        end
        local function inspectUnresolved()
            if not state.ModelProbeAttempted and #ownButtons == 2 then
                local captured = ModelProbe.Capture(ui, state.Request, objects, ownButtons, function()
                    state.ModelProbeAttempted = true
                    allowed(state)
                end)
                if captured then error("wakeup-model-probe-complete") end
            end
        end
        if #ownButtons > 2 then error("wakeup-answer-binding-ambiguous") end
        for index, answer in ipairs(objects) do
            if ui.TypeName(answer) ~= "gui::VMDialogueAnswer" then error("wakeup-answer-model-changed") end
            local body, enabled = read(answer, "BodyText"), read(answer, "Enabled")
            observation["answer" .. index .. "Text"] = type(body) == "string" and body:gsub("%c", " "):sub(1, 96) or "unavailable"
            observation["answer" .. index .. "Enabled"] = "unavailable"
            if type(enabled) == "boolean" then observation["answer" .. index .. "Enabled"] = enabled end
            if type(body) ~= "string" or type(enabled) ~= "boolean" then
                inspectUnresolved(); changed(state, "answer-model-unavailable"); return nil
            end
            -- BodyText contains the official localized markup, including <i> tags.
            if body ~= expected[index] then error("wakeup-answer-text-changed") end
            if enabled ~= true then changed(state, "answer-model-disabled"); return nil end
        end
        local matched = {}
        for _, button in ipairs(ownButtons) do
            -- XAML binds CommandParameter to this exact DataContext. SE cannot read
            -- the expression's effective value, and ICommand uses a different proxy map.
            local answer = read(button, "DataContext")
            for index = 1, 2 do
                if sameNative(answer, objects[index]) then
                    if matched[index] then error("wakeup-answer-binding-ambiguous") end
                    matched[index], observation["matched" .. index] = true, true
                end
            end
        end
        if not matched[1] or not matched[2] then inspectUnresolved(); changed(state, "native-answer-bindings-unavailable"); return nil end
        if command:CanExecute(objects[1]) ~= true then changed(state, "native-command-not-ready"); return nil end
        observation.canExecute = true
        local pageKey, answerKey = keyOf(page), keyOf(objects[1])
        if state.PageKey and state.PageKey ~= pageKey or state.AnswerKey and state.AnswerKey ~= answerKey then
            error("wakeup-native-answer-replaced")
        end
        state.PageKey, state.AnswerKey = pageKey, answerKey
        changed(state, "ready")
        return { Command = command, Answer = objects[1] }
    end
    local function poll(state)
        if active ~= state or state.Finished then return end
        state.Timer = nil
        local ok, failure = xpcall(function()
            local native = observe(state)
            if native and not state.Ready then
                state.Ready = true
                checkpoint(state, "answer-ready")
                allowed(state)
                reply(state, "ready")
            end
            if not state.Finished then state.Timer = Ext.Timer.WaitForRealtime(250, function() poll(state) end) end
        end, debug.traceback)
        if not ok then fail(state, failure) end
    end
    channel:SetHandler(function(request)
        if not Protocol.Validate(request) then return end
        if request.operation == "select-wakeup-answer" then
            if active or seen[request.runId] or not ui.Authorize(request) then return end
            seen[request.runId] = true
            local state = { Request = Protocol.Message(request, request.operation), Started = now(), Checkpoints = 0 }
            active = state
            poll(state)
        elseif request.operation == "execute-wakeup-answer" then
            local state = active
            if not state or not state.Ready or state.Issued or not Protocol.Same(state.Request, request) then return end
            -- Spend the authorization even if native validation or Execute subsequently fails.
            state.Issued = true
            local ok, failure = xpcall(function()
                if state.Checkpoints > 14 then error("wakeup-execution-checkpoint-capacity") end
                if not observe(state) then error("wakeup-answer-no-longer-ready") end
                checkpoint(state, "before-execute")
                local native = observe(state)
                if not native then error("wakeup-answer-no-longer-ready") end
                allowed(state)
                native.Command:Execute(native.Answer)
                state.Executed = true
                checkpoint(state, "after-execute")
                allowed(state)
                state.Finished = true
                if state.Timer then Ext.Timer.Cancel(state.Timer); state.Timer = nil end
                active = nil
                reply(state, "executed")
            end, debug.traceback)
            if not ok then fail(state, failure) end
        end
    end)
end
return Driver
