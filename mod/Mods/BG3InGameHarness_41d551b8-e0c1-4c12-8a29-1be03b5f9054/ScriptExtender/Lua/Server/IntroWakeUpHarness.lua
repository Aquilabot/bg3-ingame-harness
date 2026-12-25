local Protocol = Ext.Require("IntroWakeUpProtocol.lua")
local Harness = {}
local channel, pending
local function now() return tonumber(Ext.Timer.ClockEpoch()) * 1000 end

-- This read is repeated immediately before granting permission to Execute.
function Harness.ValidateNative(request)
    local identity = Mods.BG3InGameHarness.EntityIdentity
    if not Protocol.Validate(request) or not identity.Equals(Osi.GetHostCharacter(), request.actorUuid)
        or Osi.IsPlayer(request.actorUuid) ~= 1 or Osi.IsControlled(request.actorUuid) ~= 1 then
        error("wakeup-avatar-changed")
    end
    local user = Osi.GetReservedUserID(request.actorUuid)
    if type(user) ~= "number" or user <= 0 or not identity.Equals(Osi.GetUserProfileID(user), request.profileUuid) then
        error("wakeup-profile-changed")
    end
    local entity = Ext.Entity.Get(request.actorUuid)
    local id = entity and entity.DialogState and entity.DialogState.DialogId
    local manager = Ext.Utils.GetDialogManager()
    local instance = manager and manager.Dialogs and manager.Dialogs[id]
    if id ~= request.dialogId or not instance or instance.DialogId ~= id
        or not instance.ActiveDialog or instance.ActiveDialog.UUID ~= Protocol.Resource
        or not Protocol.MatchesFile(instance.ActiveDialog.FileName) or instance.InitialDialogResourceUUID ~= Protocol.InitialResource
        or not instance.CurrentNode or instance.CurrentNode.UUID ~= Protocol.Greeting then error("wakeup-dialogue-changed") end
    local matches, count = 0, 0
    if not instance.Speakers or not instance.NodeSelection then error("wakeup-native-state-unavailable") end
    for index, handle in ipairs(instance.Speakers) do
        if index > 32 then error("wakeup-speaker-limit") end
        local uuid = Ext.Entity.HandleToUuid(handle)
        if type(uuid) ~= "string" then error("wakeup-speaker-unavailable") end
        if identity.Equals(uuid, request.actorUuid) then matches = matches + 1 end
    end
    if matches ~= 1 then error("wakeup-speaker-changed") end
    local selected = {}
    for index, candidate in ipairs(instance.NodeSelection) do
        if index > 2 then error("wakeup-answer-set-changed") end
        local uuid = candidate.Node and candidate.Node.UUID
        if uuid ~= Protocol.Answer and uuid ~= Protocol.Alternative or selected[uuid] then error("wakeup-answer-set-changed") end
        selected[uuid], count = true, count + 1
    end
    if count ~= 2 or not selected[Protocol.Answer] or not selected[Protocol.Alternative] then error("wakeup-answer-set-unavailable") end
    return user
end

local function initialize()
    if channel then return end
    channel = Ext.Net.CreateChannel(ModuleUUID, "IntroWakeUpHarness")
    channel:SetHandler(function(reply, user)
        local step = pending
        if not step or type(reply) ~= "table" or user ~= step.User or not Protocol.Same(reply, step.Request)
            or reply.operation ~= "select-wakeup-answer" or not step.Active() then return end
        local ok, failure = xpcall(function()
            if now() >= step.Request.deadlineEpochMs then error("wakeup-reply-expired") end
            if reply.status == "ready" and not step.Granted then
                if Harness.ValidateNative(step.Request) ~= step.User then error("wakeup-user-changed") end
                if not step.Context:Checkpoint("created-avatar-intro-answer-authorized", { actor = step.Request.actorUuid,
                    dialogId = step.Request.dialogId, answerUuid = Protocol.Answer }) then return end
                if not step.Active() or now() >= step.Request.deadlineEpochMs then error("wakeup-authorization-expired") end
                if Harness.ValidateNative(step.Request) ~= step.User then error("wakeup-user-changed") end
                step.Granted = true
                channel:SendToClient(Protocol.Message(step.Request, "execute-wakeup-answer"), step.User)
            elseif reply.status == "executed" and step.Granted and not step.Executed then
                if reply.executed ~= true or reply.answerUuid ~= Protocol.Answer then error("wakeup-execution-not-proven") end
                step.Executed = true
                if not step.Context:Checkpoint("created-avatar-intro-answer-executed", { actor = step.Request.actorUuid,
                    dialogId = step.Request.dialogId, answerUuid = Protocol.Answer, executed = true }) then return end
                if not step.Active() or now() >= step.Request.deadlineEpochMs then error("wakeup-execution-expired") end
                pending = nil
                step.Ready()
            elseif reply.status == "failed" then
                local detail = type(reply.errorCode) == "string" and reply.errorCode:sub(1, 512) or "client-failed"
                error("wakeup-client-failed: " .. detail)
            end
        end, debug.traceback)
        if not ok then pending = nil; step.Context:Error("created-avatar-intro-answer-failed", tostring(failure):sub(1, 3500)) end
    end)
end

function Harness.Start(context, request, active, ready)
    initialize()
    if pending then error("wakeup-request-already-active") end
    local user = Harness.ValidateNative(request)
    if not active() or now() >= request.deadlineEpochMs then error("wakeup-request-expired") end
    local step = { Context = context, Request = request, Active = active, Ready = ready, User = user }
    pending = step
    context:Defer(function() if pending == step then pending = nil end end)
    if not context:Checkpoint("created-avatar-intro-answer-request", { actor = request.actorUuid,
        dialogId = request.dialogId, answerUuid = Protocol.Answer, deadlineEpochMs = request.deadlineEpochMs }) then return end
    if not active() or now() >= request.deadlineEpochMs then error("wakeup-request-expired") end
    if Harness.ValidateNative(request) ~= user then error("wakeup-user-changed") end
    channel:SendToClient(Protocol.Message(request, "select-wakeup-answer"), user)
end
return Harness
