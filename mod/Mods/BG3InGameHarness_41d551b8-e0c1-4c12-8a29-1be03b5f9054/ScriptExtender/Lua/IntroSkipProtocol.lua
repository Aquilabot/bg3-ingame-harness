-- Native line skip of the crash cinematic that precedes the generic wake-up dialog.
-- Separate from IntroWakeUpProtocol: the Wake instance is never a skip target.
local Protocol = {
    Channel = "IntroCinematicSkip",
    -- CRA_Crash: the resource the intro wait validates as the crash stage.
    Resource = "14252b06-9d32-43ff-476b-2b2f5f998da0",
    InitialResource = "c6870e25-3c45-386c-0264-965c48731036",
    -- Logical input bound to Space and the right mouse button in the player profile.
    Event = "UISkipDialog",
    -- Dialogue.xaml and Dialogue_c.xaml bind UISkipDialog to this DataContext command through LSInputBinding.
    Command = "SelectorSkipCommand",
    -- The DataContext type of those pages, which the wake answer verifies natively before its own command.
    DialogueContext = "gui::DCDialogue",
    Pages = { Dialogue = true, Dialogue_c = true },
    -- Visuals read per probe, state machine widgets first, so a live page costs a few reads.
    PageSearchLimit = 512,
    IntervalMs = 800,
    -- 96 s of probes cover the measured 77 s crash inside the 120 s intro deadline. Every probe spends it,
    -- including the ones that hold on shown answers.
    MaxAttempts = 120,
    -- Attempts that wait for the replicated DialogState before the crash instance is first seen.
    MatchWaitLimit = 8,
    Reasons = { ["dialog-changed"] = true, ["dialog-not-observed"] = true, ["deadline"] = true,
        ["attempt-budget"] = true, ["stopped"] = true, ["input-unavailable"] = true, ["not-authorized"] = true },
    Identity = { "version", "runId", "scenarioId", "actorUuid", "profileUuid", "dialogId", "resourceUuid",
        "initialResourceUuid", "deadlineEpochMs" },
    -- A probe is an attempt that passed every gate and read the Dialogue page before skipping, holding or
    -- seeing the instance change.
    Counters = { "probes", "commandSkips", "inputSkips", "answerHolds", "pageFound", "pageVisible", "commandFound",
        "canExecuteTrue", "canExecuteFalse", "answersReadable", "commandErrors", "probeErrors", "observationCount" },
    -- The first distinct readings, as "<probe>:<page>,<command>,<canExecute>,<showAnswers>,<path>".
    ObservationLimit = 4,
    -- The values of each slot, mapped to the pool of probes that the counters measure for them. Values in one pool
    -- share its count: absent and limit pages; a page without a usable command, because the command is missing,
    -- the selected character is not the avatar (foreign) or the DataContext is not a DCDialogue (mistyped); and the
    -- input with the probe that saw the instance change after the read (changed).
    Pools = {
        { visible = "visible", hidden = "hidden", error = "error", absent = "missing", limit = "missing" },
        { present = "present", absent = "unusable", foreign = "unusable", mistyped = "unusable", none = "none" },
        { ["true"] = "true", ["false"] = "false", unreadable = "unreadable", none = "none" },
        { ["true"] = "true", ["false"] = "false", unreadable = "unreadable", none = "none" },
        { command = "command", ["command-error"] = "error", hold = "hold", input = "rest", changed = "rest" }
    }
}
local function uuid(value)
    return type(value) == "string" and value:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil
end
function Protocol.Validate(request)
    if type(request) ~= "table" or request.version ~= 1 or not uuid(request.actorUuid) or not uuid(request.profileUuid)
        or type(request.dialogId) ~= "number" or request.dialogId < 0 or request.dialogId % 1 ~= 0
        or type(request.deadlineEpochMs) ~= "number" or request.deadlineEpochMs < 1
        or request.deadlineEpochMs > 9007199254740991 or request.deadlineEpochMs % 1 ~= 0
        or request.resourceUuid ~= Protocol.Resource or request.initialResourceUuid ~= Protocol.InitialResource then
        return false
    end
    for _, key in ipairs({ "runId", "scenarioId" }) do
        local value = request[key]
        if type(value) ~= "string" or #value > 128 or not value:match("^[A-Za-z0-9][A-Za-z0-9._-]*$") then return false end
    end
    return true
end
function Protocol.ValidAttempts(value)
    return type(value) == "number" and value >= 0 and value <= Protocol.MaxAttempts and value % 1 == 0
end
-- Waits count the attempts that found no DialogId before the first match. The wait that exceeds
-- MatchWaitLimit ends the skip with dialog-not-observed, so its report carries MatchWaitLimit + 1.
function Protocol.ValidWaits(value)
    return type(value) == "number" and value >= 0 and value <= Protocol.MatchWaitLimit + 1 and value % 1 == 0
