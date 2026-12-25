local Protocol = Ext.Require("IntroLineSkipProtocol.lua")
local DialoguePage = Ext.Require("Client/DialoguePage.lua")
local Driver = {}
local function now() return tonumber(Ext.Timer.ClockEpoch()) * 1000 end

-- Executes SelectorSkipCommand at most once per request, and only on the avatar's visible Dialogue page, without
-- shown answers, while the avatar holds the requested instance. It never injects input: an input that reaches a
-- page with answers could act on them.
function Driver.Install(ui)
    local channel = Ext.Net.CreateChannel(ModuleUUID, Protocol.Channel)
    local active, seen = nil, {}
    local function finish(state, status, reason, failure)
        if active ~= state then return end
        active = nil
        local message = Protocol.Message(state.Request, "wakeup-line-report")
        message.status, message.reason, message.executed = status, reason, reason == "executed"
        message.probes, message.observation = state.Probes, state.Observation
        message.errorCode = failure and tostring(failure):sub(1, 512) or nil
        channel:SendToServer(message)
    end
    local function holdsInstance(state)
        local entity = Ext.Entity.Get(state.Request.actorUuid)
        local dialog = entity and entity.DialogState
        return dialog ~= nil and dialog.DialogId == state.Request.dialogId
    end
    -- Returns the end reason, or nil to probe again.
    local function probe(state)
        if now() >= state.Request.deadlineEpochMs then return "deadline" end
        if not ui.Authorize(state.Request) then return "not-authorized" end
        if state.Probes >= Protocol.MaxProbes then return "probe-budget" end
        state.Probes = state.Probes + 1
        if not holdsInstance(state) then
            -- The replicated component may trail the server's observation only before the first match.
            return state.Matched and "dialog-changed" or nil
        end
        state.Matched = true
        if tostring(Ext.Utils.GetGameState()) ~= "Running" then return nil end
        local reading, command = DialoguePage.Probe(ui, state.Request.actorUuid)
        state.Observation = table.concat({ reading.page, reading.command, reading.canExecute, reading.answers }, ",")
        if reading.answers == "true" then return "answers-shown" end
        if reading.page ~= "visible" or reading.canExecute ~= "true" or reading.answers ~= "false" then return nil end
        -- The page read runs in this tick, but no skip may outlive the instance gate.
        if not holdsInstance(state) then return "dialog-changed" end
        return pcall(function() command:Execute() end) and "executed" or "command-error"
    end
    local function attempt(state)
        if active ~= state then return end
        local ok, reason = xpcall(probe, debug.traceback, state)
        if not ok then return finish(state, "failed", nil, reason) end
        if reason then return finish(state, "ended", reason) end
        Ext.Timer.WaitForRealtime(Protocol.IntervalMs, function() attempt(state) end)
    end
    channel:SetHandler(function(request)
        if not Protocol.Validate(request) or request.operation ~= "skip-wakeup-line" then return end
        local key = request.runId .. ":" .. request.sequence
        if active or seen[key] then return end
        seen[key] = true
        active = { Request = Protocol.Message(request, request.operation), Probes = 0 }
        attempt(active)
    end)
end
return Driver
