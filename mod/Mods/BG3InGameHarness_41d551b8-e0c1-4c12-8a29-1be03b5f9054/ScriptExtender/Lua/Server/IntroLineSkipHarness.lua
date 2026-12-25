local Protocol = Ext.Require("IntroLineSkipProtocol.lua")
local WakeUp = Ext.Require("IntroWakeUpProtocol.lua")
-- A request ends within its probes, 3 s; the margin covers a slow client frame.
local Harness = { ReportTimeoutMs = 10000 }
local channel, pending
local function now() return tonumber(Ext.Timer.ClockEpoch()) * 1000 end

-- Only the named line of the wake instance held by the run's controlled avatar may be skipped.
function Harness.ValidateNative(request)
    local identity = Mods.BG3InGameHarness.EntityIdentity
    if not Protocol.Validate(request) or not identity.Equals(Osi.GetHostCharacter(), request.actorUuid)
        or Osi.IsPlayer(request.actorUuid) ~= 1 or Osi.IsControlled(request.actorUuid) ~= 1 then
        error("intro-line-skip-avatar-changed")
    end
    local user = Osi.GetReservedUserID(request.actorUuid)
    if type(user) ~= "number" or user <= 0 or not identity.Equals(Osi.GetUserProfileID(user), request.profileUuid) then
        error("intro-line-skip-profile-changed")
    end
    local entity = Ext.Entity.Get(request.actorUuid)
    local id = entity and entity.DialogState and entity.DialogState.DialogId
    local manager = Ext.Utils.GetDialogManager()
    local instance = id ~= nil and manager and manager.Dialogs and manager.Dialogs[id] or nil
    local active = instance and instance.ActiveDialog
    if id ~= request.dialogId or not instance or instance.DialogId ~= id or not active
        or active.UUID ~= Protocol.Resource or not WakeUp.MatchesFile(active.FileName)
        or instance.InitialDialogResourceUUID ~= Protocol.InitialResource
        or not instance.CurrentNode or instance.CurrentNode.UUID ~= request.nodeUuid then
        error("intro-line-skip-dialogue-changed")
    end
    return user
end

local function fail(step, failure)
    if pending == step then pending = nil end
    if step.Active() then step.Context:Error("created-avatar-intro-line-skip-failed", tostring(failure):sub(1, 3500)) end
end

local function initialize()
    if channel then return end
    channel = Ext.Net.CreateChannel(ModuleUUID, Protocol.Channel)
    channel:SetHandler(function(reply, user)
        local step = pending
        if not step or type(reply) ~= "table" or user ~= step.User or not Protocol.Same(reply, step.Request)
            or reply.operation ~= "wakeup-line-report" or not step.Active() then return end
        local ok, failure = xpcall(function()
            if reply.status == "failed" then
                error("intro-line-skip-client-failed: "
                    .. (type(reply.errorCode) == "string" and reply.errorCode:sub(1, 512) or "client-failed"))
            end
            if reply.status ~= "ended" or not Protocol.ValidReport(reply) then error("intro-line-skip-report-invalid") end
            pending = nil
            if not step.Context:Checkpoint("created-avatar-intro-line-skip-ended", { actor = step.Request.actorUuid,
                dialogId = step.Request.dialogId, nodeUuid = step.Request.nodeUuid, sequence = step.Request.sequence,
                executed = reply.executed, reason = reply.reason, probes = reply.probes, observation = reply.observation,
                elapsedMs = now() - step.RequestedAt }) then return end
            step.Observe({ Executed = reply.executed, Reason = reply.reason })
        end, debug.traceback)
        if not ok then fail(step, failure) end
    end)
end

-- A line that did not skip is evidence, not a failure: it plays to its end. Transport faults fail the run.
function Harness.Start(context, request, active, observe)
    initialize()
    if pending then error("intro-line-skip-request-already-active") end
    local user = Harness.ValidateNative(request)
    if not active() or now() >= request.deadlineEpochMs then error("intro-line-skip-request-expired") end
    local step = { Context = context, Request = request, Active = active, Observe = observe, User = user, RequestedAt = now() }
    pending = step
    context:Defer(function() if pending == step then pending = nil end end)
    if not context:Checkpoint("created-avatar-intro-line-skip-requested", { actor = request.actorUuid,
        dialogId = request.dialogId, nodeUuid = request.nodeUuid, sequence = request.sequence,
        deadlineEpochMs = request.deadlineEpochMs }) then return end
    if not active() or now() >= request.deadlineEpochMs then error("intro-line-skip-request-expired") end
    if Harness.ValidateNative(request) ~= user then error("intro-line-skip-user-changed") end
    channel:SendToClient(Protocol.Message(request, "skip-wakeup-line"), user)
    Ext.Timer.WaitForRealtime(Harness.ReportTimeoutMs, function()
        if pending == step then
            fail(step, "intro-line-skip-unreported: no client report within " .. Harness.ReportTimeoutMs .. " ms")
        end
    end)
end
return Harness