end
-- Returns the probe index and slots of a well formed observation whose slots agree with the driver's decision:
-- only a found page has a command and answers reading, only a present command has a CanExecute reading,
-- shown answers always hold, and, unless the instance changed after the read, an executable command is always
-- tried before the input.
function Protocol.ParseObservation(value)
    if type(value) ~= "string" or #value > 64 then return nil end
    local probe, page, command, can, answers, path = value:match("^([1-9]%d*):(%a+),(%a+),(%a+),(%a+),([%a%-]+)$")
    local slots = { page, command, can, answers, path }
    for index, pools in ipairs(Protocol.Pools) do if slots[index] == nil or pools[slots[index]] == nil then return nil end end
    local found = page == "visible" or page == "hidden"
    if found == (command == "none") or found == (answers == "none") or (command == "present") == (can == "none")
        or (path == "hold") ~= (answers == "true") or path ~= "changed"
        and (path == "command" or path == "command-error") ~= (can == "true" and answers ~= "true") then
        return nil
    end
    return tonumber(probe), slots
end
-- Probes per pool. Each count is exact: shown answers are exactly the holds, and the probes left after holds,
-- commands and command errors are the inputs plus at most the one that saw the instance change.
local function poolCounts(reply)
    local unfound = reply.probes - reply.pageFound
    return {
        { visible = reply.pageVisible, hidden = reply.pageFound - reply.pageVisible, error = reply.probeErrors,
            missing = unfound - reply.probeErrors },
        { present = reply.commandFound, unusable = reply.pageFound - reply.commandFound, none = unfound },
        { ["true"] = reply.canExecuteTrue, ["false"] = reply.canExecuteFalse,
            unreadable = reply.commandFound - reply.canExecuteTrue - reply.canExecuteFalse,
            none = reply.probes - reply.commandFound },
        { ["true"] = reply.answerHolds, ["false"] = reply.answersReadable - reply.answerHolds,
            unreadable = reply.pageFound - reply.answersReadable, none = unfound },
        { command = reply.commandSkips, error = reply.commandErrors, hold = reply.answerHolds,
            rest = reply.probes - reply.answerHolds - reply.commandSkips - reply.commandErrors }
    }
end
-- Bounds every counter by the attempt budget and checks the counters against each other, the end reason and the
-- kept observations. At most one probe ends without a skip or a hold, unavailable input or an instance that changed
-- meanwhile, and only those two reasons follow it. Probes need the match, an unseen crash has none, and the budget
-- ends only when spent.
function Protocol.ValidDiagnostics(reply)
    if type(reply) ~= "table" or not Protocol.ValidAttempts(reply.attempts) then return false end
    for _, key in ipairs(Protocol.Counters) do if not Protocol.ValidAttempts(reply[key]) then return false end end
    local extra, reason = reply.probes - reply.attempts - reply.answerHolds, reply.reason
    if reply.commandSkips + reply.inputSkips ~= reply.attempts or extra < 0 or extra > 1
        or reply.commandSkips + reply.commandErrors > reply.canExecuteTrue
        or reply.observationCount > reply.probes or (reply.probes > 0) ~= (reply.observationCount > 0)
        or reply.probes > 0 and reply.matched ~= true or reason == "dialog-not-observed" and reply.probes ~= 0
        or reason == "attempt-budget" and reply.probes ~= Protocol.MaxAttempts
        or reason == "input-unavailable" and extra ~= 1
        or extra == 1 and reason ~= "input-unavailable" and reason ~= "dialog-changed" then
        return false
    end
    local counts, seen, readings = poolCounts(reply), { {}, {}, {}, {}, {} }, {}
    local kept, previous = math.min(reply.observationCount, Protocol.ObservationLimit), 0
    for index = 1, Protocol.ObservationLimit do
        local value = reply["observation" .. index]
        if index > kept then
            if value ~= nil then return false end
        else
            local probe, slots = Protocol.ParseObservation(value)
            if not probe or probe <= previous or probe > reply.probes or index == 1 and probe ~= 1 then return false end
            local reading = value:match("^%d+:(.*)$")
            -- The probe that saw the instance change is the last one, the one without a skip or a hold.
            if readings[reading] or slots[5] == "changed"
                and (probe ~= reply.probes or extra ~= 1 or reason ~= "dialog-changed") then
                return false
            end
            readings[reading], previous = true, probe
            for slot, slotValue in ipairs(slots) do
                local pool = Protocol.Pools[slot][slotValue]
                seen[slot][pool] = seen[slot][pool] or {}
                seen[slot][pool][slotValue] = true
            end
        end
    end
    -- Every distinct value needs a probe of its pool, so no pool is negative. With every distinct reading kept,
    -- every probe shows in one, so a pool with probes and no reading contradicts the observations.
    local complete = reply.observationCount <= Protocol.ObservationLimit
    for slot, pools in ipairs(counts) do
        for pool, count in pairs(pools) do
            local values = 0
            for _ in pairs(seen[slot][pool] or {}) do values = values + 1 end
            if count < values or complete and count > 0 and values == 0 then return false end
        end
    end
    return true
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
