-- Asks the client of the host to drive one native window and hears what it read. One step at a
-- time: the drivers of the client take a single request too. The answer of a step is its report
-- or a reason, never an error of the run, because a scenario still has other rows to judge.
-- A window that may still be open afterwards covers whatever runs next in this world: Left() says so,
-- and the harness reloads instead (answerReuse of Server/TestHarness.lua).
local Windows = {}
local CHANNELS = { roll = "HarnessRollWindow", examine = "HarnessExamine", ["message-box"] = "HarnessMessageBox" }
-- What a driver needs from the scenario. The client says nothing to a request that it would not serve,
-- and that would read as a window that got lost.
local NEEDS = {
    ["message-box"] = function(request)
        if type(request.text) ~= "string" or #request.text == 0 or #request.text > 600
            or request.answer ~= "yes" and request.answer ~= "no" then
            error("A message box step requires the text of the box, up to 600 characters, and the answer yes or no")
        end
    end,
    examine = function(request)
        request.targetUuid = Mods.BG3InGameHarness.EntityIdentity.Canonical(request.targetUuid)
        if request.targetUuid == nil then error("An examine step requires the character to read as targetUuid") end
    end,
    roll = function(request)
        if request.dialogue == nil then request.dialogue = false end
        if request.answers == nil then request.answers = {} end
        local valid = type(request.dialogue) == "boolean" and type(request.answers) == "table" and #request.answers <= 16
        for _, handle in ipairs(valid and request.answers or {}) do
            valid = valid and type(handle) == "string" and handle:match("^h[%xg]+$") ~= nil and #handle <= 60
        end
        if not valid then error("A roll step requires dialogue as a boolean and up to 16 text handles as answers") end
    end
}
-- The client answers before the deadline by itself. This is for an answer that never comes.
local LATE_MS = 1500
-- What a cancelled client may take to close its window: the steps of the scenario are over by then.
local TIDY_MS = 6000
local channels, pending, last, left = {}, nil, nil, nil
local function now() return tonumber(Ext.Timer.ClockEpoch()) * 1000 end

local function close(step, report, failure)
    if step.Closed then return end
    step.Closed = true
    if pending == step then pending = nil end
    if step.Timer then Ext.Timer.Cancel(step.Timer) end
    if report == nil or report.left == true then
        left = "the client left the window of " .. step.Request.scenarioId .. " open: " .. tostring(failure)
    end
    if step.IsActive() then
        local ok, raised = xpcall(function() step.Ready(report, failure) end, debug.traceback)
        if not ok then step.Context:Error("client-window-step-failed", tostring(raised):sub(1, 3500)) end
    end
end
local function open(kind)
    if channels[kind] then return channels[kind] end
    local name = CHANNELS[kind]
    if name == nil then error("Unknown client window: " .. tostring(kind)) end
    local channel = Ext.Net.CreateChannel(ModuleUUID, name)
    channel:SetHandler(function(reply, userId)
        local step = pending
        if step == nil or step.Kind ~= kind or type(reply) ~= "table" or userId ~= step.UserId then return end
        for _, key in ipairs({ "runId", "scenarioId", "stepId", "sequence" }) do if reply[key] ~= step.Request[key] then return end end
        local failure = nil
        if reply.status == "error" then failure = tostring(reply.error or "client-window-error"):sub(1, 1500) end
        close(step, type(reply.report) == "table" and reply.report or nil, failure)
    end)
    channels[kind] = channel
    return channel
end

local function send(channel, step)
    pending = step
    step.Timer = Ext.Timer.WaitForRealtime(math.max(1, step.Request.deadline + LATE_MS - now()), function() close(step, nil, "client-window-never-answered") end)
    channel:SendToClient(step.Request, step.UserId)
end

function Windows.Ask(context, kind, request, isActive, ready)
    local channel = open(kind)
    if pending then error("Only one client window step may be active") end
    local userId = Osi.GetReservedUserID(request.actorUuid)
    if type(userId) ~= "number" or userId <= 0 then error("A client window step requires the player of the host") end
    NEEDS[kind](request)
    if request.deadline - now() < 5000 then error("A client window step requires at least five seconds") end
    local step = { Context = context, Kind = kind, Request = request, UserId = userId, IsActive = isActive, Ready = ready }
    -- A run that ends in the middle leaves no driver behind that keeps pressing, and no window: the client
    -- may only touch one until the run is marked as finalizing, so the cleanup waits for its answer.
    -- A mod can ask the same again after its answer, so the last box of a run is looked for once more.
    local expires, cancelledAt, swept = context:GetDeadlineEpochMs(), nil, nil
    last = step
    context:BeforeCleanup("client window " .. request.stepId .. " closed", function()
        if swept then return swept.Closed == true end
        if not step.Closed then
            if cancelledAt == nil then cancelledAt = now(); Windows.Stop() end
            if now() - cancelledAt < TIDY_MS then return false end
            close(step, nil, "client-window-never-answered")
            return true
        end
        local deadline = math.min(now() + TIDY_MS, expires or 0)
        if cancelledAt or kind ~= "message-box" or last ~= step or deadline - now() < 3000 then return true end
        local copy = {}
        for key, value in pairs(request) do copy[key] = value end
        copy.stepId, copy.answer, copy.deadline, copy.sweep = request.stepId .. "-sweep", "no", deadline, true
        swept = { Context = context, Kind = kind, Request = copy, UserId = userId, IsActive = isActive, Ready = ready }
        send(channel, swept)
        return false
    end)
    send(channel, step)
    return step
end
-- Ends the open step early: the client stops, tidies up and still answers.
function Windows.Stop()
    local step = pending
    if step == nil then return end
    channels[step.Kind]:SendToClient({ runId = step.Request.runId, scenarioId = step.Request.scenarioId, stepId = step.Request.stepId,
        sequence = step.Request.sequence, cancel = true }, step.UserId)
end
-- Why a window may still cover this world, or nil. A reload makes a new Lua state and forgets it.
function Windows.Left() return left end

return Windows
