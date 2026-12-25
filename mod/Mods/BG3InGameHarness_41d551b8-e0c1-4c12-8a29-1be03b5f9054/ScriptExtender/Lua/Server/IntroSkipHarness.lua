local Protocol = Ext.Require("IntroSkipProtocol.lua")
local Harness = {
    -- The client acknowledges an accepted request in its handler, and an explicit stop the same way.
    AcknowledgeTimeoutMs = 10000,
    StopTimeoutMs = 10000
}
local channel, pending
local function now() return tonumber(Ext.Timer.ClockEpoch()) * 1000 end

-- Only the crash instance currently held by the run's controlled avatar may be skipped.
function Harness.ValidateNative(request)
    local identity = Mods.BG3InGameHarness.EntityIdentity
    if not Protocol.Validate(request) or not identity.Equals(Osi.GetHostCharacter(), request.actorUuid)
        or Osi.IsPlayer(request.actorUuid) ~= 1 or Osi.IsControlled(request.actorUuid) ~= 1 then
        error("intro-skip-avatar-changed")
    end
    local user = Osi.GetReservedUserID(request.actorUuid)
    if type(user) ~= "number" or user <= 0 or not identity.Equals(Osi.GetUserProfileID(user), request.profileUuid) then
        error("intro-skip-profile-changed")
    end
    local entity = Ext.Entity.Get(request.actorUuid)
    local id = entity and entity.DialogState and entity.DialogState.DialogId
    local manager = Ext.Utils.GetDialogManager()
    local instance = id ~= nil and manager and manager.Dialogs and manager.Dialogs[id] or nil
    if id ~= request.dialogId or not instance or instance.DialogId ~= id or not instance.ActiveDialog
        or tostring(instance.ActiveDialog.UUID):lower() ~= Protocol.Resource
        or instance.InitialDialogResourceUUID ~= Protocol.InitialResource then error("intro-skip-dialogue-changed") end
    return user
end

local function stopClient(step)
    channel:SendToClient(Protocol.Message(step.Request, "stop-intro-skip"), step.User)
end

-- Runs once, from cleanup or a failure: a started client that has not reported its end may still be injecting.
local function release(step)
    if step.Released then return end
    step.Released = true
    if pending == step then pending = nil end
    if step.Dispatched and not step.Ended then pcall(stopClient, step) end
end

local function fail(step, failure)
    if step.Active() then step.Context:Error("created-avatar-intro-skip-failed", tostring(failure):sub(1, 3500)) end
    release(step)
end

local function watch(step, delay, unresolved, failure)
    Ext.Timer.WaitForRealtime(delay, function()
        if pending == step and unresolved() then fail(step, failure) end
    end)
end

local function initialize()
    if channel then return end
    channel = Ext.Net.CreateChannel(ModuleUUID, Protocol.Channel)
    channel:SetHandler(function(reply, user)
        local step = pending
        if not step or type(reply) ~= "table" or user ~= step.User or not Protocol.Same(reply, step.Request)
            or reply.operation ~= "intro-skip-report" or not step.Active() then return end
        local ok, failure = xpcall(function()
            if reply.status == "started" and not step.Started then
                if reply.attempts ~= 0 then error("intro-skip-start-invalid") end
                step.Started = true
            elseif reply.status == "ended" then
                if not step.Started then error("intro-skip-report-out-of-order") end
                if not Protocol.ValidAttempts(reply.attempts) or Protocol.Reasons[reply.reason] ~= true
                    or type(reply.matched) ~= "boolean" or not Protocol.ValidWaits(reply.waits)
                    or not Protocol.ValidDiagnostics(reply) then
                    error("intro-skip-report-invalid")
                end
                local evidence = { Attempts = reply.attempts, Reason = reply.reason }
                step.Ended, pending = true, nil
                -- matched and waits separate the ends without attempts: another instance at receipt,
                -- replication lag that ended in another instance, or a client that was never Running.
                local fields = { actor = step.Request.actorUuid, dialogId = step.Request.dialogId,
                    attempts = evidence.Attempts, reason = evidence.Reason, matched = reply.matched, waits = reply.waits,
                    elapsedMs = now() - step.RequestedAt, stopRequested = step.StopSent == true }
                -- Which path each probe took and what the Dialogue page showed: 13 counters and up to 4 readings.
                for _, key in ipairs(Protocol.Counters) do fields[key] = reply[key] end
                for index = 1, math.min(reply.observationCount, Protocol.ObservationLimit) do
                    fields["observation" .. index] = reply["observation" .. index]
                end
                if not step.Context:Checkpoint("created-avatar-intro-skip-ended", fields) then return end
                step.Observe(evidence)
            elseif reply.status == "failed" then
                local detail = type(reply.errorCode) == "string" and reply.errorCode:sub(1, 512) or "client-failed"
                error("intro-skip-client-failed: " .. detail)
            end
        end, debug.traceback)
        if not ok then fail(step, failure) end
    end)
end

-- A skip without native effect is evidence, not a failure. Transport faults fail the run.
function Harness.Start(context, request, active, observe)
    initialize()
    if pending then error("intro-skip-request-already-active") end
    local user = Harness.ValidateNative(request)
    if not active() or now() >= request.deadlineEpochMs then error("intro-skip-request-expired") end
    local step = { Context = context, Request = request, Active = active, Observe = observe, User = user,
        RequestedAt = now() }
    pending = step
    context:Defer(function() release(step) end)
    if not context:Checkpoint("created-avatar-intro-skip-requested", { actor = request.actorUuid,
        dialogId = request.dialogId, deadlineEpochMs = request.deadlineEpochMs, intervalMs = Protocol.IntervalMs,
        attemptLimit = Protocol.MaxAttempts, inputEvent = Protocol.Event, skipCommand = Protocol.Command }) then return end
    if not active() or now() >= request.deadlineEpochMs then error("intro-skip-request-expired") end
    if Harness.ValidateNative(request) ~= user then error("intro-skip-user-changed") end
    step.Dispatched = true
    channel:SendToClient(Protocol.Message(request, "start-intro-skip"), user)
    watch(step, Harness.AcknowledgeTimeoutMs, function() return not step.Started end,
        "intro-skip-unacknowledged: no client report within " .. Harness.AcknowledgeTimeoutMs .. " ms")
end

-- Sent once when the intro wait sees the crash instance leave the avatar.
function Harness.Stop(context)
    local step = pending
    if not step or step.Context ~= context or step.StopSent then return false end
    step.StopSent = true
    stopClient(step)
    watch(step, Harness.StopTimeoutMs, function() return true end,
        "intro-skip-stop-unacknowledged: no end report within " .. Harness.StopTimeoutMs .. " ms")
    return true
end
return Harness
