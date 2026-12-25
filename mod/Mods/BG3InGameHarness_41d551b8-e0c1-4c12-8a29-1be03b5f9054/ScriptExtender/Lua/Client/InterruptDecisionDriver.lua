-- Answers one reaction prompt of an armed run through the game's own popup, as a
-- player would. The popup sends the decision to the server itself. Writing the
-- server decision map from Lua closed BG3, so nothing here or on
-- the server touches it. Source: MainUI/GUI/Pages/ReactionDecisionPopup.xaml.
--
-- The reaction button takes a MultiBinding as its parameter, and SE reads any property that
-- holds an expression as nil. The popup's own view of the choice,
-- VMInterruptDecision.Decision, is read-only. So a Use waits for
-- a person to press the button until its deadline, and says so when nobody did. Unattended
-- scenarios take their reaction by the automatic preference instead (InterruptProbe.lua).
local Driver = {}
local CHANNEL = "HarnessInterruptDecision"
local POLL_MS = 100
-- The popup must be readable for this many polls before it is answered.
local SETTLED_POLLS = 3
-- A single interruptor resolves with the reaction button alone; with several the
-- popup waits for its own Accept button.
local ACCEPT_AFTER_POLLS = 10
local REPLY_AFTER_POLLS = 30
-- The server ends the run at the deadline itself, so the client's reason has to arrive before.
local NOBODY_BEFORE_MS = 500

local function uuid(value)
    if value == nil then return nil end
    local text = type(value) == "string" and value or tostring(value)
    local id = text:match("(%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x)$")
    return id and id:lower() or nil
end
local function safeId(value, limit)
    return type(value) == "string" and #value > 0 and #value <= limit and value:match("^[%w][%w_.-]*$") ~= nil
end

-- The slot of a decline that only empties the popup of a run that has ended.
local function isCleanup(slot) return type(slot) == "string" and slot:match("^cleanup%-%d%d?$") ~= nil end

