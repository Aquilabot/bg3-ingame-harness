local WakeUp = Ext.Require("IntroWakeUpProtocol.lua")
-- Skip of the spoken lines around the generic wake-up answer. Only an arm with fastIntro uses it.
-- One request names one server-observed node and executes the Dialogue page's SelectorSkipCommand at most once.
-- The greeting is never a target: its answer keeps the exact, separate selection protocol.
local Protocol = {
    Channel = "IntroLineSkip",
    Resource = WakeUp.Resource,
    InitialResource = WakeUp.InitialResource,
    -- CRA_AvatarWakesUp.lsj: the two alternative first lines, 13.15 s each.
    BeforeAnswer = { ["6439dd5f-1688-1463-81ff-8ec7f5ab402b"] = true, ["12339ba3-afe2-b203-e564-504f42ac198f"] = true },
    -- The reply to the answer, 8.96 s in one phase, and the terminal line, 5.86 s.
    AfterAnswer = { ["5a6d9f65-cc43-4d8c-d818-e79322043086"] = true, ["02f2660e-fdcd-c1a8-085a-7507e705ebee"] = true,
        [WakeUp.Terminal] = true },
    -- The page may take about a second to show after its dialog starts, so a request probes it for 3 s.
    IntervalMs = 250,
    MaxProbes = 12,
    -- A node that is still current after RetryMs gets one more request.
    RetryMs = 3000,
    MaxRequestsPerNode = 2,
    MaxRequests = 10,
    Reasons = { executed = true, ["answers-shown"] = true, ["dialog-changed"] = true, ["command-error"] = true,
        ["probe-budget"] = true, deadline = true, ["not-authorized"] = true },
    Identity = { "version", "runId", "scenarioId", "actorUuid", "profileUuid", "dialogId", "resourceUuid",
        "initialResourceUuid", "nodeUuid", "sequence", "deadlineEpochMs" }
}
local function uuid(value)
    return type(value) == "string" and value:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil
end
local function whole(value, low, high)
    return type(value) == "number" and value >= low and value <= high and value % 1 == 0
end
function Protocol.Validate(request)
    if type(request) ~= "table" or request.version ~= 1 or not uuid(request.actorUuid) or not uuid(request.profileUuid)
        or not whole(request.dialogId, 0, 9007199254740991) or not whole(request.deadlineEpochMs, 1, 9007199254740991)
        or not whole(request.sequence, 1, Protocol.MaxRequests)
        or request.resourceUuid ~= Protocol.Resource or request.initialResourceUuid ~= Protocol.InitialResource
        or type(request.nodeUuid) ~= "string"
        or not (Protocol.BeforeAnswer[request.nodeUuid] or Protocol.AfterAnswer[request.nodeUuid]) then
        return false
    end
    for _, key in ipairs({ "runId", "scenarioId" }) do
        local value = request[key]
        if type(value) ~= "string" or #value > 128 or not value:match("^[A-Za-z0-9][A-Za-z0-9._-]*$") then return false end
    end
    return true
end
-- Only the executed reason carries an execution, and an execution needs the page reading that allowed it.
function Protocol.ValidReport(reply)
    return type(reply) == "table" and Protocol.Reasons[reply.reason] == true and type(reply.executed) == "boolean"
        and reply.executed == (reply.reason == "executed") and whole(reply.probes, 0, Protocol.MaxProbes)
        and (reply.observation == nil or type(reply.observation) == "string" and #reply.observation <= 64
            and reply.observation:match("^%a+,%a+,%a+,%a+$") ~= nil)
        and (not reply.executed or reply.observation == "visible,present,true,false")
end
function Protocol.Same(left, right)
    for _, key in ipairs(Protocol.Identity) do if left[key] ~= right[key] then return false end end
    return true
end
function Protocol.Message(request, operation)
    local message = { operation = operation }
    for _, key in ipairs(Protocol.Identity) do message[key] = request[key] end
    return message
end
return Protocol
