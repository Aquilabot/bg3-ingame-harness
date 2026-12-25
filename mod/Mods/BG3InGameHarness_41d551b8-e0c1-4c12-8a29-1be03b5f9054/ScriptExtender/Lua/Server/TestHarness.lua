local PROTOCOL_VERSION = 2
local ARM_PATH = "BG3InGameHarness/TestHarness/arm.json"
local RUNS_ROOT = "BG3InGameHarness/TestHarness/runs/"
local COMMAND_POLL_MS = 100
local ERROR_INPUT_POLL_MS = 100
local ERROR_INPUT_INVALID_MAX_POLLS = 20
local PROTOCOL_INPUT_INVALID_MAX_POLLS = 20
local RESULT_WRITE_RETRY_MS = 100
local RESULT_WRITE_MAX_ATTEMPTS = 300
local TEST_SAVE_SETTLE_MS = 5000
local TEST_SAVE_START_TIMEOUT_MS = 10000
local TEST_SAVE_FINALIZATION_RESERVE_MS = 8000
local CLEANUP_CHECK_POLL_MS = 100
local CLEANUP_CHECK_TIMEOUT_MS = 5000
-- A barrier that is still pending may go on while the command has not expired: leaving Force
-- Turn Based can wait for the world's own turn, which took six to nine seconds when it was
-- measured, and a relaunch of the game costs far more than the wait.
local CLEANUP_BARRIER_TIMEOUT_MS = 20000
local MAX_ASSERTIONS = 4096
local MAX_IDENTIFIER_LENGTH = 100
local MAX_MESSAGE_LENGTH = 4000
-- What an error may take of a message that also tells how the cleanup failed.
local MAX_PRIMARY_LENGTH = 3000
local MAX_RESULT_BYTES = 1048576
local MAX_CHECKPOINTS = 256
local MAX_CHECKPOINT_FIELDS = 32
local MAX_CHECKPOINT_STRING = 512
local MAX_CHECKPOINT_BYTES = 32768
local NEW_CAMPAIGN_SAVE_ID = "__new_campaign__"
local MAX_SESSION_POSITION = 256
local SESSION_RELOAD_POLL_MS = 250
local SESSION_RELOAD_WATCH_MS = 180000

local scenarios = {}
local activeRun = nil
local armedRunId = nil

local TestHarness = {}
local contextExtensions = {}
local finishRun
local startSessionReloadWatch
local sessionReloadWatching = false
-- The world of this Lua state, only in a session that may reuse it: its Baseline, or the
-- Failure to read one, how many scenarios Ran in it and why the last one left it Unsettled.
local loadedWorld = nil

-- ClockEpoch counts whole seconds; these timestamps only place a run inside its window.
local function epochMilliseconds()
    return tonumber(Ext.Timer.ClockEpoch()) * 1000
end

-- Milliseconds from a steady clock, for durations. Nil when Script Extender cannot provide it.
local function monotonicMilliseconds()
    if Ext.Timer == nil or type(Ext.Timer.MonotonicTime) ~= "function" then
        return nil
    end
    local ok, value = pcall(Ext.Timer.MonotonicTime)
    value = ok and math.tointeger(tonumber(value)) or nil
    if value == nil or value < 0 then
        return nil
    end
    return value
end

local function isSafeRunId(runId)
    return type(runId) == "string"
        and #runId >= 1
        and #runId <= 80
        and runId:match("^[A-Za-z0-9][A-Za-z0-9._-]*$") ~= nil
end

local function isSafeScenarioId(scenarioId)
    return type(scenarioId) == "string"
        and #scenarioId >= 1
        and #scenarioId <= 100
        and scenarioId:match("^[A-Za-z0-9][A-Za-z0-9._-]*$") ~= nil
end

local function isSafeSaveId(saveId)
    if type(saveId) ~= "string" then
        return false
    end
    -- Shape only. The runner refuses protected saves and accepts only an exact,
    -- hash-verified fixture before it ever writes the arm.
    return #saveId >= 1
        and #saveId <= 200
        and saveId:match("^[A-Za-z0-9][A-Za-z0-9._-]*$") ~= nil
        and saveId ~= NEW_CAMPAIGN_SAVE_ID
end

local function isUuid(value)
    return type(value) == "string"
        and value:match(
            "^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$"
        ) ~= nil
end

local function isNonBlankString(value)
    return type(value) == "string" and value:match("^%s*$") == nil
end

local function isBoundedNonBlankString(value, maximumLength)
    return isNonBlankString(value) and #value <= maximumLength
end

local function truncateString(value, maximumLength)
    local text = tostring(value)
    if #text <= maximumLength then
        return text
    end
    return text:sub(1, maximumLength)
end

local function hasOnlyKeys(value, allowedKeys)
    for key in pairs(value) do
        if allowedKeys[key] ~= true then
            return false
        end
    end
    return true
end

-- A race may ask for several passives at once: at most two native selectors, told apart by
-- capacity, each filled completely with distinct exact Stats ids (racePassiveGroups).
local function isArrayOf(value, count)
    if type(value) ~= "table" or #value ~= count then return false end
    for key in pairs(value) do
        if type(key) ~= "number" or key < 1 or key > count or key % 1 ~= 0 then return false end
    end
    return true
end

local function validateRacePassiveGroups(groups)
    if type(groups) ~= "table" or #groups < 1 or #groups > 2 or not isArrayOf(groups, #groups) then return false end
    local capacities, ids = {}, {}
    for _, group in ipairs(groups) do
        if type(group) ~= "table" then return false end
        for key in pairs(group) do
            if key ~= "capacity" and key ~= "passiveIds" then return false end
        end
        local capacity = group.capacity
        if type(capacity) ~= "number" or capacity % 1 ~= 0 or capacity < 1 or capacity > 9 or capacities[capacity] then
            return false
        end
        capacities[capacity] = true
        if not isArrayOf(group.passiveIds, capacity) then return false end
        for _, id in ipairs(group.passiveIds) do
            if type(id) ~= "string" or #id > 150 or id:match("^[A-Za-z][A-Za-z0-9_]*$") == nil or ids[id] then
                return false
            end
            ids[id] = true
        end
    end
    return true
end

local function sameRacePassiveGroups(left, right)
    if left == nil or right == nil then return left == nil and right == nil end
    if #left ~= #right then return false end
    for index, group in ipairs(left) do
        local other = right[index]
        if type(other) ~= "table" or group.capacity ~= other.capacity
            or type(other.passiveIds) ~= "table" or #group.passiveIds ~= #other.passiveIds then return false end
        for slot, id in ipairs(group.passiveIds) do
            if other.passiveIds[slot] ~= id then return false end
        end
    end
    return true
end

local function copyRacePassiveGroups(groups)
    if groups == nil then return nil end
    local copy = {}
    for index, group in ipairs(groups) do
        local ids = {}
        for slot, id in ipairs(group.passiveIds) do ids[slot] = id end
        copy[index] = { capacity = group.capacity, passiveIds = ids }
    end
    return copy
end

local CREATION_PLAN_KEYS = {
    kind = true,
    backgroundUuid = true,
    backgroundName = true,
    classUuid = true,
    raceUuid = true,
    subRaceUuid = true,
    racePassiveId = true,
    racePassiveGroups = true,
    requiredTransitionModUuid = true
}

local function validateCreationPlan(plan)
    return type(plan) == "table"
        and hasOnlyKeys(plan, CREATION_PLAN_KEYS)
        and plan.kind == "background"
        and isUuid(plan.backgroundUuid)
        and isNonBlankString(plan.backgroundName)
        and isUuid(plan.requiredTransitionModUuid)
        and (plan.classUuid == nil or isUuid(plan.classUuid))
        and (plan.raceUuid == nil or isUuid(plan.raceUuid))
        and (plan.subRaceUuid == nil or isUuid(plan.raceUuid) and isUuid(plan.subRaceUuid))
        and (plan.racePassiveId == nil or isUuid(plan.raceUuid)
            and type(plan.racePassiveId) == "string" and #plan.racePassiveId <= 150
            and plan.racePassiveId:match("^[A-Za-z][A-Za-z0-9_]*$") ~= nil)
        and (plan.racePassiveGroups == nil or isUuid(plan.raceUuid) and plan.racePassiveId == nil
            and validateRacePassiveGroups(plan.racePassiveGroups))
end

local function isNonNegativeInteger(value)
    return type(value) == "number"
        and value >= 0
        and value == math.floor(value)
end

local function isPositiveInteger(value)
    return isNonNegativeInteger(value) and value > 0
end

local function validateRequiredAssertionIds(value)
    if type(value) ~= "table" or #value > MAX_ASSERTIONS then
        return false
    end
    local seen = {}
    for index, assertionId in ipairs(value) do
        if not isBoundedNonBlankString(assertionId, MAX_IDENTIFIER_LENGTH)
            or seen[assertionId] then
            return false
        end
        seen[assertionId] = true
        if index > MAX_ASSERTIONS then
            return false
        end
    end
    for key in pairs(value) do
        if type(key) ~= "number"
            or key < 1
            or key > #value
            or key ~= math.floor(key) then
            return false
        end
    end
    return true
end

local function sameStringArray(left, right)
    if type(left) ~= "table" or type(right) ~= "table" or #left ~= #right then
        return false
    end
    for index, value in ipairs(left) do
        if right[index] ~= value then
            return false
        end
    end
    return true
end

local function runPath(runId, fileName)
    return RUNS_ROOT .. runId .. "/" .. fileName
end

local function loadJson(filePath)
    local contents = Ext.IO.LoadFile(filePath)
    if contents == nil then
        return nil, "missing"
    end

    local ok, value = pcall(Ext.Json.Parse, contents)
    if not ok or type(value) ~= "table" then
        return nil, "invalid"
    end
    return value, nil
end

local function hasAllowedTarget(mode, saveId, creationPlan)
    if mode == "runtime" then
        return isSafeSaveId(saveId) and creationPlan == nil
    end
    return mode == "character-creation"
        and saveId == NEW_CAMPAIGN_SAVE_ID
        and validateCreationPlan(creationPlan)
end

-- Each policy belongs to one mode. A new campaign either creates one test fixture
-- save or is discarded unsaved; the runtime fixture is never saved.
local function hasAllowedSavePolicy(mode, savePolicy)
    if mode == "runtime" then
        return savePolicy == "never"
    end
    return mode == "character-creation"
        and (savePolicy == "create-test-fixture" or savePolicy == "discard-campaign")
end

local SESSION_KEYS = {
    sessionId = true,
    position = true,
    launchRunId = true,
    previousRunId = true,
    reuseWorld = true
}

