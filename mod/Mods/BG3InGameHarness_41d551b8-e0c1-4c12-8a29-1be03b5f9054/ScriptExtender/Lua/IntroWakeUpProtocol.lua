-- A single native answer in the disposable campaign's generic wake-up branch.
local Protocol = {
    Resource = "bc30d5e4-ade8-6b64-ef9a-2560a8455623",
    InitialResource = "c67aba56-f03c-06a3-2f3c-a6a0a8625680",
    File = "Mods/Gustav/Story/Dialogs/Act1/Crash/CRA_AvatarWakesUp.lsj",
    Greeting = "6319b2d6-93b2-837a-cb74-f014438234d9",
    Answer = "ad77a614-ccef-0292-c2e6-d48559ea6076",
    Alternative = "5024b947-988a-95c0-2626-f2db8307fd8b",
    Handle = "h2cbce543gb2c9g4b4eg8e0dgf3a1d4e28121",
    AlternativeHandle = "h27ac8afag1c01g46c5g9571gbe1eb0657346",
    Terminal = "6e19668a-6d00-dfd8-4876-de6e0c0cae3f",
    Identity = { "version", "runId", "scenarioId", "actorUuid", "profileUuid", "dialogId", "resourceUuid",
        "initialResourceUuid", "answerUuid", "deadlineEpochMs" }
}
local function uuid(value)
    return type(value) == "string" and value:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil
end
function Protocol.Validate(request)
    if type(request) ~= "table" or request.version ~= 1 or not uuid(request.actorUuid) or not uuid(request.profileUuid)
        or type(request.dialogId) ~= "number" or request.dialogId < 0 or request.dialogId % 1 ~= 0
        or type(request.deadlineEpochMs) ~= "number" or request.deadlineEpochMs < 1
        or request.deadlineEpochMs > 9007199254740991 or request.deadlineEpochMs % 1 ~= 0
        or request.resourceUuid ~= Protocol.Resource or request.initialResourceUuid ~= Protocol.InitialResource
        or request.answerUuid ~= Protocol.Answer then return false end
    for _, key in ipairs({ "runId", "scenarioId" }) do
        local value = request[key]
        if type(value) ~= "string" or #value > 128 or not value:match("^[A-Za-z0-9][A-Za-z0-9._-]*$") then return false end
    end
    return true
end
function Protocol.Same(left, right)
    for _, key in ipairs(Protocol.Identity) do if left[key] ~= right[key] then return false end end
    return true
end
function Protocol.MatchesFile(value)
    if type(value) ~= "string" then return false end
    local normalized = value:gsub("\\", "/")
    return normalized == Protocol.File or normalized:sub(-#Protocol.File - 1) == "/" .. Protocol.File
end
function Protocol.Message(request, operation)
    local message = { operation = operation }
    for _, key in ipairs(Protocol.Identity) do message[key] = request[key] end
    return message
end
return Protocol
