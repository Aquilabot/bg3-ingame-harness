local Protocol = Ext.Require("IntroSkipProtocol.lua")
local DialoguePage = Ext.Require("Client/DialoguePage.lua")
local Driver = {}
local function now() return tonumber(Ext.Timer.ClockEpoch()) * 1000 end

-- Skips lines of one crash instance for one avatar. Every attempt rereads the native gates and acts only
-- while the avatar's replicated DialogState holds that exact instance. The action is the Dialogue page's
-- SelectorSkipCommand when it can execute, and the UISkipDialog input otherwise.
function Driver.Install(ui)
    local channel = Ext.Net.CreateChannel(ModuleUUID, Protocol.Channel)
    local active, seen = nil, {}
    local function report(state, status, reason, failure)
        local message = Protocol.Message(state.Request, "intro-skip-report")
        message.status, message.attempts, message.reason = status, state.Attempts, reason
        -- Whether the client ever saw the crash instance, and how long it waited for it, tell apart the
        -- ends that carry no attempts: another instance at receipt, replication lag, or a client never Running.
        message.matched, message.waits = state.Matched == true, state.Waits
        for _, key in ipairs(Protocol.Counters) do message[key] = state.Counts[key] end
        for index, observation in ipairs(state.Observations) do message["observation" .. index] = observation end
        message.errorCode = failure and tostring(failure):sub(1, 512) or nil
        channel:SendToServer(message)
    end
    local function close(state)
        state.Finished = true
        if state.Timer then Ext.Timer.Cancel(state.Timer); state.Timer = nil end
        if active == state then active = nil end
    end
    local function finish(state, reason)
        if state.Finished then return end
        close(state)
        report(state, "ended", reason)
    end
    local function fail(state, failure)
        if state.Finished then return end
        close(state)
        report(state, "failed", nil, failure)
    end
    local function dialogId(state)
        local entity = Ext.Entity.Get(state.Request.actorUuid)
        local dialog = entity and entity.DialogState
        return dialog and dialog.DialogId
    end
    -- Counts one probe and keeps the first distinct readings with the probe that first showed them.
    local function record(state, reading, path, delivered)
        local counts = state.Counts
        local function add(key) counts[key] = counts[key] + 1 end
        add("probes")
        if reading.page == "visible" or reading.page == "hidden" then add("pageFound") end
        if reading.page == "visible" then add("pageVisible") end
        if reading.page == "error" then add("probeErrors") end
        if reading.command == "present" then add("commandFound") end
        if reading.canExecute == "true" then add("canExecuteTrue") elseif reading.canExecute == "false" then add("canExecuteFalse") end
        if reading.answers == "true" or reading.answers == "false" then add("answersReadable") end
        if path == "hold" then add("answerHolds") elseif path == "command-error" then add("commandErrors") end
        if delivered then
            add(path == "command" and "commandSkips" or "inputSkips")
            state.Attempts = state.Attempts + 1
        end
        local key = table.concat({ reading.page, reading.command, reading.canExecute, reading.answers, path }, ",")
        if not state.Distinct[key] then
            state.Distinct[key] = true
            add("observationCount")
            if #state.Observations < Protocol.ObservationLimit then
                state.Observations[#state.Observations + 1] = counts.probes .. ":" .. key
            end
        end
    end
    -- One probe and at most one skip. Shown answers belong to no crash node, so they hold both paths.
    local function skip(state)
        local reading, command = DialoguePage.Probe(ui, state.Request.actorUuid)
        if reading.answers == "true" then return record(state, reading, "hold", false) end
        -- The page read runs in this tick, but no skip may outlive the instance gate. The probe that saw the
        -- instance change is reported as changed.
        if dialogId(state) ~= state.Request.dialogId then
            record(state, reading, "changed", false)
            return finish(state, "dialog-changed")
        end
        local path = "input"
        if reading.canExecute == "true" then
            path = pcall(function() command:Execute() end) and "command" or "command-error"
            if path == "command-error" and dialogId(state) ~= state.Request.dialogId then
                record(state, reading, path, false)
                return finish(state, "dialog-changed")
            end
        end
        local delivered = path == "command" or ui.SkipDialogLine() == true
        record(state, reading, path, delivered)
        if not delivered then return finish(state, "input-unavailable") end
    end
    local function attempt(state)
        if active ~= state or state.Finished then return end
        state.Timer = nil
        local ok, failure = xpcall(function()
            if now() >= state.Request.deadlineEpochMs then return finish(state, "deadline") end
            if not ui.Authorize(state.Request) then return finish(state, "not-authorized") end
            if state.Counts.probes >= Protocol.MaxAttempts then return finish(state, "attempt-budget") end
            local id = dialogId(state)
            if id ~= state.Request.dialogId then
                -- Once seen, any other value is the end of the crash. The Wake instance never matches.
                if state.Matched or id ~= nil then return finish(state, "dialog-changed") end
                -- The replicated component may trail the server's first observation.
                state.Waits = state.Waits + 1
                if state.Waits > Protocol.MatchWaitLimit then return finish(state, "dialog-not-observed") end
            else
                state.Matched = true
                if tostring(Ext.Utils.GetGameState()) == "Running" then
                    skip(state)
                    if state.Finished then return end
                end
            end
            state.Timer = Ext.Timer.WaitForRealtime(Protocol.IntervalMs, function() attempt(state) end)
        end, debug.traceback)
        if not ok then fail(state, failure) end
    end
    channel:SetHandler(function(request)
        if not Protocol.Validate(request) then return end
        if request.operation == "start-intro-skip" then
            if active or seen[request.runId] then return end
            seen[request.runId] = true
            local state = { Request = Protocol.Message(request, request.operation), Attempts = 0, Waits = 0, Counts = {},
                Observations = {}, Distinct = {} }
            for _, key in ipairs(Protocol.Counters) do state.Counts[key] = 0 end
            if not ui.Authorize(state.Request) then
                state.Finished = true
                report(state, "failed", nil, "intro-skip-not-authorized")
                return
            end
            active = state
            report(state, "started")
            attempt(state)
        elseif request.operation == "stop-intro-skip" then
            local state = active
            if state and Protocol.Same(state.Request, request) then finish(state, "stopped") end
        end
    end)
end
return Driver