-- A session runs several scenarios that never save in one launch. Before each
-- one after the first, the game goes back to the session start: this state
-- reloads the fixture save, or the client state of a discarded campaign returns
-- to the main menu. Position 1 is the launch run; every later position names
-- the run it follows. validateArm already ties each save policy to its mode.
local function validateSessionTarget(arm)
    local session = arm.session
    if session == nil then
        return true
    end
    if type(session) ~= "table"
        or not hasOnlyKeys(session, SESSION_KEYS)
        or arm.savePolicy == "create-test-fixture"
        or not isSafeRunId(session.sessionId)
        or not isSafeRunId(session.launchRunId)
        or not isPositiveInteger(session.position)
        or session.position > MAX_SESSION_POSITION
        or session.reuseWorld ~= nil and (session.reuseWorld ~= true or arm.mode ~= "runtime") then
        return false
    end
    if session.position == 1 then
        return session.launchRunId == arm.runId and session.previousRunId == nil
    end
    return isSafeRunId(session.previousRunId)
        and session.previousRunId ~= arm.runId
        and session.launchRunId ~= arm.runId
end

local function validateArm(arm)
    return type(arm) == "table"
        and arm.schemaVersion == PROTOCOL_VERSION
        and isSafeRunId(arm.runId)
        and isSafeScenarioId(arm.scenarioId)
        and hasAllowedTarget(arm.mode, arm.saveId, arm.creationPlan)
        and hasAllowedSavePolicy(arm.mode, arm.savePolicy)
        and isNonNegativeInteger(arm.createdAtEpochMs)
        and isNonNegativeInteger(arm.expiresAtEpochMs)
        and isPositiveInteger(arm.timeoutMs)
        and validateRequiredAssertionIds(arm.requiredAssertionIds)
        and arm.expiresAtEpochMs > arm.createdAtEpochMs
        and arm.expiresAtEpochMs - arm.createdAtEpochMs == arm.timeoutMs
        and (arm.fastIntro == nil or arm.fastIntro == true and arm.mode == "character-creation")
        and validateSessionTarget(arm)
end

local function validateCommand(command, arm)
    local valid = type(command) == "table"
        and command.schemaVersion == PROTOCOL_VERSION
        and command.runId == arm.runId
        and command.scenarioId == arm.scenarioId
        and command.mode == arm.mode
        and command.saveId == arm.saveId
        and hasAllowedTarget(command.mode, command.saveId, command.creationPlan)
        and hasAllowedSavePolicy(command.mode, command.savePolicy)
        and isNonNegativeInteger(command.createdAtEpochMs)
        and isNonNegativeInteger(command.expiresAtEpochMs)
        and isPositiveInteger(command.timeoutMs)
        and validateRequiredAssertionIds(command.requiredAssertionIds)
        and command.createdAtEpochMs >= arm.createdAtEpochMs
        and command.expiresAtEpochMs <= arm.expiresAtEpochMs
        and command.expiresAtEpochMs > command.createdAtEpochMs
        and command.expiresAtEpochMs - command.createdAtEpochMs == command.timeoutMs
    if not valid then
        return false
    end
    if command.savePolicy ~= arm.savePolicy
        or not sameStringArray(command.requiredAssertionIds, arm.requiredAssertionIds) then
        return false
    end
    if command.mode == "runtime" then
        return arm.creationPlan == nil and command.creationPlan == nil
    end
    return arm.creationPlan ~= nil
        and command.creationPlan.kind == arm.creationPlan.kind
        and command.creationPlan.backgroundUuid == arm.creationPlan.backgroundUuid
        and command.creationPlan.backgroundName == arm.creationPlan.backgroundName
        and command.creationPlan.classUuid == arm.creationPlan.classUuid
        and command.creationPlan.raceUuid == arm.creationPlan.raceUuid
        and command.creationPlan.subRaceUuid == arm.creationPlan.subRaceUuid
        and command.creationPlan.racePassiveId == arm.creationPlan.racePassiveId
        and sameRacePassiveGroups(command.creationPlan.racePassiveGroups, arm.creationPlan.racePassiveGroups)
        and command.creationPlan.requiredTransitionModUuid
            == arm.creationPlan.requiredTransitionModUuid
end

local function saveResult(runId, result)
    local ok, contents = pcall(Ext.Json.Stringify, result)
    if not ok then
        Ext.Utils.PrintError("[BG3 In-Game Harness] Could not serialize BG3 test result: " .. tostring(contents))
        return false
    end

    if #contents > MAX_RESULT_BYTES then
        local replacement = {
            schemaVersion = PROTOCOL_VERSION,
            runId = result.runId,
            scenarioId = result.scenarioId,
            status = "error",
            startedAtEpochMs = result.startedAtEpochMs,
            completedAtEpochMs = result.completedAtEpochMs,
            durationMs = result.durationMs,
            assertions = {},
            error = {
                code = "result-too-large",
                message = "Scenario result exceeded the one MiB harness artifact limit"
            }
        }
        local replacementOk, replacementContents = pcall(Ext.Json.Stringify, replacement)
        if not replacementOk then
            Ext.Utils.PrintError(
                "[BG3 In-Game Harness] Could not serialize the result-too-large fallback"
            )
            return false
        end
        contents = replacementContents
    end

    local saved, writeResult = pcall(
        Ext.IO.SaveFile,
        runPath(runId, "result.json"),
        contents
    )
    if not saved or writeResult ~= true then
        Ext.Utils.PrintError("[BG3 In-Game Harness] Could not write BG3 test result for " .. runId)
        return false
    end
    local verified, persistedContents = pcall(
        Ext.IO.LoadFile,
        runPath(runId, "result.json")
    )
    if not verified or persistedContents ~= contents then
        Ext.Utils.PrintError(
            "[BG3 In-Game Harness] BG3 test result read-back did not match for " .. runId
        )
        return false
    end
    return true
end

local function writeResultWithRetry(runId, result, onComplete)
    local attempts = 0
    local function attemptWrite()
        attempts = attempts + 1
        if saveResult(runId, result) then
            onComplete(true)
            return
        end
        if attempts >= RESULT_WRITE_MAX_ATTEMPTS then
            Ext.Utils.PrintError(
                "[BG3 In-Game Harness] Giving up after "
                    .. tostring(attempts)
                    .. " attempts to persist BG3 test result for "
                    .. runId
            )
            onComplete(false)
            return
        end
        local scheduled, scheduleError = pcall(
            Ext.Timer.WaitForRealtime,
            RESULT_WRITE_RETRY_MS,
            attemptWrite
        )
        if not scheduled then
            Ext.Utils.PrintError(
                "[BG3 In-Game Harness] Could not schedule result write retry: "
                    .. tostring(scheduleError)
            )
            onComplete(false)
        end
    end
    attemptWrite()
end

local function saveProtocolArtifact(filePath, value)
    local serialized, contents = pcall(Ext.Json.Stringify, value)
    if not serialized or type(contents) ~= "string" or #contents > MAX_RESULT_BYTES then
        return false
    end
    local saved, result = pcall(Ext.IO.SaveFile, filePath, contents)
    if not saved or result ~= true then
        return false
    end
    local verified, persisted = pcall(Ext.IO.LoadFile, filePath)
    return verified and persisted == contents
end