function Driver.Install(ui)
    local channel = Ext.Net.CreateChannel(ModuleUUID, CHANNEL)
    local handled = {}
    local function now() return tonumber(Ext.Timer.ClockEpoch()) * 1000 end
    -- The indexed getter is quiet. GetProperty logs every absent name.
    local function read(object, name)
        if object == nil then return nil end
        local ok, value = pcall(function() return object[name] end)
        return ok and value or nil
    end
    local function rows(collection, limit)
        local result = {}
        if collection == nil then return result end
        pcall(function()
            for index, value in ipairs(collection) do
                if index > limit then break end
                result[#result + 1] = value
            end
        end)
        return result
    end
    local function character(object) return uuid(read(object, "EntityUUID")) end
    local function prototype(interrupt)
        local id = read(interrupt, "PrototypeId") or read(interrupt, "PrototypeID")
        return id and tostring(id):sub(1, 200) or nil
    end
    local function isType(object, suffix)
        local name = ui.TypeName(object)
        return name ~= nil and name:match(suffix .. "$") ~= nil
    end
    local function dispatch(callback)
        if Ext.UI and type(Ext.UI.Defer) == "function" then Ext.UI.Defer(callback) else callback() end
    end
    local function execute(command, parameter)
        if command == nil then return false, "missing" end
        local checked, can = pcall(function() return command:CanExecute(parameter) end)
        if not checked then return false, "can-execute-error: " .. tostring(can):sub(1, 300) end
        if can ~= true then return false, "disabled" end
        return true
    end

    -- Read-only: what the client itself holds as decided, beside the popup's view of it.
    local function clientDecisions()
        local result = {}
        pcall(function()
            for _, entity in pairs(Ext.Entity.GetAllEntitiesWithComponent("ClientInterruptPlayerDecision")) do
                for handle, value in pairs(entity.ClientInterruptPlayerDecision.Decisions) do
                    if #result < 16 then result[#result + 1] = { interrupt = tostring(handle), decision = tostring(value) } end
                end
            end
        end)
        return result
    end

    -- Every Noesis object is consumed inside the current UI callback.
    local function popup(request, report)
        local roots, widget, context = ui.Widgets(), nil, nil
        local ok, root = pcall(function() return Ext.UI.GetRoot() end)
        if ok and root ~= nil then roots[#roots + 1] = root end
        local queue, seen = {}, {}
        for _, value in ipairs(roots) do queue[#queue + 1] = value end
        local offset = 1
        while offset <= #queue and offset <= 3000 and context == nil do
            local visual = queue[offset]
            offset = offset + 1
            local key = tostring(visual)
            if not seen[key] then
                seen[key] = true
                local data = read(visual, "DataContext")
                if isType(data, "DCReactionDecision") then widget, context = visual, data
                else
                    local count = read(visual, "VisualChildrenCount")
                    for index = 1, type(count) == "number" and math.min(count, 256) or 0 do
                        local childOk, child = pcall(function() return visual:VisualChild(index) end)
                        if childOk and child ~= nil then queue[#queue + 1] = child end
                    end
                end
            end
        end
        report.popupContext = context ~= nil and ui.TypeName(context) or nil
        report.visualsSearched = offset - 1
        report.events = {}
        if context == nil then return nil end
        local found = {}
        for _, event in ipairs(rows(read(read(context, "Data"), "InterruptEvents"), 8)) do
            local target = character(read(event, "TargetCharacter"))
            local row = { source = character(read(event, "SourceCharacter")), target = target, options = {} }
            report.events[#report.events + 1] = row
            for _, interruptor in ipairs(rows(read(event, "Interruptors"), 8)) do
                local owner = character(read(interruptor, "Character"))
                for _, decision in ipairs(rows(read(interruptor, "InterruptDecisions"), 16)) do
                    local id = prototype(read(decision, "Interrupt"))
                    row.options[#row.options + 1] = { observer = owner, interrupt = id,
                        decision = tostring(read(decision, "Decision")) }
                    if owner == request.observerUuid and id == request.interruptId
                        and (target == nil or request.targetUuid == nil or target == request.targetUuid) then
                        found[#found + 1] = { Event = event, Decision = decision }
                    end
                end
            end
        end
        -- Cleanup declines whatever is left, one event at a time, so any match will do.
        if #found > 1 and not isCleanup(request.slot) then error("reaction-popup-ambiguous") end
        if #found == 0 then return nil end
        return { Widget = widget, Context = context, Event = found[1].Event, Decision = found[1].Decision }
    end

    local function reactionButton(match, request, report)
        local queue, offset, buttons = { { Visual = match.Widget } }, 1, {}
        while offset <= #queue and offset <= 5000 do
            local row = queue[offset]
            offset = offset + 1
            local visual, data = row.Visual, read(row.Visual, "DataContext")
            local target, observer = row.Target, row.Observer
            if isType(data, "VMInterruptEvent") then target = character(read(data, "TargetCharacter"))
            elseif isType(data, "VMInterruptor") then observer = character(read(data, "Character")) end
            if tostring(read(visual, "Name")) == "ReactButton" then
                local id = prototype(read(data, "Interrupt")) or prototype(read(visual, "Content"))
                if id == request.interruptId and (observer == nil or observer == request.observerUuid)
                    and (target == nil or target == request.targetUuid) then
                    buttons[#buttons + 1] = visual
                end
            end
            local count = read(visual, "VisualChildrenCount")
            for index = 1, type(count) == "number" and math.min(count, 256) or 0 do
                local ok, child = pcall(function() return visual:VisualChild(index) end)
                if ok and child ~= nil then queue[#queue + 1] = { Visual = child, Target = target, Observer = observer } end
            end
        end
        report.reactionButtons = #buttons
        return buttons[1]
    end

    local function start(request)
        local report = { executed = {}, polls = 0 }
        local state = { Ready = 0, Waited = 0 }
        local function reply(status, failure)
            if state.Closed then return end
            state.Closed = true
            channel:SendToServer({ runId = request.runId, scenarioId = request.scenarioId, stepId = request.stepId,
                sequence = request.sequence, slot = request.slot, interruptId = request.interruptId,
                observerUuid = request.observerUuid, targetUuid = request.targetUuid, decision = request.decision,
                status = status, error = failure and tostring(failure):sub(1, 1500) or nil, report = report })
        end
        local function evidence(phase)
            report.phase = phase
            Ext.IO.SaveFile("BG3InGameHarness/TestHarness/runs/" .. request.runId .. "/interrupt-decision-"
                .. request.stepId .. "-" .. request.slot .. ".json", Ext.Json.Stringify({ request = request, report = report }))
        end
        -- One command object runs at most once per request, so a rejected or lost
        -- answer is reported and never repeated.
        local function run(name, command, parameter)
            local can, reason = execute(command, parameter)
            report.lastCommand = { name = name, type = ui.TypeName(command), parameterType = ui.TypeName(parameter), blocked = reason }
            if not can then return false end
            report.executed[#report.executed + 1] = name
            evidence("executing-" .. name)
            command:Execute(parameter)
            evidence("executed-" .. name)
            return true
        end
        -- Records the button nobody but a person can press, once.
        local function await(match, button)
            state.Awaiting = true
            report.reaction = { decision = tostring(read(match.Decision, "Decision")), type = ui.TypeName(match.Decision),
                clientBefore = clientDecisions(), buttonWidth = tonumber(read(button, "ActualWidth")),
                buttonHeight = tonumber(read(button, "ActualHeight")), buttonCommand = ui.TypeName(read(button, "Command")) }
            evidence("awaiting-player")
        end
        local function step()
            if state.Closed then return end
            report.polls = report.polls + 1
            local match = popup(request, report)
            if state.Awaiting then
                state.Gone = match and 0 or (state.Gone or 0) + 1
                if state.Gone >= SETTLED_POLLS then
                    report.reaction.clientAfter = clientDecisions()
                    report.pressedByPlayer, report.popupClosed = true, true
                    evidence("pressed-by-player")
                    reply("answered")
                elseif now() >= request.deadline - NOBODY_BEFORE_MS then
                    evidence("nobody-pressed")
                    reply("error", "reaction-button-needs-a-person")
                end
                return
            end
            if not state.Answered then
                state.Ready = match and state.Ready + 1 or 0
                if state.Ready < SETTLED_POLLS then return end
                if request.decision == "Ignore" then
                    state.Answered = run("InterruptDontReactPlayerCommand",
                        read(match.Context, "InterruptDontReactPlayerCommand"), match.Event)
                    return
                end
                local button = reactionButton(match, request, report)
                if button == nil then return end
                local parameter = read(button, "CommandParameter")
                if parameter == nil then await(match, button); return end
                state.Answered = run("InterruptReactCommand", read(button, "Command"), parameter)
                return
            end
            state.Waited = state.Waited + 1
            if match == nil then report.popupClosed = true; reply("answered"); return end
            if request.decision == "Use" and not state.Accepted and state.Waited >= ACCEPT_AFTER_POLLS then
                state.Accepted = run("InterruptAcceptPlayerCommand",
                    read(match.Context, "InterruptAcceptPlayerCommand"), match.Event)
            end
            -- The server still demands that the native window drains.
            if state.Waited >= REPLY_AFTER_POLLS then report.popupClosed = false; reply("answered") end
        end
        local poll
        poll = function()
            if state.Closed then return end
            if now() >= request.deadline then
                evidence("deadline")
                reply("error", state.Answered and "reaction-popup-not-closed" or "reaction-popup-not-answered")
                return
            end
            if not ui.Authorize(request) then state.Closed = true; return end
            local dispatched, reason = pcall(dispatch, function()
                local ok, failure = xpcall(step, debug.traceback)
                if not ok then
                    pcall(evidence, "failed")
                    reply("error", failure)
                end
            end)
            if not dispatched then reply("error", reason); return end
            Ext.Timer.WaitForRealtime(POLL_MS, poll)
        end
        poll()
    end

    channel:SetHandler(function(request)
        if type(request) ~= "table" then return end
        local cleanup = isCleanup(request.slot)
        if not safeId(request.runId, 80) or not safeId(request.scenarioId, 100)
            or not safeId(request.stepId, 80) or request.sequence ~= 1
            or request.slot ~= "primary" and request.slot ~= "secondary" and not cleanup
            or request.decision ~= "Use" and request.decision ~= "Ignore"
            or request.slot ~= "primary" and request.decision ~= "Ignore"
            or type(request.interruptId) ~= "string" or #request.interruptId > 200
            or not request.interruptId:match(cleanup and "^[%w_]+$" or "^Interrupt_[%w_]+$")
            or uuid(request.observerUuid) ~= request.observerUuid or uuid(request.targetUuid) ~= request.targetUuid
            or request.observerUuid == nil or request.targetUuid == nil and not cleanup
            or not ui.Authorize(request) then return end
        local key = request.runId .. ":" .. request.stepId .. ":" .. request.slot
        if handled[key] then return end
        handled[key] = true
        start(request)
    end)
end

return Driver