local function persistBeforeCleanupDiagnostic(state)
    local captured, persisted = pcall(function()
        local assertions = {}
        for _, assertion in ipairs(state.Assertions) do
            assertions[#assertions + 1] = { id = assertion.id, passed = assertion.passed }
        end
        local diagnostic = {
            schemaVersion = 1,
            runId = state.Command.runId,
            scenarioId = state.Command.scenarioId,
            status = "diagnostic",
            phase = "before-cleanup",
            observedAtEpochMs = epochMilliseconds(),
            initialStatus = state.FinalStatus,
            assertionCount = #assertions,
            assertions = assertions
        }
        if state.FinalError ~= nil then
            diagnostic.initialError = {
                code = truncateString(state.FinalError.code, MAX_IDENTIFIER_LENGTH),
                message = truncateString(state.FinalError.message, MAX_MESSAGE_LENGTH)
            }
        end
        return saveProtocolArtifact(runPath(state.Command.runId, "server-before-cleanup.json"), diagnostic)
    end)
    -- This evidence must precede every cleanup callback and cannot replace a result.
    -- Failed capture or persistence must not delay cleanup or erase the initial error.
    if not captured or not persisted then
        local message = "[BG3 In-Game Harness] Could not persist pre-cleanup diagnostic for "
            .. state.Command.runId .. " (" .. state.Command.scenarioId .. "); initialStatus="
            .. state.FinalStatus .. "; assertionCount=" .. tostring(#state.Assertions)
        if state.FinalError ~= nil then
            message = message .. "; initialError=" .. truncateString(state.FinalError.code, MAX_IDENTIFIER_LENGTH)
                .. ": " .. truncateString(state.FinalError.message, MAX_MESSAGE_LENGTH)
        end
        pcall(Ext.Utils.PrintError, message)
    end
end

local function writeProtocolArtifactWithRetry(filePath, value, label, onComplete)
    local attempts = 0
    local function attemptWrite()
        attempts = attempts + 1
        if saveProtocolArtifact(filePath, value) then
            onComplete(true)
            return
        end
        if attempts >= RESULT_WRITE_MAX_ATTEMPTS then
            Ext.Utils.PrintError(
                "[BG3 In-Game Harness] Giving up after "
                    .. tostring(attempts)
                    .. " attempts to persist "
                    .. label
            )
            onComplete(false)
            return
        end
        local scheduled, scheduleError = pcall(
            Ext.Timer.WaitForRealtime,
            RESULT_WRITE_RETRY_MS,
            attemptWrite
        )
        if not scheduled then
            Ext.Utils.PrintError(
                "[BG3 In-Game Harness] Could not schedule "
                    .. label
                    .. " write retry: "
                    .. tostring(scheduleError)
            )
            onComplete(false)
        end
    end
    attemptWrite()
end

local function readGlobalSwitches()
    if Ext == nil
        or Ext.Utils == nil
        or type(Ext.Utils.GetGlobalSwitches) ~= "function"
    then
        return nil, "global switches are unavailable"
    end
    local read, switches = pcall(Ext.Utils.GetGlobalSwitches)
    if not read or switches == nil then
        return nil, "global switches lookup failed: " .. tostring(switches)
    end
    return switches, nil
end

local function requireAutoSaveSuppressed()
    local switches, switchesError = readGlobalSwitches()
    if switches == nil then
        return false, switchesError
    end
    local read, enabled = pcall(function()
        return switches.CanAutoSave
    end)
    if not read then
        return false, "CanAutoSave read failed: " .. tostring(enabled)
    end
    if enabled ~= false then
        pcall(function()
            switches.CanAutoSave = false
        end)
        return false, "CanAutoSave became enabled outside the authorized save gate"
    end
    return true, nil
end

local function validateAutoSaveGuard(arm)
    local guard, loadError = loadJson(runPath(arm.runId, "autosave-guard.json"))
    return loadError == nil
        and type(guard) == "table"
        and guard.schemaVersion == PROTOCOL_VERSION
        and guard.runId == arm.runId
        and guard.scenarioId == arm.scenarioId
        and guard.status == "suppressed"
        and isNonNegativeInteger(guard.suppressedAtEpochMs)
        and guard.suppressedAtEpochMs >= arm.createdAtEpochMs
        and guard.suppressedAtEpochMs <= arm.expiresAtEpochMs
end

local function errorResult(arm, code, message)
    local now = epochMilliseconds()
    now = math.max(arm.createdAtEpochMs, math.min(now, arm.expiresAtEpochMs))
    writeProtocolArtifactWithRetry(
        runPath(arm.runId, "server-finalizing.json"),
        {
            schemaVersion = PROTOCOL_VERSION,
            runId = arm.runId,
            scenarioId = arm.scenarioId,
            status = "finalizing",
            finalizingAtEpochMs = now
        },
        "pre-scenario server finalization for " .. arm.runId,
        function()
            writeResultWithRetry(arm.runId, {
                schemaVersion = PROTOCOL_VERSION,
                runId = arm.runId,
                scenarioId = arm.scenarioId,
                status = "error",
                startedAtEpochMs = now,
                completedAtEpochMs = now,
                assertions = {},
                error = {
                    code = code,
                    message = message
                }
            }, function() end)
        end
    )
end


local ERROR_INPUTS = {
    {
        FileName = "client-error.json",
        InvalidCode = "invalid-client-error",
        InvalidMessage = "Character creation client wrote an invalid error artifact"
    },
    {
        FileName = "startup-error.json",
        InvalidCode = "invalid-startup-error",
        InvalidMessage = "Character creation startup bridge wrote an invalid error artifact"
    }
}

local function validateErrorInput(value, state)
    return type(value) == "table"
        and value.schemaVersion == PROTOCOL_VERSION
        and value.runId == state.Command.runId
        and value.scenarioId == state.Command.scenarioId
        and value.status == "error"
        and isNonNegativeInteger(value.startedAtEpochMs)
        and isNonNegativeInteger(value.completedAtEpochMs)
        and value.startedAtEpochMs >= state.Arm.createdAtEpochMs
        and value.completedAtEpochMs >= value.startedAtEpochMs
        and value.completedAtEpochMs <= state.Arm.expiresAtEpochMs
        and type(value.assertions) == "table"
        and #value.assertions == 0
        and type(value.error) == "table"
        and isBoundedNonBlankString(value.error.code, MAX_IDENTIFIER_LENGTH)
        and isBoundedNonBlankString(value.error.message, MAX_MESSAGE_LENGTH)
end

local function readErrorInput(state)
    for _, input in ipairs(ERROR_INPUTS) do
        local value, loadError = loadJson(runPath(state.Command.runId, input.FileName))
        if loadError ~= "missing" then
            if loadError ~= nil or not validateErrorInput(value, state) then
                local invalidPolls = (state.ErrorInputInvalidPolls[input.FileName] or 0) + 1
                state.ErrorInputInvalidPolls[input.FileName] = invalidPolls
                if invalidPolls < ERROR_INPUT_INVALID_MAX_POLLS then
                    return nil, true
                end
                return {
                    code = input.InvalidCode,
                    message = input.InvalidMessage
                }, false
            end
            state.ErrorInputInvalidPolls[input.FileName] = nil
            return {
                code = value.error.code,
                message = value.error.message
            }, false
        end
        state.ErrorInputInvalidPolls[input.FileName] = nil
    end
    return nil, false
end

-- Why the world of a finished run may not even be compared, or nil. A run that passed or
-- failed, or that its own scenario ended with an error, got here through a settled cleanup
-- barrier, its cleanup and the checks after it. Every other error was written by the harness: a
-- timeout, whose steps may still be running, a cleanup that failed or was withheld, or a broken
-- protocol.
local function unsettledWorld(state, persisted, status, errorValue)
    if not persisted then return "the result of the previous scenario was not persisted" end
    if state.CleanupFailure ~= nil then return "the previous scenario did not end cleanly: " .. state.CleanupFailure end
    if status ~= "error" or errorValue.code == "cleanup-found-fault"
        or state.OwnErrorCode ~= nil and errorValue.code == state.OwnErrorCode then return nil end
    return "the previous scenario did not end cleanly: " .. tostring(errorValue.code)
end

local function persistFinalResult(state, status, errorValue)
    local completedAtEpochMs = math.max(
        state.StartedAtEpochMs,
        math.min(epochMilliseconds(), state.Command.expiresAtEpochMs)
    )
    local result = {
        schemaVersion = PROTOCOL_VERSION,
        runId = state.Command.runId,
        scenarioId = state.Command.scenarioId,
        status = status,
        startedAtEpochMs = state.StartedAtEpochMs,
        completedAtEpochMs = completedAtEpochMs,
        assertions = state.Assertions
    }
    local finishedAtMonotonicMs = monotonicMilliseconds()
    if state.StartedAtMonotonicMs ~= nil and finishedAtMonotonicMs ~= nil
        and finishedAtMonotonicMs >= state.StartedAtMonotonicMs then
        result.durationMs = finishedAtMonotonicMs - state.StartedAtMonotonicMs
    end
    if errorValue ~= nil then
        result.error = {
            code = truncateString(errorValue.code, MAX_IDENTIFIER_LENGTH),
            message = truncateString(errorValue.message, MAX_MESSAGE_LENGTH)
        }
    end

    writeResultWithRetry(state.Command.runId, result, function(persisted)
        state.Completed = true
        if not persisted then
            Ext.Utils.PrintError(
                "[BG3 In-Game Harness] BG3 test run ended without a persisted result: "
                    .. state.Command.runId
            )
        end
        if activeRun == state then
            activeRun = nil
        end
        if loadedWorld ~= nil then
            loadedWorld.Unsettled = unsettledWorld(state, persisted, status, errorValue)
        end
        if persisted then
            startSessionReloadWatch(state.Arm)
        end
    end)
end

local function requestAutoSave(state)
    local switches, switchesError = readGlobalSwitches()
    if switches == nil then
        return false, switchesError
    end
    local read, initiallyEnabled = pcall(function()
        return switches.CanAutoSave
    end)
    if not read or initiallyEnabled ~= false then
        return false, "autosave gate was not closed before the authorized request"
    end
    local subscription = nil
    local closed = false
    state.CloseSaveGate = function()
        if closed then return state.SaveGateError == nil, state.SaveGateError end
        closed = true
        local restored, gateClosed = pcall(function()
            local currentSwitches = Ext.Utils.GetGlobalSwitches()
            currentSwitches.CanAutoSave = false
            return currentSwitches.CanAutoSave == false
        end)
        if subscription ~= nil then
            pcall(function() Ext.Events.GameStateChanged:Unsubscribe(subscription) end)
        end
        if not restored or not gateClosed then
            state.SaveGateError = "autosave gate did not close after the authorized request"
        end
        return state.SaveGateError == nil, state.SaveGateError
    end
    local subscribed, subscriptionOrError = pcall(function()
        return Ext.Events.GameStateChanged:Subscribe(function(event)
            if tostring(event.ToState) == "Save" then
                state.SaveStarted = true
                state.CloseSaveGate()
            end
        end)
    end)
    if not subscribed then
        state.CloseSaveGate()
        return false, "save state subscription failed: " .. tostring(subscriptionOrError)
    end
    subscription = subscriptionOrError
    local opened, gateOpen = pcall(function()
        switches.CanAutoSave = true
        return switches.CanAutoSave == true
    end)
    if not opened or not gateOpen then
        state.CloseSaveGate()
        return false, "autosave gate could not be opened for the authorized request"
    end

    -- Osiris functions are engine proxies. Protect lookup and invocation together.
    -- AutoSave queues engine work; the Save event closes the gate after it starts.
    local requested, requestError = pcall(function()
        Osi.AutoSave()
    end)
    if not requested then
        local restored, restoreError = state.CloseSaveGate()
        return false, restored and ("autosave request failed: " .. tostring(requestError)) or restoreError
    end
    return true, nil
end

-- A cleanup that failed makes the run an error, but never hides what the scenario had failed for:
-- the first error keeps its code and comes first, and without one the failed assertions do.
-- The code of the cleanup alone would be all that a report shows.
local function cleanupFailed(state, code, reason)
    state.CleanupFailure = state.CleanupFailure or code
    local first = state.FinalError
    if first == nil then
        local failed = {}
        for _, assertion in ipairs(state.Assertions) do
            if not assertion.passed then failed[#failed + 1] = assertion.id end
        end
        if #failed > 0 then reason = "failed assertions: " .. table.concat(failed, ", ") .. "; the cleanup failed too: " .. reason end
    else
        reason = truncateString(first.message, MAX_PRIMARY_LENGTH) .. "; the cleanup failed too, " .. code .. ": " .. reason
        code = first.code
    end
    state.FinalStatus = "error"
    state.FinalError = { code = code, message = truncateString(reason, MAX_MESSAGE_LENGTH) }
end

local function runCleanup(state)
    if state.CleanupDone then
        return
    end
    state.CleanupDone = true
    local cleanupErrors = {}
    for index = #state.CleanupCallbacks, 1, -1 do
        local ok, cleanupError = xpcall(
            state.CleanupCallbacks[index],
            function(value)
                return tostring(value)
            end
        )
        if not ok then
            table.insert(cleanupErrors, cleanupError)
        end
    end
    if #cleanupErrors > 0 then
        cleanupFailed(state, "scenario-cleanup-error", table.concat(cleanupErrors, "; "))
    end
end

local function persistStateResult(state)
    runCleanup(state)
    if state.CleanupCheckStarted then return end
    state.CleanupCheckStarted = true
    local waitedMs = 0
    local function completeCleanupError(message)
        cleanupFailed(state, "scenario-cleanup-error", message)
        persistFinalResult(state, state.FinalStatus, state.FinalError)
    end
    local function poll()
        if state.Completed then return end
        local pending, failures = {}, {}
        for _, check in ipairs(state.CleanupChecks or {}) do
            local ok, clean, detail = pcall(check.Run)
            if not ok or type(clean) ~= "boolean" then
                table.insert(failures, check.Label .. ": " .. tostring(clean))
            elseif not clean then
                table.insert(pending, check.Label .. (detail ~= nil and " (" .. truncateString(tostring(detail), 400) .. ")" or ""))
            end
        end
        if #failures > 0 then
            completeCleanupError(table.concat(failures, "; "))
        elseif #pending == 0 then
            persistFinalResult(state, state.FinalStatus, state.FinalError)
        elseif waitedMs >= CLEANUP_CHECK_TIMEOUT_MS then
            completeCleanupError("Cleanup did not settle: " .. table.concat(pending, "; "))
        else
            waitedMs = waitedMs + CLEANUP_CHECK_POLL_MS
            local scheduled, scheduleError = pcall(Ext.Timer.WaitForRealtime, CLEANUP_CHECK_POLL_MS, poll)
            if not scheduled then
                completeCleanupError("Cleanup check timer failed: " .. tostring(scheduleError))
            end
        end
    end
    poll()
end

local function setFinalError(state, code, message)
    state.FinalStatus = "error"
    state.FinalError = {
        code = code,
        message = truncateString(message, MAX_MESSAGE_LENGTH)
    }
end

local function scheduleStatePoll(state, callback, failureCode, failureMessage)
    local scheduled, timerOrError = pcall(
        Ext.Timer.WaitForRealtime,
        ERROR_INPUT_POLL_MS,
        function()
            state.FinalizationRetryTimer = nil
            callback()
        end
    )
    if scheduled then
        state.FinalizationRetryTimer = timerOrError
        return true
    end
    setFinalError(
        state,
        failureCode,
        failureMessage .. ": " .. tostring(timerOrError)
    )
    persistStateResult(state)
    return false
end

local function validateProducerClosed(value, state, requireFinalizationEcho)
    local valid = type(value) == "table"
        and value.schemaVersion == PROTOCOL_VERSION
        and value.runId == state.Command.runId
        and value.scenarioId == state.Command.scenarioId
        and value.status == "closed"
        and isNonNegativeInteger(value.closedAtEpochMs)
        and value.closedAtEpochMs >= state.Arm.createdAtEpochMs
        and value.closedAtEpochMs <= state.Arm.expiresAtEpochMs
    if not valid then
        return false
    end
    if not requireFinalizationEcho then
        return true
    end
    return isNonNegativeInteger(value.finalizingAtEpochMs)
        and value.finalizingAtEpochMs == state.FinalizingAtEpochMs
        and value.closedAtEpochMs >= value.finalizingAtEpochMs
end

local function readProducerClosed(state, fileName, requireFinalizationEcho)
    local value, loadError = loadJson(runPath(state.Command.runId, fileName))
    if loadError == "missing" then
        return false, false, nil
    end
    if loadError ~= nil or not validateProducerClosed(value, state, requireFinalizationEcho) then
        local invalidPolls = (state.ProtocolInputInvalidPolls[fileName] or 0) + 1
        state.ProtocolInputInvalidPolls[fileName] = invalidPolls
        if invalidPolls < PROTOCOL_INPUT_INVALID_MAX_POLLS then
            return false, true, nil
        end
        return false, false, {
            code = "invalid-producer-closure",
            message = "Invalid producer closure artifact: " .. fileName
        }
    end
    state.ProtocolInputInvalidPolls[fileName] = nil
    return true, false, nil
end

local function validateSaveIntentAck(value, state)
    return type(value) == "table"
        and value.schemaVersion == PROTOCOL_VERSION
        and value.runId == state.Command.runId
        and value.scenarioId == state.Command.scenarioId
        and value.status == "acknowledged"
        and value.intentId == state.SaveIntentId
        and isNonNegativeInteger(value.acknowledgedAtEpochMs)
        and value.acknowledgedAtEpochMs >= state.SaveIntentAtEpochMs
        and value.acknowledgedAtEpochMs <= state.Command.expiresAtEpochMs
end

local function readSaveIntentAck(state)
    local fileName = "save-intent-ack.json"
    local value, loadError = loadJson(runPath(state.Command.runId, fileName))
    if loadError == "missing" then
        return nil, false
    end
    if loadError ~= nil or not validateSaveIntentAck(value, state) then
        local invalidPolls = (state.ProtocolInputInvalidPolls[fileName] or 0) + 1
        state.ProtocolInputInvalidPolls[fileName] = invalidPolls
        if invalidPolls < PROTOCOL_INPUT_INVALID_MAX_POLLS then
            return nil, true
        end
        return {
            code = "invalid-save-intent-ack",
            message = "Save intent acknowledgement is invalid"
        }, false
    end
    state.ProtocolInputInvalidPolls[fileName] = nil
    return value, false
end

local pollSaveIntentAck

local function executeAuthorizedSave(state)
    local remainingMs = state.Command.expiresAtEpochMs - epochMilliseconds()
    if remainingMs < TEST_SAVE_SETTLE_MS + 500 then
        setFinalError(
            state,
            "test-save-deadline-insufficient",
            "Not enough run time remains to settle the test save"
        )
        persistStateResult(state)
        return
    end

    local requestedAtEpochMs = math.max(
        state.SaveIntentAtEpochMs,
        state.SaveAcknowledgedAtEpochMs,
        math.min(epochMilliseconds(), state.Command.expiresAtEpochMs)
    )
    writeProtocolArtifactWithRetry(
        runPath(state.Command.runId, "save-request.json"),
        {
            schemaVersion = PROTOCOL_VERSION,
            runId = state.Command.runId,
            scenarioId = state.Command.scenarioId,
            status = "requested",
            intentId = state.SaveIntentId,
            requestedAtEpochMs = requestedAtEpochMs
        },
        "save request for " .. state.Command.runId,
        function(persisted)
            if not persisted then
                setFinalError(
                    state,
                    "test-save-request-evidence-failed",
                    "Could not persist the authorized save request"
                )
                persistStateResult(state)
                return
            end
            if state.Command.expiresAtEpochMs - epochMilliseconds()
                < TEST_SAVE_SETTLE_MS + 500 then
                setFinalError(
                    state,
                    "test-save-deadline-insufficient",
                    "Save request evidence completed too close to the run deadline"
                )
                persistStateResult(state)
                return
            end
            local guardOk, guardError = requireAutoSaveSuppressed()
            if not guardOk then
                setFinalError(state, "autosave-guard-lost", guardError)
                persistStateResult(state)
                return
            end
            local requested, requestError = requestAutoSave(state)
            if not requested then
                setFinalError(state, "test-save-request-failed", requestError)
                persistStateResult(state)
                return
            end
            local saveStartDeadline = math.min(
                epochMilliseconds() + TEST_SAVE_START_TIMEOUT_MS,
                state.Command.expiresAtEpochMs - TEST_SAVE_SETTLE_MS - 500
            )
            local function failSaveStart(code, message)
                local restored, restoreError = state.CloseSaveGate()
                setFinalError(state, restored and code or "autosave-guard-lost", restored and message or restoreError)
                persistStateResult(state)
            end
            local waitForSaveStart
            waitForSaveStart = function()
                if not state.SaveStarted then
                    if epochMilliseconds() >= saveStartDeadline then
                        failSaveStart("test-save-start-timeout", "The authorized AutoSave did not enter Save within its deadline")
                        return
                    end
                    local scheduled, timerOrError = pcall(Ext.Timer.WaitForRealtime, ERROR_INPUT_POLL_MS, waitForSaveStart)
                    if not scheduled then
                        failSaveStart("test-save-start-schedule-failed", tostring(timerOrError))
                    end
                    return
                end
                if state.SaveGateError ~= nil then
                    failSaveStart("autosave-guard-lost", state.SaveGateError)
                    return
                end
                state.SaveExecuted = true
                local scheduled, scheduleError = pcall(
                    Ext.Timer.WaitForRealtime,
                    TEST_SAVE_SETTLE_MS,
                    function()
                        state.SaveSettleTimer = nil
                        local stillSuppressed, suppressionError = requireAutoSaveSuppressed()
                        if not stillSuppressed then
                            setFinalError(state, "autosave-guard-lost", suppressionError)
                        end
                        persistStateResult(state)
                    end
                )
                if scheduled then
                    state.SaveSettleTimer = scheduleError
                    return
                end
                Ext.Utils.PrintError(
                    "[BG3 In-Game Harness] Could not schedule test save settlement: "
                        .. tostring(scheduleError)
                )
                setFinalError(
                    state,
                    "test-save-settle-schedule-failed",
                    tostring(scheduleError)
                )
                persistStateResult(state)
            end
            waitForSaveStart()
        end
    )
end

pollSaveIntentAck = function(state)
    if state.Completed then
        return
    end
    local guardOk, guardError = requireAutoSaveSuppressed()
    if not guardOk then
        setFinalError(state, "autosave-guard-lost", guardError)
        persistStateResult(state)
        return
    end
    if state.Command.expiresAtEpochMs - epochMilliseconds()
        < TEST_SAVE_SETTLE_MS + 500 then
        setFinalError(
            state,
            "test-save-intent-timeout",
            "Save intent was not acknowledged before its effect deadline"
        )
        persistStateResult(state)
        return
    end
    local acknowledgement, pending = readSaveIntentAck(state)
    if pending or acknowledgement == nil then
        scheduleStatePoll(
            state,
            function()
                pollSaveIntentAck(state)
            end,
            "save-intent-poll-failed",
            "Could not poll the save intent acknowledgement"
        )
        return
    end
    if acknowledgement.code ~= nil then
        setFinalError(state, acknowledgement.code, acknowledgement.message)
        persistStateResult(state)
        return
    end
    state.SaveAcknowledgedAtEpochMs = acknowledgement.acknowledgedAtEpochMs
    executeAuthorizedSave(state)
end

local function startSaveIntent(state)
    local remainingMs = state.Command.expiresAtEpochMs - epochMilliseconds()
    if remainingMs < TEST_SAVE_FINALIZATION_RESERVE_MS then
        setFinalError(
            state,
            "test-save-deadline-insufficient",
            "Not enough run time remains to authorize and settle the test save"
        )
        persistStateResult(state)
        return
    end
    state.SaveIntentId = state.Command.runId .. ".save1"
    state.SaveIntentAtEpochMs = math.max(
        state.StartedAtEpochMs,
        math.min(epochMilliseconds(), state.Command.expiresAtEpochMs)
    )
    writeProtocolArtifactWithRetry(
        runPath(state.Command.runId, "save-intent.json"),
        {
            schemaVersion = PROTOCOL_VERSION,
            runId = state.Command.runId,
            scenarioId = state.Command.scenarioId,
            status = "intent",
            intentId = state.SaveIntentId,
            intentAtEpochMs = state.SaveIntentAtEpochMs
        },
        "save intent for " .. state.Command.runId,
        function(persisted)
            if not persisted then
                setFinalError(
                    state,
                    "test-save-intent-write-failed",
                    "Could not persist the save intent"
                )
                persistStateResult(state)
                return
            end
            pollSaveIntentAck(state)
        end
    )
end

local continueFinalization

continueFinalization = function(state)
    if state.Completed then
        return
    end
    local guardOk, guardError = requireAutoSaveSuppressed()
    if not guardOk then
        setFinalError(state, "autosave-guard-lost", guardError)
        persistStateResult(state)
        return
    end

    local inputError, inputPending = readErrorInput(state)
    if inputPending then
        scheduleStatePoll(
            state,
            function()
                continueFinalization(state)
            end,
            "error-input-read-failed",
            "Could not settle an error input"
        )
        return
    end
    if inputError ~= nil then
        state.FinalStatus = "error"
        state.FinalError = inputError
    end

    if state.FinalStatus ~= "passed" or not state.SaveRequested then
        persistStateResult(state)
        return
    end

    local startupClosed, startupPending, startupError = readProducerClosed(
        state,
        "startup-closed.json",
        false
    )
    local clientClosed, clientPending, clientError = readProducerClosed(
        state,
        "client-closed.json",
        true
    )
    local closureError = startupError or clientError
    if closureError ~= nil then
        state.FinalStatus = "error"
        state.FinalError = closureError
        persistStateResult(state)
        return
    end
    if not startupClosed or not clientClosed or startupPending or clientPending then
        if epochMilliseconds() >= state.Command.expiresAtEpochMs then
            setFinalError(
                state,
                "producer-close-timeout",
                "Client or startup error producer did not close before the run deadline"
            )
            persistStateResult(state)
            return
        end
        scheduleStatePoll(
            state,
            function()
                continueFinalization(state)
            end,
            "producer-close-poll-failed",
            "Could not poll producer closure artifacts"
        )
        return
    end

    local sealedInputError, sealedInputPending = readErrorInput(state)
    if sealedInputPending then
        scheduleStatePoll(
            state,
            function()
                continueFinalization(state)
            end,
            "error-input-read-failed",
            "Could not settle a sealed error input"
        )
        return
    end
    if sealedInputError ~= nil then
        state.FinalStatus = "error"
        state.FinalError = sealedInputError
        persistStateResult(state)
        return
    end

    runCleanup(state)
    if state.FinalStatus ~= "passed" then
        persistStateResult(state)
        return
    end
    startSaveIntent(state)
end

-- `own` marks an error that the scenario itself ended with.
finishRun = function(state, status, errorValue, own)
    if state.Completed or state.Finalizing then
        return
    end
    state.OwnErrorCode = own and errorValue.code or nil
    state.Finalizing = true
    state.FinalStatus = status
    state.FinalError = errorValue
    if state.TimeoutTimer ~= nil then
        pcall(Ext.Timer.Cancel, state.TimeoutTimer)
    end
    if state.ErrorInputTimer ~= nil then
        pcall(Ext.Timer.Cancel, state.ErrorInputTimer)
    end
    persistBeforeCleanupDiagnostic(state)
    local function finalize()
        runCleanup(state)
        state.FinalizingAtEpochMs = math.max(
            state.StartedAtEpochMs,
            math.min(epochMilliseconds(), state.Command.expiresAtEpochMs)
        )
        writeProtocolArtifactWithRetry(
            runPath(state.Command.runId, "server-finalizing.json"),
            {
                schemaVersion = PROTOCOL_VERSION,
                runId = state.Command.runId,
                scenarioId = state.Command.scenarioId,
                status = "finalizing",
                finalizingAtEpochMs = state.FinalizingAtEpochMs
            },
            "server finalization for " .. state.Command.runId,
            function(persisted)
                if not persisted then
                    setFinalError(
                        state,
                        "server-finalization-write-failed",
                        "Could not persist the server finalization marker"
                    )
                    persistStateResult(state)
                    return
                end
                continueFinalization(state)
            end
        )
    end

    local function withholdCleanup(reason)
        -- The runner closes this disposable world without saving. Keep actors
        -- alive until then if a client task might still refer to them.
        state.CleanupDone = true
        state.CleanupChecks = {}
        cleanupFailed(state, "scenario-cleanup-barrier-error",
            "Cleanup barrier did not settle; fixture cleanup withheld: " .. reason)
        finalize()
    end
    local waited = 0
    local function awaitBarriers()
        local pending, failures, faults = {}, {}, {}
        for _, check in ipairs(state.CleanupBarriers or {}) do
            -- A settled barrier may add { Fault = message }: the run fails, the cleanup proceeds.
            local ok, settled, extra = pcall(check.Run)
            if not ok or type(settled) ~= "boolean" then
                failures[#failures + 1] = check.Label .. ": " .. tostring(settled)
            elseif not settled then pending[#pending + 1] = check.Label
            elseif type(extra) == "table" and type(extra.Fault) == "string" then faults[#faults + 1] = extra.Fault end
        end
        if #failures == 0 and #pending == 0 then
            if #faults > 0 then
                local message = table.concat(faults, "; ")
                if state.FinalError ~= nil then
                    setFinalError(state, state.FinalError.code, state.FinalError.message .. "; " .. message)
                else setFinalError(state, "cleanup-found-fault", message) end
            end
            finalize()
            return
        end
        local expired = waited >= CLEANUP_BARRIER_TIMEOUT_MS
            or waited >= CLEANUP_CHECK_TIMEOUT_MS and epochMilliseconds() >= state.Command.expiresAtEpochMs - 2000
        if #failures > 0 or expired then
            withholdCleanup(table.concat(#failures > 0 and failures or pending, "; "))
            return
        end
        waited = waited + CLEANUP_CHECK_POLL_MS
        local ok, failure = pcall(Ext.Timer.WaitForRealtime, CLEANUP_CHECK_POLL_MS, awaitBarriers)
        if not ok then withholdCleanup("Cannot poll cleanup: " .. tostring(failure)) end
    end
    awaitBarriers()
end

local function observeErrorInput(state)
    local inputError, pending = readErrorInput(state)
    if pending then
        return false, true
    end
    if inputError == nil then
        return false, false
    end
    finishRun(state, "error", inputError)
    return true, false
end

local function waitForErrorInput(state)
    state.ErrorInputTimer = Ext.Timer.WaitForRealtime(ERROR_INPUT_POLL_MS, function()
        state.ErrorInputTimer = nil
        if state.Completed or state.Finalizing then
            return
        end
        local guardOk, guardError = requireAutoSaveSuppressed()
        if not guardOk then
            finishRun(state, "error", {
                code = "autosave-guard-lost",
                message = guardError
            })
            return
        end
        local observed = observeErrorInput(state)
        if observed then
            return
        end
        waitForErrorInput(state)
    end)
end

-- A run that command, arm and registration all end without a save: the runtime scenarios on
-- the fixed save and the new campaigns that are discarded. Only these own a fixture, and the
-- cleanup that a fixture and its turns need.
local function neverSaves(state)
    if state.Command.mode == "runtime" then return state.Command.savePolicy == "never" end
    return state.Command.mode == "character-creation" and state.Command.savePolicy == "discard-campaign"
        and state.Command.saveId == NEW_CAMPAIGN_SAVE_ID and state.Scenario.SavePolicy == "discard-campaign"
end

-- What the context asks of its arguments. Your own offline tests may call these very functions
-- from their context double, so that they refuse what a run in the game would refuse, such as a
-- list among the fields of a checkpoint.
function TestHarness.CheckCheckpoint(phase, fields)
    if type(phase) ~= "string" or #phase == 0 or #phase > 100
        or not phase:match("^[A-Za-z0-9][A-Za-z0-9._-]*$")
        or type(fields) ~= "table" or getmetatable(fields) ~= nil then
        error("Checkpoints require a bounded phase and a plain scalar field map")
    end
    local data, count = {}, 0
    for key, value in pairs(fields) do
        count = count + 1
        local kind = type(value)
        if count > MAX_CHECKPOINT_FIELDS or type(key) ~= "string" or #key == 0 or #key > 64
            or not key:match("^[A-Za-z][A-Za-z0-9_]*$")
            or (kind ~= "string" and kind ~= "number" and kind ~= "boolean")
            or (kind == "number" and (value ~= value or value == math.huge or value == -math.huge)) then
            error("Checkpoint fields must be at most " .. MAX_CHECKPOINT_FIELDS
                .. " named strings, finite numbers or booleans, refused at " .. tostring(key):sub(1, 64))
        end
        if kind == "string" and #value > MAX_CHECKPOINT_STRING then
            error("Checkpoint field " .. key .. " of " .. phase .. " holds " .. #value .. " bytes, over the limit of "
                .. MAX_CHECKPOINT_STRING .. ": print a list or a long text to the log instead")
        end
        data[key] = value
    end
    return data
end

function TestHarness.CheckCheckpointCount(count)
    if count > MAX_CHECKPOINTS then error("Scenario checkpoint limit exceeded") end
end

function TestHarness.CheckAssertion(id, passed, message, recorded)
    if not isBoundedNonBlankString(id, MAX_IDENTIFIER_LENGTH) or recorded then
        error("Scenario assertions require unique identifiers of at most 100 characters")
    end
    if type(passed) ~= "boolean"
        or not isBoundedNonBlankString(message, MAX_MESSAGE_LENGTH) then
        error("Scenario assertions require a boolean result and a message of at most 4000 characters")
    end
end

function TestHarness.CheckCleanup(callback)
    if type(callback) ~= "function" then
        error("Scenario cleanup requires a callback")
    end
end

function TestHarness.CheckCleanupPredicate(label, callback)
    if not isBoundedNonBlankString(label, 1000) or type(callback) ~= "function" then
        error("Cleanup checks and barriers require a label and a predicate")
    end
end

function TestHarness.CheckError(code, message)
    if not isBoundedNonBlankString(code, MAX_IDENTIFIER_LENGTH)
        or not isBoundedNonBlankString(message, MAX_MESSAGE_LENGTH) then
        error("Scenario errors require bounded non-empty code and message strings")
    end
end

local function createContext(state)
    local context = {}

    -- Synchronous read-back is deliberate: callers must not emit their next effect
    -- unless this returns true. No delayed retry can resume an expired scenario.
    function context:Checkpoint(phase, fields)
        if state.Completed or state.Finalizing then return false end
        local data = TestHarness.CheckCheckpoint(phase, fields)
        local sequence = (state.CheckpointSequence or 0) + 1
        TestHarness.CheckCheckpointCount(sequence)
        state.CheckpointSequence = sequence
        local filePath = runPath(state.Command.runId, string.format("checkpoint-%04d.json", sequence))
        local value = { schemaVersion = 1, runId = state.Command.runId, scenarioId = state.Command.scenarioId,
            sequence = sequence, phase = phase, observedAtEpochMs = epochMilliseconds(), fields = data }
        local serialized, contents = pcall(Ext.Json.Stringify, value)
        local saved, result, verified, persisted = false, nil, false, nil
        if serialized and type(contents) == "string" and #contents <= MAX_CHECKPOINT_BYTES then
            saved, result = pcall(Ext.IO.SaveFile, filePath, contents)
            if saved and result == true then verified, persisted = pcall(Ext.IO.LoadFile, filePath) end
        end
        if not saved or result ~= true or not verified or persisted ~= contents then
            finishRun(state, "error", { code = "checkpoint-write-failed",
                message = "Could not persist checkpoint " .. tostring(sequence) .. " (" .. phase .. ")" })
            return false
        end
        return not state.Completed and not state.Finalizing
    end

    function context:Assert(id, passed, message, expected, actual)
        if state.Completed or state.Finalizing then
            return
        end
        TestHarness.CheckAssertion(id, passed, message, id ~= nil and state.AssertionIds[id])
        if #state.Assertions >= MAX_ASSERTIONS then
            error("Scenario cannot emit more than 4096 assertions")
        end

        state.AssertionIds[id] = true
        local assertion = {
            id = id,
            passed = passed,
            message = message
        }
        if expected ~= nil then
            assertion.expected = truncateString(expected, MAX_MESSAGE_LENGTH)
        end
        if actual ~= nil then
            assertion.actual = truncateString(actual, MAX_MESSAGE_LENGTH)
        end
        table.insert(state.Assertions, assertion)
    end

    function context:Defer(callback)
        if state.Completed or state.Finalizing then
            return
        end
        TestHarness.CheckCleanup(callback)
        table.insert(state.CleanupCallbacks, callback)
    end

    -- callback answers true once clean, or false and, when it knows, what it still waits for.
    function context:DeferCheck(label, callback)
        if state.Completed or state.Finalizing or not neverSaves(state) then
            error("Cleanup checks require an active runtime scenario without saving or a discarded new campaign")
        end
        TestHarness.CheckCleanupPredicate(label, callback)
        state.CleanupChecks = state.CleanupChecks or {}
        table.insert(state.CleanupChecks, { Label = label, Run = callback })
    end

    function context:BeforeCleanup(label, callback)
        local permitted = neverSaves(state)
            or (state.Command.mode == "character-creation" and state.Command.savePolicy == "create-test-fixture"
                and state.Command.saveId == "__new_campaign__" and state.Scenario.SavePolicy == "create-test-fixture")
        if state.Completed or state.Finalizing or not permitted then
            error("Cleanup barriers require an active permitted scenario")
        end
        TestHarness.CheckCleanupPredicate(label, callback)
        state.CleanupBarriers = state.CleanupBarriers or {}
        table.insert(state.CleanupBarriers, { Label = label, Run = callback })
    end

    function context:GetCreationPlan()
        local plan = state.Command.creationPlan
        if plan == nil then
            return nil
        end
        return {
            kind = plan.kind,
            backgroundUuid = plan.backgroundUuid,
            backgroundName = plan.backgroundName,
            classUuid = plan.classUuid,
            raceUuid = plan.raceUuid,
            subRaceUuid = plan.subRaceUuid,
            racePassiveId = plan.racePassiveId,
            racePassiveGroups = copyRacePassiveGroups(plan.racePassiveGroups),
            requiredTransitionModUuid = plan.requiredTransitionModUuid
        }
    end

    function context:GetDeadlineEpochMs()
        if activeRun ~= state or state.Completed or state.Finalizing then return nil end
        local currentTime = epochMilliseconds()
        if currentTime < state.Command.createdAtEpochMs or currentTime >= state.Command.expiresAtEpochMs then return nil end
        return state.Command.expiresAtEpochMs
    end

    function context:CreateFixture()
        -- A fixture never saves; a fixture-creating campaign keeps refusing it.
        if state.Completed or state.Finalizing or not neverSaves(state) then
            error("Runtime fixtures require an active runtime scenario without saving or a discarded new campaign")
        end
        if state.RuntimeFixtures == nil then
            Mods.BG3InGameHarness.CastRefusals.Watch(self, state.Command.scenarioId)
        end
        local fixture = Mods.BG3InGameHarness.RuntimeFixture.Create(self)
        state.RuntimeFixtures = state.RuntimeFixtures or {}
        state.RuntimeFixtures[fixture] = true
        self:BeforeCleanup("runtime fixture characters built", function() return fixture:Built() end)
        return fixture
    end

    -- Names the avatar that this new campaign created. BG3 refuses a spell that it has just given to
    -- such an avatar, so the fixtures of the run let its spells settle before a cast.
    function context:SetCreatedAvatar(actor)
        actor = Mods.BG3InGameHarness.EntityIdentity.Canonical(actor)
        if state.Completed or state.Finalizing or state.Command.mode ~= "character-creation" or not isUuid(actor) then
            error("A created avatar requires an active new campaign and its character")
        end
        self.CreatedAvatar = actor
    end

    -- Waits until the crash cinematic and the wake-up dialogue have left the avatar of this new
    -- campaign (Server/CreatedAvatarIntro.lua), and then calls ready(result). Once for each run.
    function context:WaitForIntro(actor, ready)
        local identity = Mods.BG3InGameHarness.EntityIdentity
        actor = identity.Canonical(actor)
        if activeRun ~= state or state.Completed or state.Finalizing or state.IntroRequested
            or state.Command.mode ~= "character-creation" or state.Command.saveId ~= NEW_CAMPAIGN_SAVE_ID
            or not isUuid(actor) or type(ready) ~= "function" or self:GetDeadlineEpochMs() == nil
            or not identity.Equals(actor, Osi.GetHostCharacter()) or Osi.IsPlayer(actor) ~= 1 then
            error("The intro wait requires the avatar of an active new campaign, once for each run")
        end
        state.IntroRequested = true
        Mods.BG3InGameHarness.CreatedAvatarIntro.Wait(self, {
            RunId = state.Command.runId, ScenarioId = state.Command.scenarioId, FastIntro = state.Arm.fastIntro == true,
            Active = function() return activeRun == state and self:GetDeadlineEpochMs() ~= nil end
        }, actor, ready)
    end

    -- Whether a fixture of this run made the actor. The creature that the player controls, which
    -- GetHostCharacter names, may be one of them.
    function context:OwnsActor(actor)
        for fixture in pairs(state.RuntimeFixtures or {}) do
            if fixture:OwnsActor(actor) then return true end
        end
        return false
    end

    -- Every character that the fixtures of this run made and still answer for.
    function context:OwnedCharacters()
        local actors = {}
        for fixture in pairs(state.RuntimeFixtures or {}) do
            for _, actor in ipairs(fixture:OwnedCharacters()) do actors[#actors + 1] = actor end
        end
        table.sort(actors)
        return actors
    end

    -- Runs `trigger` and follows the one reaction window, or the one automatic reaction, that it must
    -- cause (Server/InterruptProbe.lua). One probe for each run; the actors must belong to `fixture`.
    function context:ProbeInterrupt(stepId, fixture, request, trigger, ready)
        if activeRun ~= state or state.Completed or state.Finalizing or state.InterruptProbeRequested
            or state.Command.mode ~= "runtime" or state.Command.savePolicy ~= "never"
            or state.RuntimeFixtures == nil or not state.RuntimeFixtures[fixture]
            or type(request) ~= "table" or type(trigger) ~= "function" or type(ready) ~= "function"
            or not isBoundedNonBlankString(stepId, 80) or not stepId:match("^[%w][%w_-]*$")
            or self:GetDeadlineEpochMs() == nil then error("Interrupt probe requires one active owned runtime fixture") end
        local timeout = request.timeoutMs or 8000
        if not isPositiveInteger(timeout) or timeout > 30000 then error("Interrupt probe timeout must be 1..30000 ms") end
        local data = {}
        for _, key in ipairs({ "observerUuid", "sourceUuid", "targetUuid", "secondaryTargetUuid", "interruptId", "decision", "answerDelayMs" }) do data[key] = request[key] end
        data.runId, data.scenarioId, data.stepId, data.sequence = state.Command.runId, state.Command.scenarioId, stepId, 1
        data.deadline = math.min(epochMilliseconds() + timeout, state.Command.expiresAtEpochMs - 5000)
        data.expiresAt = state.Command.expiresAtEpochMs
        state.InterruptProbeRequested = true
        return Mods.BG3InGameHarness.InterruptProbe.Start(self, fixture, data,
            function() return activeRun == state and not state.Completed and not state.Finalizing end, trigger, ready)
    end

    -- Has the client of the host drive one native window (ClientWindows.lua). ready(report, failure)
    -- hears what it read, and the reason when it did not get what was asked for.
    function context:DriveClientWindow(kind, stepId, options, ready)
        local host = Mods.BG3InGameHarness.EntityIdentity.Canonical(Osi.GetHostCharacter())
        if activeRun ~= state or state.Completed or state.Finalizing
            or state.Command.mode ~= "runtime" or state.Command.savePolicy ~= "never"
            or type(options) ~= "table" or type(ready) ~= "function"
            or not isBoundedNonBlankString(stepId, 73) or not stepId:match("^[%w][%w_-]*$")
            or host == nil or self:GetDeadlineEpochMs() == nil then
            error("A client window step requires an active runtime scenario that never saves")
        end
        local timeout = options.timeoutMs or 60000
        if not isPositiveInteger(timeout) then error("The timeout of a client window step must be a positive number of milliseconds") end
        state.ClientWindowIds = state.ClientWindowIds or {}
        if state.ClientWindowIds[stepId] then error("Client window step identifiers must be unique") end
        state.ClientWindowIds[stepId] = true
        state.ClientWindowSequence = (state.ClientWindowSequence or 0) + 1
        local request = {}
        for key, value in pairs(options) do request[key] = value end
        request.runId, request.scenarioId, request.stepId = state.Command.runId, state.Command.scenarioId, stepId
        request.sequence, request.actorUuid = state.ClientWindowSequence, host
        request.deadline = math.min(epochMilliseconds() + timeout, state.Command.expiresAtEpochMs - 5000)
        request.timeoutMs = nil
        return Mods.BG3InGameHarness.ClientWindows.Ask(self, kind, request,
            function() return activeRun == state and not state.Completed and not state.Finalizing end, ready)
    end

    function context:RequestTestSave()
        if state.Completed or state.Finalizing then
            return false, "scenario-completed"
        end
        if state.Command.mode ~= "character-creation"
            or state.Command.savePolicy ~= "create-test-fixture"
            or state.Scenario.SavePolicy ~= "create-test-fixture" then
            return false, "scenario-save-policy-denied"
        end
        if #state.Command.requiredAssertionIds == 0 then
            return false, "scenario-required-assertions-missing"
        end
        state.SaveRequested = true
        return true, nil
    end

    function context:Finish()
        if state.Completed or state.Finalizing then
            return
        end
        local status = "passed"
        for _, assertion in ipairs(state.Assertions) do
            if assertion.passed ~= true then
                status = "failed"
                break
            end
        end
        local missingRequired = {}
        for _, assertionId in ipairs(state.Command.requiredAssertionIds) do
            if not state.AssertionIds[assertionId] then
                table.insert(missingRequired, assertionId)
            end
        end
        if #missingRequired > 0 then
            finishRun(state, "error", {
                code = "required-assertions-missing",
                message = "Scenario omitted required assertions: "
                    .. table.concat(missingRequired, ", ")
            }, true)
            return
        end
        if status == "passed"
            and state.Command.mode == "character-creation"
            and state.Command.savePolicy == "create-test-fixture"
            and not state.SaveRequested
        then
            finishRun(state, "error", {
                code = "test-save-not-requested",
                message = "Passing character creation scenario did not request its test fixture save"
            })
            return
        end
        finishRun(state, status, nil)
    end

    function context:Error(code, message)
        TestHarness.CheckError(code, message)
        finishRun(state, "error", {
            code = code,
            message = message
        }, true)
    end

    -- Extensions add scenario-specific operations without changing the core
    -- methods above. They see the command and whether this run is still live.
    local run = {
        Command = state.Command,
        IsActive = function()
            return activeRun == state and not state.Completed and not state.Finalizing
        end,
        OwnsFixture = function(fixture)
            return state.RuntimeFixtures ~= nil and state.RuntimeFixtures[fixture] == true
        end,
        EpochMilliseconds = epochMilliseconds,
    }
    for _, extend in ipairs(contextExtensions) do
        local before = {}
        for key, value in pairs(context) do before[key] = value end
        extend(context, run)
        for key, value in pairs(before) do
            if context[key] ~= value then
                error("Context extensions cannot replace " .. tostring(key))
            end
        end
    end

    return context
end

local function runRegisteredScenario(state)
    if activeRun ~= state or state.Completed or state.Finalizing or state.ScenarioStarted then
        return
    end
    state.ScenarioStarted = true
    waitForErrorInput(state)
    local ok, scenarioError = xpcall(
        function()
            state.Scenario.Run(createContext(state))
        end,
        function(value)
            return tostring(value)
        end
    )
    if not ok and not state.Completed and not state.Finalizing then
        finishRun(state, "error", {
            code = "scenario-error",
            message = truncateString(scenarioError, MAX_MESSAGE_LENGTH)
        }, true)
    end
end

local function startScenarioAfterErrorInput(state)
    if activeRun ~= state or state.Completed or state.Finalizing or state.ScenarioStarted then
        return
    end
    local currentTime = epochMilliseconds()
    if currentTime >= state.Command.expiresAtEpochMs then
        finishRun(state, "error", {
            code = "scenario-timeout",
            message = "Scenario command expired before execution"
        })
        return
    end
    local guardOk, guardError = requireAutoSaveSuppressed()
    if not guardOk then
        finishRun(state, "error", { code = "autosave-guard-lost", message = guardError })
        return
    end
    local observed, pending = observeErrorInput(state)
    if observed then
        return
    end
    -- ClockEpoch reports whole seconds, while commands carry milliseconds.
    -- Wait for the exact creation bound instead of starting with an inactive context.
    if pending or currentTime < state.Command.createdAtEpochMs then
        local scheduled, timerOrError = pcall(
            Ext.Timer.WaitForRealtime,
            ERROR_INPUT_POLL_MS,
            function()
                state.ErrorInputTimer = nil
                startScenarioAfterErrorInput(state)
            end
        )
        if scheduled then
            state.ErrorInputTimer = timerOrError
            return
        end
        finishRun(state, "error", {
            code = "error-input-read-failed",
            message = truncateString(timerOrError, MAX_MESSAGE_LENGTH)
        })
        return
    end
    runRegisteredScenario(state)
end

local function executeScenario(command, arm)
    if activeRun ~= nil then
        errorResult(arm, "run-active", "Another BG3 test scenario is already active")
        return
    end

    local scenario = scenarios[command.scenarioId]
    if scenario == nil then
        errorResult(arm, "unknown-scenario", "Scenario is not registered: " .. command.scenarioId)
        return
    end
    if scenario.Mode ~= command.mode then
        errorResult(
            arm,
            "scenario-mode-mismatch",
            "Scenario mode " .. scenario.Mode .. " does not match command mode " .. command.mode
        )
        return
    end
    if scenario.SavePolicy ~= command.savePolicy then
        errorResult(
            arm,
            "scenario-save-policy-mismatch",
            "Scenario save policy does not match the command"
        )
        return
    end
    if not validateAutoSaveGuard(arm) then
        errorResult(
            arm,
            "autosave-guard-missing",
            "Startup bridge did not establish the required autosave guard"
        )
        return
    end
    local guardOk, guardError = requireAutoSaveSuppressed()
    if not guardOk then
        errorResult(arm, "autosave-guard-lost", guardError)
        return
    end

    local clockNow = epochMilliseconds()
    local remainingMs = math.min(command.timeoutMs, command.expiresAtEpochMs - clockNow)
    if remainingMs <= 0 then
        errorResult(arm, "scenario-timeout", "Scenario command expired before execution")
        return
    end
    local now = math.max(
        arm.createdAtEpochMs,
        math.min(clockNow, command.expiresAtEpochMs)
    )

    local state = {
        Command = command,
        Arm = arm,
        Scenario = scenario,
        StartedAtEpochMs = now,
        StartedAtMonotonicMs = monotonicMilliseconds(),
        Assertions = {},
        AssertionIds = {},
        CleanupCallbacks = {},
        Completed = false,
        Finalizing = false,
        ScenarioStarted = false,
        SaveRequested = false,
        SaveExecuted = false,
        CleanupDone = false,
        TimeoutTimer = nil,
        ErrorInputTimer = nil,
        ErrorInputInvalidPolls = {},
        ProtocolInputInvalidPolls = {},
        FinalizationRetryTimer = nil,
        SaveSettleTimer = nil,
        FinalStatus = nil,
        FinalError = nil,
        FinalizingAtEpochMs = nil,
        SaveIntentId = nil,
        SaveIntentAtEpochMs = nil,
        SaveAcknowledgedAtEpochMs = nil
    }
    activeRun = state
    if loadedWorld ~= nil then
        loadedWorld.Ran = loadedWorld.Ran + 1
        loadedWorld.Unsettled = "the previous scenario has no result"
    end
    state.TimeoutTimer = Ext.Timer.WaitForRealtime(remainingMs, function()
        finishRun(state, "error", {
            code = "scenario-timeout",
            message = "Scenario did not finish before its timeout"
        })
    end)

    writeProtocolArtifactWithRetry(
        runPath(command.runId, "server-ready.json"),
        {
            schemaVersion = PROTOCOL_VERSION,
            runId = command.runId,
            scenarioId = command.scenarioId,
            status = "ready",
            readyAtEpochMs = now
        },
        "server readiness for " .. command.runId,
        function(persisted)
            if not persisted then
                finishRun(state, "error", {
                    code = "server-ready-write-failed",
                    message = "Could not persist the server readiness marker"
                })
                return
            end
            startScenarioAfterErrorInput(state)
        end
    )
end

-- Before the first scenario of a load that others may reuse, and only then, reads the world
-- as the save left it. A world that cannot be read or does not settle still runs its
-- scenario: it is only never reused.
local function withLoadedWorld(arm, run)
    if arm.session == nil or arm.session.reuseWorld ~= true or loadedWorld ~= nil then
        run()
        return
    end
    loadedWorld = { Ran = 0 }
    local continued = false
    local function captured(baseline, failure)
        if continued then return end
        continued = true
        loadedWorld.Baseline = baseline
        loadedWorld.Failure = baseline == nil and truncateString(failure, 900) or nil
        saveProtocolArtifact(runPath(arm.runId, "world-baseline.json"), {
            schemaVersion = PROTOCOL_VERSION,
            runId = arm.runId,
            scenarioId = arm.scenarioId,
            status = baseline ~= nil and "captured" or "unavailable",
            readMs = baseline ~= nil and baseline.ReadMs or nil,
            settledMs = baseline ~= nil and baseline.SettledMs or nil,
            reason = loadedWorld.Failure
        })
        run()
    end
    local started, failure = pcall(function()
        Mods.BG3InGameHarness.WorldBaseline.Capture(captured)
    end)
    if not started then
        captured(nil, "the baseline could not be read: " .. tostring(failure))
    end
end

local function waitForCommand(arm)
    local poll
    poll = function()
        if epochMilliseconds() >= arm.expiresAtEpochMs then
            errorResult(arm, "command-timeout", "No command arrived before the armed run expired")
            return
        end

        local command, loadError = loadJson(runPath(arm.runId, "command.json"))
        if loadError == "missing" then
            Ext.Timer.WaitForRealtime(COMMAND_POLL_MS, poll)
            return
        end
        if loadError ~= nil then
            errorResult(arm, "invalid-command", "Command is not valid JSON")
            return
        end
        if not validateCommand(command, arm) then
            errorResult(arm, "invalid-command", "Command does not match the armed run")
            return
        end

        withLoadedWorld(arm, function() executeScenario(command, arm) end)
    end

    Ext.Timer.WaitForRealtime(COMMAND_POLL_MS, poll)
end

local function clampToArm(arm, value)
    return math.max(arm.createdAtEpochMs, math.min(value, arm.expiresAtEpochMs))
end

-- The next arm continues the finished run's session only when it names the
-- finished run as its predecessor, one position later, on the same fixture.
local function continuesSession(nextArm, finishedArm)
    if not validateArm(nextArm) or type(nextArm.session) ~= "table" then
        return false
    end
    local nextSession = nextArm.session
    local finishedSession = finishedArm.session
    return nextArm.runId ~= finishedArm.runId
        and nextArm.mode == "runtime"
        and nextArm.savePolicy == "never"
        and nextArm.saveId == finishedArm.saveId
        and nextSession.sessionId == finishedSession.sessionId
        and nextSession.launchRunId == finishedSession.launchRunId
        and nextSession.position == finishedSession.position + 1
        and nextSession.previousRunId == finishedArm.runId
end

-- A reload request and a reuse request carry the same fields.
local function validReloadRequest(request, nextArm, finishedArm, now)
    return type(request) == "table"
        and request.schemaVersion == PROTOCOL_VERSION
        and request.runId == nextArm.runId
        and request.scenarioId == nextArm.scenarioId
        and request.sessionId == nextArm.session.sessionId
        and request.previousRunId == finishedArm.runId
        and request.saveId == nextArm.saveId
        and isNonNegativeInteger(request.requestedAtEpochMs)
        and request.requestedAtEpochMs >= nextArm.createdAtEpochMs
        and request.requestedAtEpochMs < nextArm.expiresAtEpochMs
        and now < nextArm.expiresAtEpochMs
end

local function writeReloadError(nextArm, code, message)
    writeProtocolArtifactWithRetry(
        runPath(nextArm.runId, "reload-error.json"),
        {
            schemaVersion = PROTOCOL_VERSION,
            runId = nextArm.runId,
            scenarioId = nextArm.scenarioId,
            status = "error",
            error = {
                code = code,
                message = truncateString(message, MAX_MESSAGE_LENGTH)
            }
        },
        "session reload error for " .. nextArm.runId,
        function() end
    )
end

-- The only place the harness changes which save is loaded. Osiris declares
-- call LoadGame((STRING)_Savegame); protect lookup and invocation together.
local function requestFixtureReload(saveId)
    return pcall(function()
        Osi.LoadGame(saveId)
    end)
end

-- What the startup bridge writes for a run whose Lua state is new: the closed autosave gate
-- and the load order. In a reused world no bridge runs again, so this state reads both anew.
local function writeReusedStartEvidence(nextArm)
    local now = clampToArm(nextArm, epochMilliseconds())
    local read, loadOrder = pcall(function()
        local order = {}
        for _, uuid in ipairs(Ext.Mod.GetLoadOrder()) do
            order[#order + 1] = string.lower(tostring(uuid))
        end
        return order
    end)
    return read and #loadOrder > 0
        and saveProtocolArtifact(runPath(nextArm.runId, "autosave-guard.json"), {
            schemaVersion = PROTOCOL_VERSION,
            runId = nextArm.runId,
            scenarioId = nextArm.scenarioId,
            status = "suppressed",
            suppressedAtEpochMs = now
        })
        and saveProtocolArtifact(runPath(nextArm.runId, "mod-load.json"), {
            schemaVersion = PROTOCOL_VERSION,
            runId = nextArm.runId,
            scenarioId = nextArm.scenarioId,
            status = "observed",
            observedAtEpochMs = now,
            loadOrder = loadOrder
        })
end

-- Answers whether the next arm may go on in this world. A refusal names what differs from
-- the first reading of the load and is no error: refused() waits for the reload request.
-- `restored` names what had to be undone first, for whoever reads the verdict later.
-- An acceptance admits the run as SessionLoaded would after a reload, and the command, the
-- autosave guard and the expiry are checked again like there.
local function answerReuse(nextArm, finishedArm, refused)
    local answered = false
    local function answer(difference, restored)
        if answered then return end
        answered = true
        local currentArm = loadJson(ARM_PATH)
        if activeRun ~= nil or type(currentArm) ~= "table" or currentArm.runId ~= nextArm.runId then
            sessionReloadWatching = false
            writeReloadError(nextArm, "reload-arm-changed", "The armed run changed before the world reuse")
            return
        end
        if epochMilliseconds() >= nextArm.expiresAtEpochMs then
            sessionReloadWatching = false
            writeReloadError(nextArm, "invalid-reload-request", "The armed run expired during the world comparison")
            return
        end
        local guardOk, guardError = requireAutoSaveSuppressed()
        if not guardOk then
            sessionReloadWatching = false
            writeReloadError(nextArm, "autosave-guard-lost", guardError)
            return
        end
        if difference == nil and not writeReusedStartEvidence(nextArm) then
            difference = "the start evidence of the next run could not be written"
        end
        writeProtocolArtifactWithRetry(
            runPath(nextArm.runId, "reuse-answer.json"),
            {
                schemaVersion = PROTOCOL_VERSION,
                runId = nextArm.runId,
                scenarioId = nextArm.scenarioId,
                sessionId = nextArm.session.sessionId,
                previousRunId = finishedArm.runId,
                saveId = nextArm.saveId,
                status = difference == nil and "reused" or "refused",
                scenariosSinceLoad = loadedWorld ~= nil and loadedWorld.Ran or 0,
                difference = difference ~= nil and truncateString(difference, 1000) or nil,
                restored = restored ~= nil and truncateString(restored, 1000) or nil,
                answeredAtEpochMs = clampToArm(nextArm, epochMilliseconds())
            },
            "world reuse answer for " .. nextArm.runId,
            function(persisted)
                if not persisted then
                    sessionReloadWatching = false
                    writeReloadError(nextArm, "reload-ack-write-failed", "Could not persist the world reuse answer")
                elseif difference ~= nil then
                    refused()
                else
                    sessionReloadWatching = false
                    armedRunId = nextArm.runId
                    waitForCommand(nextArm)
                end
            end
        )
    end
    if loadedWorld == nil or loadedWorld.Baseline == nil then
        answer(loadedWorld ~= nil and loadedWorld.Failure or "no baseline of this load")
        return
    end
    if loadedWorld.Unsettled ~= nil then
        answer(loadedWorld.Unsettled)
        return
    end
    -- Nothing that the server can compare tells of a window on the screen of the player.
    local windows = Mods.BG3InGameHarness.ClientWindows
    local open = windows ~= nil and windows.Left() or nil
    if open ~= nil then
        answer(open)
        return
    end
    local started, failure = pcall(function()
        Mods.BG3InGameHarness.WorldBaseline.Compare(loadedWorld.Baseline, answer)
    end)
    if not started then
        answer("the world could not be compared: " .. tostring(failure))
    end
end

-- After the result of a runtime session run is persisted, its server state waits
-- for the runner to arm the next run and request the reload, then acknowledges and
-- reloads the exact fixture. Reloading destroys this Lua state. It never
-- reloads for an arm that does not continue its own session. A campaign session
-- has no save to load: Client/MenuReturn.lua answers its requests. The runner may ask
-- first whether the next run can go on in this world; after a refusal the same watch
-- waits for its reload request.
startSessionReloadWatch = function(finishedArm)
    if finishedArm.session == nil or finishedArm.mode ~= "runtime" or sessionReloadWatching then
        return
    end
    sessionReloadWatching = true
    local deadline = epochMilliseconds() + SESSION_RELOAD_WATCH_MS
    local refusedRunId = nil
    local poll
    local function schedule()
        local scheduled = pcall(Ext.Timer.WaitForRealtime, SESSION_RELOAD_POLL_MS, poll)
        if not scheduled then
            sessionReloadWatching = false
        end
    end
    poll = function()
        local now = epochMilliseconds()
        if activeRun ~= nil or now >= deadline then
            sessionReloadWatching = false
            return
        end
        local nextArm, armError = loadJson(ARM_PATH)
        if armError == "missing"
            or (armError == nil and type(nextArm) == "table" and nextArm.runId == finishedArm.runId) then
            schedule()
            return
        end
        if armError ~= nil or not continuesSession(nextArm, finishedArm) then
            -- Another arm took over the channel: this state never reloads.
            sessionReloadWatching = false
            return
        end
        local request, requestError = loadJson(runPath(nextArm.runId, "reload-request.json"))
        if requestError == "missing" then
            local reuse, reuseError = loadJson(runPath(nextArm.runId, "reuse-request.json"))
            if reuseError == "missing" or refusedRunId == nextArm.runId then
                schedule()
                return
            end
            if reuseError ~= nil or nextArm.session.reuseWorld ~= true
                or not validReloadRequest(reuse, nextArm, finishedArm, now) then
                writeReloadError(nextArm, "invalid-reload-request", "Reuse request does not match the next session arm")
                return
            end
            answerReuse(nextArm, finishedArm, function()
                refusedRunId = nextArm.runId
                schedule()
            end)
            return
        end
        if requestError ~= nil or not validReloadRequest(request, nextArm, finishedArm, now) then
            writeReloadError(nextArm, "invalid-reload-request", "Reload request does not match the next session arm")
            return
        end
        local guardOk, guardError = requireAutoSaveSuppressed()
        if not guardOk then
            writeReloadError(nextArm, "autosave-guard-lost", guardError)
            return
        end
        writeProtocolArtifactWithRetry(
            runPath(nextArm.runId, "reload-requested.json"),
            {
                schemaVersion = PROTOCOL_VERSION,
                runId = nextArm.runId,
                scenarioId = nextArm.scenarioId,
                sessionId = nextArm.session.sessionId,
                previousRunId = finishedArm.runId,
                saveId = nextArm.saveId,
                status = "reloading",
                acknowledgedAtEpochMs = clampToArm(nextArm, epochMilliseconds())
            },
            "session reload acknowledgement for " .. nextArm.runId,
            function(persisted)
                if not persisted then
                    writeReloadError(nextArm, "reload-ack-write-failed", "Could not persist the reload acknowledgement")
                    return
                end
                local currentArm = loadJson(ARM_PATH)
                if type(currentArm) ~= "table" or currentArm.runId ~= nextArm.runId then
                    writeReloadError(nextArm, "reload-arm-changed", "The armed run changed before the reload")
                    return
                end
                local called, callError = requestFixtureReload(nextArm.saveId)
                if not called then
                    writeReloadError(nextArm, "reload-call-failed", "Osiris LoadGame failed: " .. tostring(callError))
                end
            end
        )
    end
    schedule()
end

local function runArtifactExists(runId, fileName)
    return Ext.IO.LoadFile(runPath(runId, fileName)) ~= nil
end

-- A session run starts in a fresh server state. A state recreated after the
-- run started never runs it again, and a later position needs the
-- acknowledgement the previous run wrote right before it went back to the start.
local function admitSessionRun(arm)
    if runArtifactExists(arm.runId, "result.json") then
        return false, nil, nil
    end
    if runArtifactExists(arm.runId, "server-ready.json")
        or runArtifactExists(arm.runId, "server-finalizing.json") then
        return false, "session-state-lost", "The server Lua state was recreated after this session run started"
    end
    if arm.session.position == 1 then
        return true, nil, nil
    end
    local ack = loadJson(runPath(arm.runId, "reload-requested.json"))
    if type(ack) ~= "table"
        or ack.schemaVersion ~= PROTOCOL_VERSION
        or ack.runId ~= arm.runId
        or ack.scenarioId ~= arm.scenarioId
        or ack.sessionId ~= arm.session.sessionId
        or ack.previousRunId ~= arm.session.previousRunId
        or ack.saveId ~= arm.saveId
        or ack.status ~= "reloading" then
        return false, "session-reload-unverified", "No acknowledged in-game reload admits this session run"
    end
    return true, nil, nil
end

-- Registers function(context, run) called for every scenario context. Use it to
-- add operations such as client probes; it cannot replace the core methods.
function TestHarness.ExtendContext(extend)
    if type(extend) ~= "function" then
        error("Context extension requires a function")
    end
    table.insert(contextExtensions, extend)
end

function TestHarness.RegisterScenario(definition)
    if type(definition) ~= "table" then
        error("Test scenario requires a definition")
    end
    if not isSafeScenarioId(definition.Id) then
        error("Test scenario requires a safe non-empty id")
    end
    if definition.Mode ~= "runtime" and definition.Mode ~= "character-creation" then
        error("Test scenario requires a supported mode")
    end
    if type(definition.Run) ~= "function" then
        error("Test scenario requires a Run callback")
    end
    if definition.SavePolicy ~= "never"
        and definition.SavePolicy ~= "create-test-fixture"
        and definition.SavePolicy ~= "discard-campaign" then
        error("Test scenario requires an explicit save policy")
    end
    if definition.Mode == "runtime" and definition.SavePolicy ~= "never" then
        error("Runtime test scenarios require the never save policy")
    end
    if definition.Mode == "character-creation" and not hasAllowedSavePolicy(definition.Mode, definition.SavePolicy) then
        error("Character creation test scenarios must create test saves or discard their campaign")
    end
    if scenarios[definition.Id] ~= nil then
        error("Test scenario is already registered: " .. definition.Id)
    end
    scenarios[definition.Id] = {
        Id = definition.Id,
        Mode = definition.Mode,
        SavePolicy = definition.SavePolicy,
        Run = definition.Run
    }
end

Ext.Events.SessionLoaded:Subscribe(function()
    local arm, loadError = loadJson(ARM_PATH)
    if loadError ~= nil or not validateArm(arm) then
        return
    end
    if epochMilliseconds() >= arm.expiresAtEpochMs then
        errorResult(arm, "command-timeout", "Armed run expired before session load")
        return
    end
    if armedRunId ~= nil then
        return
    end
    -- The menu return probe opens a second campaign after the result, and its scenario never runs again.
    if arm.menuReturnProbe == true and runArtifactExists(arm.runId, "result.json") then
        return
    end
    if arm.session ~= nil then
        local admitted, code, message = admitSessionRun(arm)
        if not admitted then
            armedRunId = arm.runId
            if code ~= nil then
                errorResult(arm, code, message)
            end
            return
        end
    end

    armedRunId = arm.runId
    waitForCommand(arm)
end)

return TestHarness
