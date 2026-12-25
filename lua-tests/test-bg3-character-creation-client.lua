local HARNESS_PATH = "mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/Client/TestHarness.lua"
local ARM_PATH = "BG3InGameHarness/TestHarness/arm.json"
local BACKGROUND_UUID = "56c19b4a-f7b7-4aba-ba1f-0ade44a98560"
local TRANSITION_MOD_UUID = "bdb30fae-00c7-4cdb-99d3-7c3e00b4380c"

local function creationPlan()
    return {
        kind = "background",
        backgroundUuid = BACKGROUND_UUID,
        backgroundName = "Example Background",
        requiredTransitionModUuid = TRANSITION_MOD_UUID
    }
end

local function arm(runId)
    return {
        schemaVersion = 2,
        runId = runId,
        scenarioId = "example.background-creation",
        mode = "character-creation",
        savePolicy = "create-test-fixture",
        saveId = "__new_campaign__",
        requiredAssertionIds = { "background-applied" },
        createdAtEpochMs = 1000,
        expiresAtEpochMs = 601000,
        timeoutMs = 600000,
        creationPlan = creationPlan()
    }
end

local function command(runId)
    return {
        schemaVersion = 2,
        runId = runId,
        scenarioId = "example.background-creation",
        mode = "character-creation",
        savePolicy = "create-test-fixture",
        saveId = "__new_campaign__",
        requiredAssertionIds = { "background-applied" },
        createdAtEpochMs = 1000,
        expiresAtEpochMs = 601000,
        timeoutMs = 600000,
        creationPlan = creationPlan()
    }
end

local function dataContext(typeName, properties)
    local context = properties or {}
    context.Type = typeName
    context.TypeInfo = function()
        error("Noesis v32 viewmodels expose Type directly")
    end
    context.GetProperty = function(self, name)
        return rawget(self, name)
    end
    context.SetProperty = function(self, name, value)
        rawset(self, name, value)
    end
    return context
end

local function textContext(typeName, properties, fieldTypes)
    local context = dataContext(typeName, properties)
    local descriptors = {}
    for name, contentType in pairs(fieldTypes) do
        table.insert(descriptors, { Name = name, ContentType = { Name = contentType } })
    end
    context.TypeInfo = function() return { Properties = descriptors } end
    return context
end

local function backgroundElements(creation, elements, description, descriptionType)
    elements = elements or {}
    elements.backgroundTab = dataContext("Noesis::ListBoxItem", { Name = "backgroundTab", Tag = "background" })
    elements.gameplayTabs = dataContext("Noesis::ListBox", { Name = "gameplayTabs" })
    elements.backgroundPanel = dataContext("Noesis::StackPanel", { Name = "backgroundPanel" })
    creation.DummyCharacter = { Stats = textContext("ls.VMCharacterStats", {
        BackgroundDescription = description or "Native background description"
    }, { BackgroundDescription = descriptionType or "String" }) }
    return elements
end

local function commandProperty(onExecute)
    return {
        CanExecute = function(_, parameter)
            return true
        end,
        Execute = function(_, parameter)
            onExecute(parameter)
        end
    }
end

local function visualWithContext(context, namedElements)
    return {
        VisualChildrenCount = 0,
        GetProperty = function(_, name)
            if name == "DataContext" then
                return context
            end
            return nil
        end,
        VisualChild = function()
            return nil
        end,
        Find = function(_, name)
            return (namedElements or {})[name]
        end
    }
end

local function namedRoot(namedElements)
    return {
        VisualChildrenCount = 0,
        TypeInfo = function()
            return { Name = "Noesis::Grid" }
        end,
        GetProperty = function()
            return nil
        end,
        VisualChild = function()
            return nil
        end,
        Find = function(_, name)
            return namedElements[name]
        end
    }
end

local collectionIdentity = 0
local function noesisCollection(values)
    local proxy = assert(io.tmpfile(), "Could not create a userdata collection proxy")
    local metatable = {}
    for key, value in pairs(debug.getmetatable(proxy)) do
        metatable[key] = value
    end
    metatable.__index = function(_, key)
        return values[key]
    end
    metatable.__len = function()
        return #values
    end
    collectionIdentity = collectionIdentity + 1
    local key = "native-collection-" .. collectionIdentity
    metatable.__tostring = function() return key end
    debug.setmetatable(proxy, metatable)
    return proxy
end

local function createEnvironment(runId, mode, options)
    options = options or {}
    local timerCallbacks = {}
    local files = {}
    local parsed = {}
    local savedValues = {}
    local currentRoot = nil
    local currentStateWidget = nil
    local currentStateStates = {}
    local currentGameState = "Running"
    local epochMilliseconds = 2000
    local inputKeys = {}
    local inputEvents = {}
    local rawInputEvents = {}
    local requestedModUuids = {}
    local gameStateChangedCallback = nil
    local switches = { SkipSplashScreen = false, CanAutoSave = true }
    local globalSwitchesAvailable = not options.GlobalSwitchesUnavailable
    local stringifying = nil
    local errorSaveFileFailures = options.ErrorSaveFileFailures or 0
    local backgroundSaveFileFailures = options.BackgroundSaveFileFailures or 0
    local saveFileAttempts = 0
    -- SE v33 runs Ext.UI.Defer callbacks on the UI thread; Noesis access elsewhere is a race.
    local deferredUiCallbacks = {}
    local onUiThread = false
    local threadViolations = {}
    local function requireUiThread(operation)
        if options.Defer and not onUiThread then table.insert(threadViolations, operation) end
    end

    local selectedArm = arm(runId)
    local selectedCommand = command(runId)
    if options.CreationPlan ~= nil then
        selectedArm.creationPlan = options.CreationPlan
        selectedCommand.creationPlan = {
            kind = options.CreationPlan.kind,
            backgroundUuid = options.CreationPlan.backgroundUuid,
            backgroundName = options.CreationPlan.backgroundName,
            raceUuid = options.CreationPlan.raceUuid,
            classUuid = options.CreationPlan.classUuid,
            subRaceUuid = options.CreationPlan.subRaceUuid,
            racePassiveId = options.CreationPlan.racePassiveId,
            racePassiveGroups = options.CreationPlan.racePassiveGroups and (function()
                local copy = {}
                for index, group in ipairs(options.CreationPlan.racePassiveGroups) do
                    local ids = {}
                    for slot, id in ipairs(group.passiveIds) do ids[slot] = id end
                    copy[index] = { capacity = group.capacity, passiveIds = ids }
                end
                return copy
            end)(),
            requiredTransitionModUuid = options.CreationPlan.requiredTransitionModUuid
        }
    end
    if options.CommandCreationPlan then selectedCommand.creationPlan = options.CommandCreationPlan end
    if options.RemoveCreationPlan then
        selectedArm.creationPlan = nil
        selectedCommand.creationPlan = nil
    end
    selectedArm.menuReturnProbe = options.MenuReturnProbe
    selectedArm.session = options.Session
    local requiredModules = {}
    if options.SavePolicy ~= nil then
        selectedArm.savePolicy = options.SavePolicy
        selectedCommand.savePolicy = options.SavePolicy
    end
    if mode == "runtime" then
        selectedArm.mode = "runtime"
        selectedArm.savePolicy = "never"
        selectedArm.scenarioId = "example.runtime-mechanic"
        selectedArm.saveId = "harness-fixture__AutoSave_0"
        selectedArm.creationPlan = nil
        selectedCommand.mode = "runtime"
        selectedCommand.savePolicy = "never"
        selectedCommand.scenarioId = "example.runtime-mechanic"
        selectedCommand.saveId = selectedArm.saveId
        selectedCommand.creationPlan = nil
    end

    files[ARM_PATH] = "ARM"
    parsed.ARM = selectedArm
    local runRoot = "BG3InGameHarness/TestHarness/runs/" .. runId
    files[runRoot .. "/command.json"] = "COMMAND"
    parsed.COMMAND = selectedCommand
    if options.ResumePhase ~= nil then
        files[runRoot .. "/client-progress.json"] = "PROGRESS"
        parsed.PROGRESS = {
            runId = runId,
            scenarioId = selectedArm.scenarioId,
            phase = options.ResumePhase
        }
    end
    if not options.RemoveAutosaveGuard then
        files[runRoot .. "/autosave-guard.json"] = "AUTOSAVE_GUARD"
        parsed.AUTOSAVE_GUARD = {
            schemaVersion = 2,
            runId = runId,
            scenarioId = selectedArm.scenarioId,
            status = "suppressed",
            suppressedAtEpochMs = 1000
        }
    end

    local getGlobalSwitches = function()
        return switches
    end
    getGlobalSwitches = function()
        if not globalSwitchesAvailable then
            return nil
        end
        return switches
    end

    ModuleUUID = "41d551b8-e0c1-4c12-8a29-1be03b5f9054"
    Ext = {
        Require = function(mod, path)
            assert(mod == ModuleUUID and (path == "Client/MenuReturn.lua" or path == "Client/MessageBoxes.lua"),
                "Unexpected module: " .. tostring(path or mod))
            -- Only the menu return acts by being loaded.
            if path == "Client/MenuReturn.lua" then requiredModules[#requiredModules + 1] = path end
            return dofile((HARNESS_PATH:gsub("Client/TestHarness%.lua$", path)))
        end,
        Stats = { Get = function(id) return (options.Stats or {})[id] end },
        IO = {
            LoadFile = function(path)
                return files[path]
            end,
            SaveFile = function(path, contents)
                saveFileAttempts = saveFileAttempts + 1
                if errorSaveFileFailures > 0
                    and path:match("/client%-error%.json$") ~= nil then
                    errorSaveFileFailures = errorSaveFileFailures - 1
                    return false
                end
                if backgroundSaveFileFailures > 0 and path:match("/client%-background%.json$") ~= nil then
                    backgroundSaveFileFailures = backgroundSaveFileFailures - 1
                    return false
                end
                files[path] = contents
                savedValues[path] = stringifying
                return true
            end
        },
        Json = {
            Parse = function(contents)
                local value = parsed[contents]
                if value == nil then
                    error("invalid JSON")
                end
                return value
            end,
            Stringify = function(value)
                stringifying = value
                return "SERIALIZED"
            end
        },
        Loca = {
            GetTranslatedString = function(handle, fallback)
                if (options.TranslationErrors or {})[handle] then error("Translation lookup failed") end
                return (options.Translations or {})[handle] or fallback
            end
        },
        Timer = {
            ClockEpoch = function()
                return math.floor(epochMilliseconds / 1000)
            end,
            MonotonicTime = function()
                return epochMilliseconds
            end,
            WaitForRealtime = function(_, callback)
                table.insert(timerCallbacks, callback)
                return #timerCallbacks
            end
        },
        Utils = {
            GetGameState = function() return currentGameState end,
            GetGlobalSwitches = getGlobalSwitches,
            Print = function() end,
            PrintError = function() end
        },
        UI = {
            Defer = options.Defer and function(callback)
                assert(type(callback) == "function", "Ext.UI.Defer needs a function")
                table.insert(deferredUiCallbacks, callback)
            end or nil,
            GetRoot = function()
                requireUiThread("GetRoot")
                return currentRoot
            end,
            GetStateMachine = function()
                requireUiThread("GetStateMachine")
                if options.StateMachineUnavailable then return nil end
                return {
                    State = {
                        Widgets = {},
                        StateWidgets = currentStateWidget == nil and {} or { currentStateWidget },
                        States = currentStateStates
                    }
                }
            end
        },
        Input = {
            GetInputManager = function()
                if onUiThread then table.insert(threadViolations, "GetInputManager") end
                return {
                    InputDefinitions = {
                        { EventName = "UICancel", EventID = 225 },
                        { EventName = "SkipVideo", EventID = 180 },
                        { EventName = "ToggleInGameMenu", EventID = 77 }
                    },
                    DeviceEventInjects = inputEvents,
                    InputInjects = rawInputEvents
                }
            end,
            InjectKeyPress = function(key)
                table.insert(inputKeys, key)
            end
        },
        Mod = {
            IsModLoaded = function(uuid)
                table.insert(requestedModUuids, uuid)
                return options.TransitionModLoaded ~= false
                    and selectedArm.creationPlan ~= nil
                    and uuid == selectedArm.creationPlan.requiredTransitionModUuid
            end
        },
        Events = {
            GameStateChanged = {
                Subscribe = function(_, callback)
                    gameStateChangedCallback = callback
                end
            }
        }
    }

    local Harness = dofile(HARNESS_PATH)

    local function flushUi()
        local callbacks = deferredUiCallbacks
        deferredUiCallbacks = {}
        onUiThread = true
        for _, callback in ipairs(callbacks) do callback() end
        onUiThread = false
        return #callbacks
    end
    local function runTimerOnly()
        assert(#timerCallbacks > 0, "Character creation automation did not schedule a poll")
        local callback = table.remove(timerCallbacks, 1)
        callback()
    end

    return {
        Harness = Harness,
        RunNextTimer = function()
            runTimerOnly()
            flushUi()
        end,
        RunTimerOnly = runTimerOnly,
        FlushUi = flushUi,
        DeferredUiCount = function() return #deferredUiCallbacks end,
        OnUiThread = function() return onUiThread end,
        ThreadViolations = threadViolations,
        SetRoot = function(root)
            currentRoot = root
        end,
        SetStateWidget = function(widget)
            currentStateWidget = widget
        end,
        SetStateStates = function(states)
            currentStateStates = states
        end,
        SetEpochMilliseconds = function(value)
            epochMilliseconds = value
        end,
        SetGlobalSwitchesAvailable = function(value)
            globalSwitchesAvailable = value
        end,
        SavedValue = function(path)
            return savedValues[path]
        end,
        PutParsedFile = function(path, token, value)
            files[path] = token
            parsed[token] = value
        end,
        RemoveFile = function(path) files[path] = nil end,
        RunRoot = runRoot,
        InputKeys = inputKeys,
        InputEvents = inputEvents,
        RawInputEvents = rawInputEvents,
        RequestedModUuids = requestedModUuids,
        RequiredModules = requiredModules,
        GameStateChanged = function(toState)
            currentGameState = toState
            assert(gameStateChangedCallback ~= nil, "Client did not subscribe to game state changes")
            gameStateChangedCallback({ FromState = "Running", ToState = toState })
        end,
        Switches = switches,
        TimerCount = function()
            return #timerCallbacks
        end,
        SaveFileAttempts = function()
            return saveFileAttempts
        end
    }
end

local function installBackgroundFixture(environment, name, description, nameType, descriptionType)
    local selected = textContext("ls.VMSelectable", {
        Guid = BACKGROUND_UUID, Name = name or "Native heading", Description = "Wrong binding"
    }, { Name = nameType or "String" })
    local creation = dataContext("gui::DCCharacterCreation", {
        SelectableBackgrounds = { selected }, SelectedBackground = selected,
        CharacterName = "Tav", Validity = { Name = true }, IsCharacterComplete = false
    })
    local flow = dataContext("Noesis::ListBox", { Name = "flowPage", SelectedIndex = 0 })
    local elements = backgroundElements(creation, { flowPage = flow }, description, descriptionType)
    environment.SetRoot(visualWithContext(creation, elements))
    return { selected = selected, creation = creation, flow = flow, elements = elements,
        stats = creation.DummyCharacter.Stats }
end

do
    local environment = createEnvironment("run-passive-bindings", "character-creation", { ResumePhase = "avatar-background" })
    local fixture = installBackgroundFixture(environment)
    local choice = textContext("ls.VMCharacterCreationPassive", {
        PassiveId = "EX_TestChoice", IsSelected = false, Opaque = {}
    }, { PassiveId = "String", IsSelected = "Boolean", Opaque = "Object" })
    local group = textContext("ls.VMCharacterCreationPassives", {
        Name = "Native selector", SelectedPassiveCount = 0, MaxSelectedPassiveCount = 1, Passives = { choice }
    }, { Name = "String", SelectedPassiveCount = "Int32", MaxSelectedPassiveCount = "Int32", Passives = "Object" })
    fixture.creation.RaceProgressionDetails = { NotSubPassiveSelectors = { group }, SubPassiveSelectors = {} }
    fixture.creation.TogglePassive = textContext("test.Command", {
        Execute = function() error("A read-only selector observation must never toggle a passive") end
    }, {})
    for _ = 1, 3 do environment.RunNextTimer() end
    local observation = environment.SavedValue(environment.RunRoot .. "/client-background.json").racialPassiveBindings
    local actual = observation.NotSubPassiveSelectors.groups[1]
    assert(actual.nativeType == "ls.VMCharacterCreationPassives" and actual.fields.MaxSelectedPassiveCount == 1)
    assert(actual.passives[1].fields.PassiveId == "EX_TestChoice" and actual.passives[1].fields.IsSelected == false)
    assert(actual.passives[1].fields.Opaque == nil and actual.passives[1].types.Opaque == "table",
        "Observation must preserve scalar identity without serializing a native proxy")
    assert(choice.IsSelected == false and group.SelectedPassiveCount == 0 and fixture.flow.SelectedIndex == 3,
        "Read-only passive discovery changed a choice or blocked the existing creation flow")
end

do
    local environment = createEnvironment("run-species-bindings", "character-creation", { ResumePhase = "avatar-background" })
    local fixture = installBackgroundFixture(environment)
    local races = {}
    for index = 1, 33 do
        races[index] = textContext("test.SelectableRace", { Guid = "observed-guid-" .. index, Name = "Race " .. index }, { Name = "String" })
    end
    fixture.creation.SelectableRaces, fixture.creation.SelectedRace = races, races[33]
    for _ = 1, 3 do environment.RunNextTimer() end
    local observed = environment.SavedValue(environment.RunRoot .. "/client-background.json")
    local species = observed.speciesBindings
    assert(observed.status == "observed" and fixture.flow.SelectedIndex == 3, "Species observation blocked background creation")
    assert(species.SelectableRaces.count == 33 and #species.SelectableRaces.items == 32 and species.SelectableRaces.truncated,
        "Species observation must bound collection size and report truncation")
    assert(species.SelectedRace.guidRaw == "observed-guid-33" and species.SelectedRace.nativeType == "test.SelectableRace",
        "Species observation lost the selected native value or its type")
    assert(species.SelectedRace.name.text == "Race 33", "Species name did not use the observed native binding")
    assert(species.SelectableSubRaces.error == "property-absent", "An unavailable binding was treated as an empty list")
    assert(fixture.creation.SelectedRace == races[33] and fixture.creation.SelectableRaces == races,
        "Read-only species observation changed selection or choices")
end

do
    local environment = createEnvironment("run-species-getter-error", "character-creation", { ResumePhase = "avatar-background" })
    local fixture = installBackgroundFixture(environment)
    fixture.creation.GetProperty = function(self, name)
        if name == "SelectableRaces" then error("native getter unavailable") end
        return rawget(self, name)
    end
    setmetatable(fixture.creation, { __index = function(_, name)
        if name == "SelectableRaces" then error("native getter unavailable") end
    end })
    for _ = 1, 3 do environment.RunNextTimer() end
    local observed = environment.SavedValue(environment.RunRoot .. "/client-background.json")
    assert(observed.status == "observed" and fixture.flow.SelectedIndex == 3, "Optional getter failure stopped creation")
    assert(observed.speciesBindings.SelectableRaces.error == "property-read-failed", "Native getter failure was hidden")
    assert(observed.speciesBindings.SelectedSubRace.error == "property-absent", "Other binding observations were discarded")
end

do
    local environment = createEnvironment("run-background-delayed-panel", "character-creation", { ResumePhase = "avatar-background" })
    local fixture = installBackgroundFixture(environment)
    local panel = fixture.elements.backgroundPanel
    fixture.elements.backgroundPanel = nil
    environment.RunNextTimer()
    assert(fixture.elements.gameplayTabs.SelectedItem == fixture.elements.backgroundTab, "Client did not open the native background tab")
    environment.RunNextTimer()
    assert(environment.SavedValue(environment.RunRoot .. "/client-background.json") == nil, "Client captured a panel before it existed")
    assert(fixture.flow.SelectedIndex == 0, "Missing panel advanced creation")
    fixture.elements.backgroundPanel = panel
    environment.RunNextTimer()
    fixture.stats.BackgroundDescription = "Description after native refresh"
    environment.RunNextTimer()
    assert(fixture.flow.SelectedIndex == 0, "A changing description was treated as settled")
    environment.RunNextTimer()
    local observed = environment.SavedValue(environment.RunRoot .. "/client-background.json")
    assert(observed.status == "observed" and observed.description.text == "Description after native refresh", "Settled native description was not captured")
    assert(observed.description.binding == "DummyCharacter.Stats.BackgroundDescription", "Capture used the wrong native description binding")
    assert(observed.runId == "run-background-delayed-panel" and observed.scenarioId == "example.background-creation", "Capture lost run correlation")
    assert(fixture.flow.SelectedIndex == 3, "Persisted background capture did not release naming")
end

do
    local environment = createEnvironment("run-background-localized", "character-creation", {
        ResumePhase = "avatar-background", Translations = { hname = "Native translated heading", hdescription = "Native translated description" }
    })
    local fixture = installBackgroundFixture(environment, "hname", "hdescription", "ls.LocaString", "ls.LocaString")
    fixture.selected.TypeInfo = function()
        return { Properties = {}, Base = { Properties = { { Name = "Name", ContentType = { Name = "ls.LocaString" } } } } }
    end
    for _ = 1, 3 do environment.RunNextTimer() end
    local observed = environment.SavedValue(environment.RunRoot .. "/client-background.json")
    assert(observed.status == "observed", "Localized native bindings were not captured")
    assert(observed.name.raw == "hname" and observed.name.text == "Native translated heading", "Name handle was treated as display text")
    assert(observed.description.raw == "hdescription" and observed.description.text == "Native translated description", "Description handle was treated as display text")
    assert(observed.name.contentType == "ls.LocaString", "Capture lost inherited native property type")
end

local SERIALIZED_NAME_HANDLE = "h0e8f6b85g427bg539ag8ab5ga529dd6d889a"
local SERIALIZED_DESCRIPTION_HANDLE = "h7ba730a9g56dag5565ga67eg8ff429edfaf3"
for _, metadata in ipairs({ "missing", "throws", "string" }) do
    local environment = createEnvironment("run-background-serialized-" .. metadata, "character-creation", {
        ResumePhase = "avatar-background", Translations = {
            [SERIALIZED_NAME_HANDLE] = "Native serialized heading",
            [SERIALIZED_DESCRIPTION_HANDLE] = "Native serialized description"
        }
    })
    local fixture = installBackgroundFixture(environment, SERIALIZED_NAME_HANDLE, SERIALIZED_DESCRIPTION_HANDLE)
    if metadata ~= "string" then
        for _, context in ipairs({ fixture.selected, fixture.stats }) do
            context.TypeInfo = metadata == "throws" and function() error("Native property metadata unavailable") end or nil
        end
    end
    for _ = 1, 3 do environment.RunNextTimer() end
    local observed = environment.SavedValue(environment.RunRoot .. "/client-background.json")
    assert(observed.status == "observed" and fixture.flow.SelectedIndex == 3,
        "Serialized native handles did not release creation: " .. metadata)
    assert(observed.name.raw == SERIALIZED_NAME_HANDLE and observed.name.text == "Native serialized heading"
        and observed.description.raw == SERIALIZED_DESCRIPTION_HANDLE
        and observed.description.text == "Native serialized description", "Serialized handles were mistaken for display text")
    assert(observed.name.resolution == "serialized-localization-handle"
        and observed.description.resolution == "serialized-localization-handle", "Capture lost how the handles were resolved")
    assert(observed.description.contentType == (metadata == "string" and "String" or nil),
        "Capture invented unavailable native type metadata")
end

for _, kind in ipairs({ "missing-translation", "empty-translation", "failed-translation", "bad-groups", "suffix", "plain-string" }) do
    local raw = kind == "bad-groups" and "h7ba730ag956dag5565ga67eg8ff429edfaf3"
        or kind == "suffix" and (SERIALIZED_DESCRIPTION_HANDLE .. ";1")
        or kind == "plain-string" and "hdescription" or SERIALIZED_DESCRIPTION_HANDLE
    local environment = createEnvironment("run-background-serialized-rejected-" .. kind, "character-creation", {
        ResumePhase = "avatar-background",
        Translations = { [raw] = kind == "empty-translation" and "  "
            or kind ~= "missing-translation" and "Must not accept malformed handles" or nil },
        TranslationErrors = { [raw] = kind == "failed-translation" }
    })
    local fixture = installBackgroundFixture(environment, nil, raw)
    fixture.stats.TypeInfo = nil
    for _ = 1, 3 do environment.RunNextTimer() end
    local observed = environment.SavedValue(environment.RunRoot .. "/client-background.json")
    assert(observed.status == "pending" and observed.description.error ~= nil
        and observed.description.text == nil and fixture.flow.SelectedIndex == 0,
        "Serialized handle accepted invalid evidence: " .. kind)
    environment.SetEpochMilliseconds(182001)
    environment.RunNextTimer()
    local failure = environment.SavedValue(environment.RunRoot .. "/client-error.json")
    assert(failure and failure.error.code == "background-ui-text-unavailable" and environment.TimerCount() == 0,
        "Unresolved serialized handle did not stop at the existing timeout: " .. kind)
end

for _, kind in ipairs({ "proxy", "unknown-type", "missing-type", "missing-translation", "empty" }) do
    local environment = createEnvironment("run-background-text-" .. kind, "character-creation", { ResumePhase = "avatar-background" })
    local fixture = installBackgroundFixture(environment)
    local stringified = 0
    if kind == "proxy" then
        fixture.stats.BackgroundDescription = setmetatable({}, { __tostring = function()
            stringified = stringified + 1; return SERIALIZED_DESCRIPTION_HANDLE
        end })
    elseif kind == "unknown-type" then
        fixture.stats.TypeInfo = function() return { Properties = { { Name = "BackgroundDescription", ContentType = { Name = "UnknownTextProxy" } } } } end
    elseif kind == "missing-type" then
        fixture.stats.TypeInfo = function() error("Type metadata unavailable") end
    elseif kind == "missing-translation" then
        fixture.stats = textContext("ls.VMCharacterStats", { BackgroundDescription = "hmissing" }, { BackgroundDescription = "ls.LocaString" })
        fixture.creation.DummyCharacter.Stats = fixture.stats
    else
        fixture.stats.BackgroundDescription = "  "
    end
    for _ = 1, 3 do environment.RunNextTimer() end
    local observed = environment.SavedValue(environment.RunRoot .. "/client-background.json")
    assert(observed.status == "pending" and observed.description.error ~= nil, "Unsupported text was reported as observed: " .. kind)
    assert(observed.description.text == nil and stringified == 0, "Client invented a string from an unknown native proxy")
    assert(fixture.flow.SelectedIndex == 0, "Unobserved native text advanced creation")
    environment.SetEpochMilliseconds(182001)
    environment.RunNextTimer()
    local failure = environment.SavedValue(environment.RunRoot .. "/client-error.json")
    assert(failure and failure.error.code == "background-ui-text-unavailable", "Missing native text did not use the existing phase timeout")
    assert(environment.TimerCount() == 0, "Client kept polling after the background text timeout")
end

do
    local environment = createEnvironment("run-background-write-retry", "character-creation", {
        ResumePhase = "avatar-background", BackgroundSaveFileFailures = 1
    })
    local fixture = installBackgroundFixture(environment)
    for _ = 1, 3 do environment.RunNextTimer() end
    assert(environment.SavedValue(environment.RunRoot .. "/client-background.json") == nil, "Failed background artifact write was accepted")
    assert(fixture.flow.SelectedIndex == 0, "Client advanced before persisting background evidence")
    environment.RunNextTimer()
    assert(fixture.flow.SelectedIndex == 3, "Background artifact retry did not release naming")
end

for _, transition in ipairs({
    { Phase = "avatar-background", GameState = "PrepareRunning" },
    { Phase = "campaign-starting", GameState = "StartLoading" }
}) do
    local environment = createEnvironment("run-loading-video-" .. transition.Phase, "character-creation", {
        ResumePhase = transition.Phase,
        StateMachineUnavailable = true
    })
    environment.GameStateChanged(transition.GameState)
    environment.RunNextTimer()
    assert(#environment.InputEvents == 1, "Client never attempted to skip the video during " .. transition.GameState)
    assert(#environment.RawInputEvents == 2, "Client omitted raw video input with no UI state machine")
    environment.GameStateChanged("Running")
    environment.SetEpochMilliseconds(4000)
    environment.RunNextTimer()
    assert(#environment.InputEvents == 1, "Client kept skipping after the loading transition")
end

-- A page torn down in StopLoading is never walked; the menu is found once the state settles.
do
    local environment = createEnvironment("run-teardown-state-menu", "character-creation")
    local startedGame = 0
    environment.SetStateWidget(visualWithContext(dataContext("gui::DCMainMenu", {
        StartGameCommand = commandProperty(function()
            startedGame = startedGame + 1
        end)
    })))
    local walks = 0
    -- The movie check reads the state machine, not the visual tree; only tree walks count.
    local getRoot = Ext.UI.GetRoot
    Ext.UI.GetRoot = function(...) walks = walks + 1; return getRoot(...) end
    environment.GameStateChanged("StopLoading")
    environment.RunNextTimer()
    assert(walks == 0 and startedGame == 0, "Client walked the UI tree during StopLoading")
    assert(environment.TimerCount() > 0, "Client stopped polling during StopLoading")
    environment.GameStateChanged("Running")
    environment.RunNextTimer()
    assert(startedGame == 1, "Client did not resume the main menu after StopLoading")
end

do
    local environment = createEnvironment("run-state-widget-menu", "character-creation")
    local startedGame = 0
    environment.SetStateWidget(visualWithContext(dataContext("gui::DCMainMenu", {
        StartGameCommand = commandProperty(function()
            startedGame = startedGame + 1
        end)
    })))

    environment.RunNextTimer()
    assert(startedGame == 1, "Client did not discover the main menu through StateWidgets")
end

do
    local environment = createEnvironment("run-character-creation", "character-creation")
    local ready = environment.SavedValue(environment.RunRoot .. "/client-ready.json")
    assert(ready ~= nil, "Character creation client did not acknowledge the armed run")
    assert(ready.status == "ready", "Character creation client wrote the wrong readiness status")
    assert(ready.scenarioId == "example.background-creation", "Client acknowledgement lost the scenario id")
    assert(environment.Harness.CharacterCreationAutomationStarted == true, "Client did not start character creation automation")
    assert(environment.Switches.CanAutoSave == false, "Client did not suppress engine autosaves")

    local startedGame = 0
    local mainMenu = dataContext("gui::DCMainMenu", {
        StartGameCommand = commandProperty(function()
            startedGame = startedGame + 1
        end)
    })
    environment.SetRoot(visualWithContext(mainMenu))
    environment.RunNextTimer()
    assert(startedGame == 1, "Client did not execute StartGameCommand")
    assert(environment.SavedValue(environment.RunRoot .. "/ui-diagnostics.json") ~= nil, "Client did not capture Noesis diagnostics")

    local selectedPreset = dataContext("gui::DifficultyPreset", { Name = "Balanced" })
    local startedCampaignWith = nil
    local difficulty = dataContext("gui::DCDMSettings", {
        Presets = { dataContext("gui::DifficultyPreset", { Name = "Explorer" }), selectedPreset },
        PresetSelectedIndex = 1,
        StartNewGame = commandProperty(function(parameter)
            startedCampaignWith = parameter
        end)
    })
    environment.SetStateWidget(visualWithContext(difficulty))
    environment.SetRoot(namedRoot({}))
    environment.RunNextTimer()
    assert(startedCampaignWith == selectedPreset, "Client did not start a campaign with the selected preset")

    for attempt = 1, 5 do
        environment.SetEpochMilliseconds(2000 + (attempt - 1) * 1500)
        environment.RunNextTimer()
    end
    assert(
        #environment.InputEvents == 0,
        "Client injected SkipVideo without an active Movie state"
    )
    assert(
        #environment.RawInputEvents == 0,
        "Client injected raw Escape without an active Movie state"
    )
    assert(#environment.InputKeys == 0, "Client used focus-dependent SDL input to skip a movie")

    environment.GameStateChanged("Movie")
    for elapsed = 0, 110000, 250 do
        environment.SetEpochMilliseconds(10000 + elapsed)
        environment.RunNextTimer()
    end
    local longMovieAttempts = #environment.InputEvents
    assert(longMovieAttempts > 5, "Synthetic movie replay did not exceed the old attempt cap")
    assert(longMovieAttempts >= 74, "Client did not preserve the 1.5 second Movie retry cadence")
    assert(
        #environment.InputEvents == longMovieAttempts
            and environment.InputEvents[longMovieAttempts].EventId == 180
            and environment.InputEvents[longMovieAttempts].DeviceId == 0,
        "Client stopped retrying SkipVideo during a 110 second Movie state"
    )
    assert(
        #environment.RawInputEvents == longMovieAttempts * 2
            and environment.RawInputEvents[longMovieAttempts * 2 - 1].Input.InputId == "escape"
            and environment.RawInputEvents[longMovieAttempts * 2 - 1].Value.State == "Pressed"
            and environment.RawInputEvents[longMovieAttempts * 2].Value.State == "Released",
        "Client stopped retrying focus-independent raw Escape during a 110 second Movie state"
    )
    environment.GameStateChanged("Running")

    local selectedFlowIndex = nil
    local exampleBackground = textContext("ls.VMSelectable", {
        Guid = BACKGROUND_UUID, Name = "Example Background native heading"
    }, { Name = "String" })
    local otherBackground = dataContext("ls.VMSelectable", {
        Guid = "00000000-0000-0000-0000-000000000001",
        IsSelectable = true
    })
    local creation
    creation = dataContext("gui::DCCharacterCreation", {
        SelectableBackgrounds = noesisCollection({ otherBackground, exampleBackground }),
        SelectedBackground = otherBackground,
        CharacterName = "Tav",
        CanEditName = true,
        Validity = dataContext("gui::CCValidity", { Name = true }),
        CharacterCreationStep = "Origin",
        IsCharacterComplete = true,
    })
    creation.SetProperty = function(self, name, value)
        if name ~= "CharacterName" then
            rawset(self, name, value)
        end
    end
    local flowPage = dataContext("Noesis::ListBox", {
        SelectedIndex = 0
    })
    flowPage.SetProperty = function(self, name, value)
        rawset(self, name, value)
        selectedFlowIndex = value
    end
    local characterName = dataContext("Noesis::TextBox", {
        Text = "Tav"
    })
    local characterNameWrites = 0
    characterName.SetProperty = function(self, name, value)
        characterNameWrites = characterNameWrites + 1
        rawset(self, name, value)
    end
    environment.SetRoot(visualWithContext(creation, backgroundElements(creation, {
        characterName = characterName,
        flowPage = flowPage
    })))
    local resetTutorials = 0
    local keptTutorials = 0
    environment.SetStateWidget(visualWithContext(dataContext("ls.DCMessageBox", {
        TitleProperty = "h402bb6d3gff93g4f4fga983g36460a611cab",
        Actions = noesisCollection({
            dataContext("ls.GameCommand", {
                BoundEvent = "UIAccept",
                ActionCommand = commandProperty(function()
                    resetTutorials = resetTutorials + 1
                end),
                ActionCommandParameter = true
            }),
            dataContext("ls.GameCommand", {
                BoundEvent = "UICancel",
                ActionCommand = commandProperty(function(parameter)
                    assert(parameter == false, "Don't Reset received the wrong command parameter")
                    keptTutorials = keptTutorials + 1
                end),
                ActionCommandParameter = false
            })
        })
    })))
    environment.RunNextTimer()
    assert(resetTutorials == 0, "Client selected Reset Tutorials")
    assert(keptTutorials == 1, "Client did not execute the second Don't Reset action")
    assert(creation.SelectedBackground == otherBackground, "Client changed the background before dismissing the tutorial prompt")

    environment.SetStateWidget(nil)
    environment.RunNextTimer()
    assert(creation.SelectedBackground == exampleBackground, "Client did not select Example Background by UUID")
    assert(selectedFlowIndex == nil, "Client skipped the native background tab")
    environment.RunNextTimer()
    assert(selectedFlowIndex == nil, "Client advanced before background bindings settled across polls")
    environment.RunNextTimer()
    assert(selectedFlowIndex == 3, "Client did not advance from gameplay to naming")
    local backgroundObservation = environment.SavedValue(environment.RunRoot .. "/client-background.json")
    assert(backgroundObservation.status == "observed", "Client did not preserve native background text")
    assert(backgroundObservation.backgroundUuid == BACKGROUND_UUID, "Background observation lost its selected UUID")
    assert(backgroundObservation.name.text == "Example Background native heading", "Client substituted the plan label for the native heading")
    assert(backgroundObservation.description.text == "Native background description", "Client did not read DummyCharacter stats description")

    environment.RunNextTimer()
    assert(creation.CharacterName == "Tav", "Client changed the game-generated character name")
    assert(characterName.Text == "Tav", "Client changed the visible character name")
    assert(characterNameWrites == 0, "Client wrote directly to the character name input")
    assert(selectedFlowIndex == 2, "Client did not advance from avatar to guardian")

    local finishedGuardian = 0
    local guardian = dataContext("gui::DCCharacterCreation", {
        CharacterCreationStep = "Companion",
        IsCharacterComplete = true,
        FinishCreating = commandProperty(function()
            finishedGuardian = finishedGuardian + 1
        end)
    })
    environment.SetRoot(visualWithContext(guardian))
    environment.RunNextTimer()
    assert(finishedGuardian == 1, "Client did not finish the guardian step")

    -- BG3 leaves the creation screen within 7.4 s and loads the world.
    environment.GameStateChanged("LoadLevel")
    environment.RunNextTimer()
    environment.GameStateChanged("Running")
    environment.SetEpochMilliseconds(121000)
    environment.RunNextTimer()
    assert(#environment.InputEvents == longMovieAttempts, "Client injected SkipVideo outside a movie")
    assert(#environment.RawInputEvents == longMovieAttempts * 2, "Client injected raw Escape outside a movie")

    local movieState = {
        State = { Name = "Movie" },
        States = noesisCollection({})
    }
    environment.SetStateStates(noesisCollection({ noesisCollection({ movieState }) }))
    environment.SetEpochMilliseconds(122500)
    environment.RunNextTimer()
    assert(
        #environment.InputEvents == longMovieAttempts + 1
            and environment.InputEvents[longMovieAttempts + 1].EventId == 180,
        "Client did not inject SkipVideo through userdata state collections"
    )
    assert(
        #environment.RawInputEvents == (longMovieAttempts + 1) * 2,
        "Client did not inject raw Escape for the opening movie"
    )
end

do
    local runId = "run-client-finalization-close"
    local environment = createEnvironment(runId, "character-creation")
    environment.PutParsedFile(environment.RunRoot .. "/server-finalizing.json", "SERVER_FINALIZING", {
        schemaVersion = 2,
        runId = runId,
        scenarioId = "example.background-creation",
        status = "finalizing",
        finalizingAtEpochMs = 2000
    })

    environment.RunNextTimer()

    local closed = environment.SavedValue(environment.RunRoot .. "/client-closed.json")
    assert(closed ~= nil and closed.status == "closed", "Client did not seal its error producer")
    assert(closed.finalizingAtEpochMs == 2000, "Client closure did not echo the finalization request")
    assert(environment.TimerCount() == 0, "Client kept polling after sealing its producer")
end

do
    local environment = createEnvironment("run-client-disallowed-never", "character-creation", {
        SavePolicy = "never"
    })
    assert(environment.Harness.CharacterCreationAutomationStarted == false, "Client accepted character creation with never save policy")
    assert(environment.TimerCount() == 0, "Disallowed creation policy scheduled automation")
    assert(environment.Switches.CanAutoSave == true, "Disallowed creation policy changed autosave state")
end

do
    local environment = createEnvironment("run-client-discard-campaign", "character-creation", {
        SavePolicy = "discard-campaign"
    })
    assert(environment.SavedValue(environment.RunRoot .. "/client-ready.json") ~= nil,
        "Client did not acknowledge a discard-campaign creation")
    assert(environment.Harness.CharacterCreationAutomationStarted == true,
        "Client did not automate a creation whose campaign is discarded")
    assert(environment.Switches.CanAutoSave == false, "A discard-campaign creation left engine autosave enabled")
end

do
    local environment = createEnvironment("run-client-no-global-switches", "character-creation", {
        GlobalSwitchesUnavailable = true
    })
    assert(environment.Harness.CharacterCreationAutomationStarted == false, "Client started without an autosave guard")
    assert(environment.TimerCount() == 0, "Client without an autosave guard scheduled automation")
end

do
    local environment = createEnvironment("run-client-missing-autosave-guard", "character-creation", {
        RemoveAutosaveGuard = true
    })
    assert(environment.Harness.CharacterCreationAutomationStarted == false, "Client started without the bridge autosave guard")
    assert(environment.TimerCount() == 0, "Client without the bridge autosave guard scheduled automation")
end

do
    local environment = createEnvironment("run-client-autosave-guard-lost", "character-creation")
    environment.SetGlobalSwitchesAvailable(false)
    environment.RunNextTimer()
    local failure = environment.SavedValue(environment.RunRoot .. "/client-error.json")
    assert(failure ~= nil and failure.error.code == "autosave-guard-lost", "Lost client autosave guard did not fail closed")
    assert(environment.TimerCount() == 0, "Client kept polling after losing its autosave guard")
end

do
    local secondBackgroundUuid = "00000000-0000-0000-0000-000000000002"
    local secondTransitionModUuid = "00000000-0000-0000-0000-000000000003"
    local environment = createEnvironment("run-direct-character-creation", "character-creation", {
        CreationPlan = {
            kind = "background",
            backgroundUuid = secondBackgroundUuid,
            backgroundName = "Second Test Background",
            requiredTransitionModUuid = secondTransitionModUuid
        }
    })
    local selectedFlowIndex = nil
    local secondBackground = textContext("ls.VMSelectable", {
        Guid = secondBackgroundUuid, Name = "Second native heading"
    }, { Name = "String" })
    local creation = dataContext("gui::DCCharacterCreation", {
        SelectableBackgrounds = { secondBackground },
        SelectedBackground = nil,
        CharacterName = "Tav",
        CanEditName = true,
        Validity = dataContext("gui::CCValidity", { Name = true }),
        CharacterCreationStep = "Gameplay",
        IsCharacterComplete = true
    })
    local flowPage = dataContext("Noesis::ListBox", {
        Name = "flowPage",
        SelectedIndex = 0,
        VisualChildrenCount = 0
    })
    flowPage.SetProperty = function(self, name, value)
        rawset(self, name, value)
        selectedFlowIndex = value
    end
    local creationRoot = visualWithContext(creation)
    local elements = backgroundElements(creation, { flowPage = flowPage })
    local children = { flowPage, elements.backgroundTab, elements.gameplayTabs, elements.backgroundPanel }
    creationRoot.VisualChildrenCount = #children
    creationRoot.Find = function()
        return nil
    end
    creationRoot.VisualChild = function(_, index)
        return children[index]
    end
    environment.SetRoot(creationRoot)

    environment.RunNextTimer()
    environment.RunNextTimer()
    environment.RunNextTimer()
    environment.RunNextTimer()
    environment.RunNextTimer()

    assert(creation.SelectedBackground == secondBackground, "Direct creation did not select the background from creationPlan")
    assert(creation.CharacterName == "Tav", "Direct creation changed the game-generated character name")
    assert(selectedFlowIndex == 2, "Direct creation did not advance through naming to the guardian")
    assert(
        #environment.RequestedModUuids == 1
            and environment.RequestedModUuids[1] == secondTransitionModUuid,
        "Direct creation did not check the transition mod from creationPlan"
    )
end

-- BG3 drops the background it was given: it reads the same other one after every write.
for _, stuck in ipairs({ "until-another", "always", "dropped-later" }) do
    local wanted, other = "00000000-0000-0000-0000-000000000002", "00000000-0000-0000-0000-000000000009"
    local environment = createEnvironment("run-held-background-" .. stuck, "character-creation", {
        CreationPlan = { kind = "background", backgroundUuid = wanted, backgroundName = "Held Background",
            requiredTransitionModUuid = "00000000-0000-0000-0000-000000000003" }
    })
    local first = textContext("ls.VMSelectable", { Guid = other, Name = "First" }, { Name = "String" })
    local requested = textContext("ls.VMSelectable", { Guid = wanted, Name = "Held" }, { Name = "String" })
    local third = textContext("ls.VMSelectable", { Guid = "00000000-0000-0000-0000-000000000008", Name = "Third" }, { Name = "String" })
    local creation = dataContext("gui::DCCharacterCreation", {
        SelectableBackgrounds = { third, requested, first }, SelectedBackground = first, CharacterName = "Tav", CanEditName = true,
        Validity = dataContext("gui::CCValidity", { Name = true }), CharacterCreationStep = "Gameplay", IsCharacterComplete = true
    })
    creation.SetProperty = function(self, name, value)
        if name == "SelectedBackground" and stuck ~= "dropped-later" and value == requested and self.SelectedBackground == first then return end
        if name == "SelectedBackground" and stuck == "always" then return end
        rawset(self, name, value)
    end
    local flowPage = dataContext("Noesis::ListBox", { Name = "flowPage", SelectedIndex = 0, VisualChildrenCount = 0 })
    flowPage.SetProperty = function(self, name, value) rawset(self, name, value) end
    local root = visualWithContext(creation)
    local elements = backgroundElements(creation, { flowPage = flowPage })
    local children = { flowPage, elements.backgroundTab, elements.gameplayTabs, elements.backgroundPanel }
    -- The panel never opens, so the client goes on asking for the background.
    if stuck == "dropped-later" then table.remove(children) end
    root.VisualChildrenCount = #children
    root.Find = function() return nil end
    root.VisualChild = function(_, index) return children[index] end
    environment.SetRoot(root)
    for second = 1, 70 do
        environment.SetEpochMilliseconds(1000 + second * 1000)
        if environment.TimerCount() == 0 then break end
        environment.RunNextTimer()
        if stuck == "dropped-later" and second == 65 then
            assert(creation.SelectedBackground == requested, "the background was not selected")
            creation.SelectedBackground = first
        elseif creation.SelectedBackground == requested and stuck ~= "dropped-later" then break end
    end
    local result = environment.SavedValue(environment.RunRoot .. "/client-error.json")
    if stuck == "dropped-later" then
        assert(creation.SelectedBackground == requested and result == nil, "a background dropped after a minute was not written again")
    elseif stuck == "until-another" then
        assert(creation.SelectedBackground == requested and result == nil, "another background first did not free the selection")
    else
        assert(result ~= nil and result.error.code == "campaign-start-stalled", "a background that BG3 never takes must repeat the campaign")
        assert(result.error.message:find("it reads " .. other, 1, true) and result.error.message:find("3 offered", 1, true), result.error.message)
    end
end

do
    local environment = createEnvironment("run-runtime", "runtime")
    assert(environment.Harness.CharacterCreationAutomationStarted == false, "Runtime arm started character creation automation")
    assert(environment.SavedValue(environment.RunRoot .. "/client-ready.json") == nil, "Runtime arm wrote a character creation acknowledgement")
    assert(environment.TimerCount() == 0, "Runtime arm scheduled character creation UI polling")
end

do
    local environment = createEnvironment("run-missing-creation-plan", "character-creation", {
        RemoveCreationPlan = true
    })
    assert(
        environment.Harness.CharacterCreationAutomationStarted == false,
        "Character creation arm without creationPlan started automation"
    )
    assert(environment.TimerCount() == 0, "Character creation arm without creationPlan scheduled UI polling")
end

do
    local planWithExtraField = creationPlan()
    planWithExtraField.unexpected = true
    local environment = createEnvironment("run-extra-plan-field", "character-creation", {
        CreationPlan = planWithExtraField
    })
    assert(
        environment.Harness.CharacterCreationAutomationStarted == false,
        "Character creation arm accepted an extra creationPlan field"
    )
    assert(environment.TimerCount() == 0, "Arm with an extra creationPlan field scheduled UI polling")
end

do
    local environment = createEnvironment("run-missing-background", "character-creation")
    environment.SetRoot(visualWithContext(dataContext("gui::DCMainMenu", {
        StartGameCommand = commandProperty(function() end)
    })))
    environment.RunNextTimer()
    environment.SetRoot(visualWithContext(
        dataContext("gui::DCDMSettings", {}),
        {
            ConfirmBtn = dataContext("Noesis::Button", {
                CommandParameter = dataContext("gui::DifficultyPreset", {}),
                Command = commandProperty(function() end)
            })
        }
    ))
    environment.RunNextTimer()
    environment.SetRoot(visualWithContext(dataContext("gui::DCCharacterCreation", {
        SelectableBackgrounds = {},
        IsCharacterComplete = true,
        FinishCreating = commandProperty(function() end)
    })))
    environment.RunNextTimer()
    environment.SetEpochMilliseconds(62000)
    environment.RunNextTimer()

    assert(
        environment.SavedValue(environment.RunRoot .. "/client-error.json") == nil,
        "Avatar phase timed out before the 110.2 second pre-creation movie can finish"
    )

    environment.SetEpochMilliseconds(182000)
    environment.RunNextTimer()

    local result = environment.SavedValue(environment.RunRoot .. "/client-error.json")
    assert(result ~= nil, "Missing requested background did not produce a client error result")
    assert(result.status == "error", "Missing requested background did not fail closed")
    assert(result.error.code == "background-not-found", "Missing requested background produced the wrong error")
    assert(
        result.error.message:find("Example Background", 1, true) ~= nil,
        "Missing background diagnostics lost creationPlan.backgroundName"
    )
end

do
    local requiredMod = "00000000-0000-0000-0000-000000000004"
    local environment = createEnvironment("run-missing-transition-mod", "character-creation", {
        CreationPlan = {
            kind = "background",
            backgroundUuid = BACKGROUND_UUID,
            backgroundName = "Named Background",
            requiredTransitionModUuid = requiredMod
        },
        TransitionModLoaded = false
    })

    local result = environment.SavedValue(environment.RunRoot .. "/client-error.json")
    assert(result ~= nil and result.status == "error", "Missing transition mod did not fail closed")
    assert(result.error.code == "required-transition-mod-missing", "Missing transition mod used the wrong error code")
    assert(result.error.message:find(requiredMod, 1, true) ~= nil, "Missing transition mod diagnostics lost its UUID")
    assert(result.error.message:find("Named Background", 1, true) ~= nil, "Missing transition mod diagnostics lost the background name")
end

do
    local environment = createEnvironment("run-client-error-write-retry", "character-creation", {
        TransitionModLoaded = false,
        ErrorSaveFileFailures = 1
    })

    assert(
        environment.SavedValue(environment.RunRoot .. "/client-error.json") == nil,
        "Failed first client error write was reported as persisted"
    )
    assert(environment.TimerCount() == 1, "Client error writer did not schedule a retry")
    environment.RunNextTimer()

    local result = environment.SavedValue(environment.RunRoot .. "/client-error.json")
    assert(result ~= nil and result.status == "error", "Client error retry did not persist the artifact")
    assert(result.error.code == "required-transition-mod-missing", "Client error retry changed the error")
end

do
    local environment = createEnvironment("run-movie-timeout", "character-creation")
    environment.GameStateChanged("Movie")
    environment.SetEpochMilliseconds(2000)
    environment.RunNextTimer()
    environment.SetEpochMilliseconds(182001)
    environment.RunNextTimer()

    local result = environment.SavedValue(environment.RunRoot .. "/client-error.json")
    assert(result ~= nil and result.status == "error", "Movie state beyond 180 seconds did not fail")
    assert(result.error.code == "movie-skip-timeout", "Movie timeout used the wrong error code")
end

do
    local environment = createEnvironment("run-two-movies", "character-creation")
    environment.GameStateChanged("Movie")
    environment.SetEpochMilliseconds(2000)
    environment.RunNextTimer()
    environment.SetEpochMilliseconds(172000)
    environment.RunNextTimer()

    environment.GameStateChanged("Running")
    environment.GameStateChanged("Movie")
    environment.SetEpochMilliseconds(172100)
    environment.RunNextTimer()
    environment.SetEpochMilliseconds(342100)
    environment.RunNextTimer()

    assert(
        environment.SavedValue(environment.RunRoot .. "/client-error.json") == nil,
        "A second Movie inherited the first Movie's 180 second window"
    )
end

do
    local environment = createEnvironment("run-global-timeout", "character-creation")
    environment.SetEpochMilliseconds(601001)
    environment.RunNextTimer()

    local result = environment.SavedValue(environment.RunRoot .. "/client-error.json")
    assert(result ~= nil and result.status == "error", "Global client timeout did not fail")
    assert(result.error.code == "character-creation-timeout", "Global client timeout used the wrong error code")
    assert(
        result.startedAtEpochMs == 601000 and result.completedAtEpochMs == 601000,
        "Client timeout timestamps escaped the armed run window"
    )
end

do
    local environment = createEnvironment("run-server-terminal-result", "character-creation")
    local resultPath = environment.RunRoot .. "/result.json"
    environment.PutParsedFile(resultPath, "SERVER_RESULT", {
        schemaVersion = 2,
        runId = "run-server-terminal-result",
        scenarioId = "example.background-creation",
        status = "passed",
        startedAtEpochMs = 2000,
        completedAtEpochMs = 3000,
        assertions = {
            {
                id = "background-applied",
                passed = true,
                message = "Server completed the creation scenario"
            }
        }
    })

    environment.RunNextTimer()

    assert(environment.TimerCount() == 0, "Client kept polling after the server wrote a terminal result")
    assert(environment.SavedValue(resultPath) == nil, "Client overwrote the server terminal result")
end

do
    local environment = createEnvironment("run-phase-after-movie", "character-creation")
    environment.GameStateChanged("Movie")
    environment.SetEpochMilliseconds(2000)
    environment.RunNextTimer()
    environment.SetEpochMilliseconds(112000)
    environment.RunNextTimer()

    environment.GameStateChanged("Running")
    environment.SetEpochMilliseconds(171000)
    environment.RunNextTimer()
    assert(
        environment.SavedValue(environment.RunRoot .. "/client-error.json") == nil,
        "Movie time consumed the main-menu phase budget"
    )

    environment.SetEpochMilliseconds(173000)
    environment.RunNextTimer()
    local result = environment.SavedValue(environment.RunRoot .. "/client-error.json")
    assert(result ~= nil and result.status == "error", "Main-menu phase did not time out after its post-movie budget")
    assert(result.error.code == "campaign-start-stalled", "A main menu that never answered is no verdict of its scenario")
end

local ELF = "6c038dcb-7eb5-431d-84f8-cecfaf1c0c5a"
local DWARF = "0ab2874d-cfdc-405e-8a97-d37bfbb23c52"
local HIGH_ELF = "4fda6bce-0b91-4427-901f-690c2d091c47"
local WOOD_ELF = "a459ba68-a9ec-4c8e-b127-602615f5b4c0"
local function speciesPlan()
    local plan = creationPlan()
    plan.raceUuid, plan.subRaceUuid = ELF, WOOD_ELF
    return plan
end
local function raceItem(guid)
    return textContext("ls.VMSelectableRace", { Guid = guid, Name = "Native race name" }, { Name = "String" })
end
do
    local environment = createEnvironment("run-species-async-list", "character-creation", {
        CreationPlan = speciesPlan(), ResumePhase = "avatar-background"
    })
    local fixture = installBackgroundFixture(environment)
    local creation = fixture.creation
    local elf, dwarf, oldWood, high = raceItem(ELF), raceItem(DWARF), raceItem(WOOD_ELF), raceItem(HIGH_ELF)
    creation.SelectableRaces, creation.SelectedRace = noesisCollection({ dwarf, elf }), dwarf
    creation.SelectableSubRaces, creation.SelectedSubRace = noesisCollection({ high, oldWood }), high
    local raceWrites, subraceWrites, currentWood = 0, 0, nil
    creation.SetProperty = function(self, key, value)
        if key == "SelectedRace" then
            assert(value == elf); raceWrites = raceWrites + 1
        elseif key == "SelectedSubRace" then
            assert(value == currentWood, "Client retained a subrace item from the previous race list")
            subraceWrites = subraceWrites + 1
            rawset(self, key, value)
        else rawset(self, key, value) end
    end
    environment.RunNextTimer()
    environment.RunNextTimer()
    assert(raceWrites == 1 and subraceWrites == 0 and fixture.flow.SelectedIndex == 0,
        "An asynchronous race setter must not be repeated or advance the avatar")
    creation.SelectedRace = elf
    environment.RunNextTimer()
    environment.RunNextTimer()
    assert(subraceWrites == 0, "Client selected from an unchanged stale subrace list")
    currentWood = raceItem(WOOD_ELF)
    creation.SelectableSubRaces = noesisCollection({ currentWood })
    environment.RunNextTimer()
    assert(subraceWrites == 1 and creation.SelectedSubRace == currentWood and fixture.flow.SelectedIndex == 0)
    for _ = 1, 4 do environment.RunNextTimer() end
    assert(fixture.flow.SelectedIndex == 3, "Species selection must continue through the native background to Naming")
    local observation = environment.SavedValue(environment.RunRoot .. "/client-background.json")
    assert(observation.speciesSelection.verified and observation.speciesSelection.raceUuid == ELF
        and observation.speciesSelection.subRaceUuid == WOOD_ELF)
    assert(observation.backgroundUuid == BACKGROUND_UUID)
    assert(observation.speciesBindings.SelectedSubRace.guidRaw == WOOD_ELF)
end

for _, issue in ipairs({ "race-missing", "race-duplicate", "subrace-foreign", "subrace-duplicate", "guid-type", "setter-no-effect" }) do
    local environment = createEnvironment("run-species-" .. issue, "character-creation", {
        CreationPlan = speciesPlan(), ResumePhase = "avatar-background"
    })
    local fixture = installBackgroundFixture(environment)
    local creation, elf, high, wood = fixture.creation, raceItem(ELF), raceItem(HIGH_ELF), raceItem(WOOD_ELF)
    creation.SelectableRaces, creation.SelectedRace = noesisCollection({ elf }), elf
    creation.SelectableSubRaces, creation.SelectedSubRace = noesisCollection({ high, wood }), high
    if issue == "race-missing" then creation.SelectableRaces = noesisCollection({})
    elseif issue == "race-duplicate" then creation.SelectableRaces = noesisCollection({ elf, raceItem(ELF) })
    elseif issue == "subrace-foreign" then creation.SelectableSubRaces = noesisCollection({ high })
    elseif issue == "subrace-duplicate" then creation.SelectableSubRaces = noesisCollection({ wood, raceItem(WOOD_ELF) })
    elseif issue == "guid-type" then elf.Guid = { Value = ELF }
    else creation.SetProperty = function() end end
    environment.RunNextTimer()
    environment.SetEpochMilliseconds(182001)
    environment.RunNextTimer()
    local failure = environment.SavedValue(environment.RunRoot .. "/client-error.json")
    assert(failure and fixture.flow.SelectedIndex == 0, issue .. " must stop before background and Naming")
end

for _, issue in ipairs({ "missing-race", "invalid-race", "invalid-subrace", "mismatch-race", "mismatch-subrace" }) do
    local plan, commandPlan = speciesPlan(), speciesPlan()
    if issue == "missing-race" then plan.raceUuid = nil
    elseif issue == "invalid-race" then plan.raceUuid = "Elf"
    elseif issue == "invalid-subrace" then plan.subRaceUuid = "Wood Elf"
    elseif issue == "mismatch-race" then commandPlan.raceUuid = DWARF
    else commandPlan.subRaceUuid = HIGH_ELF end
    local environment = createEnvironment("run-species-plan-" .. issue, "character-creation", {
        CreationPlan = plan, CommandCreationPlan = commandPlan
    })
    assert(not environment.Harness.CharacterCreationAutomationStarted and environment.TimerCount() == 0,
        issue .. " must not arm species creation")
end

local CHOICE_ID = "EX_TestRacialChoice_Wisdom"
local CHOICE_HANDLE = "h12345678g1234g1234g1234g123456789012"
local OLD_HANDLE = "h12345678g1234g1234g1234g123456789013"
local function racialChoiceFixture(runId, options)
    options = options or {}
    local plan = speciesPlan()
    plan.racePassiveId = CHOICE_ID
    local environment = createEnvironment(runId, "character-creation", {
        CreationPlan = plan, ResumePhase = "avatar-background", Stats = { [CHOICE_ID] = { DisplayName = CHOICE_HANDLE } },
        Defer = options.Defer
    })
    local fixture = installBackgroundFixture(environment)
    fixture.elements.raceTab = dataContext("Noesis::ListBoxItem", { Tag = "race" })
    fixture.elements.racePanel = dataContext("Noesis::StackPanel", {})
    fixture.elements.raceListBox = dataContext("Noesis::ListBox", {})
    fixture.elements.gameplayTabs.SelectedItem = fixture.elements.raceTab
    fixture.creation.SelectedRace, fixture.creation.SelectedSubRace = raceItem(ELF), raceItem(WOOD_ELF)
    fixture.creation.SelectableRaces = { fixture.creation.SelectedRace }
    fixture.creation.SelectableSubRaces = { fixture.creation.SelectedSubRace }
    local function option(handle, value)
        return dataContext("ls.VMCharacterCreationPassive", { Name = handle, Value = value, Enabled = true, Blocked = false })
    end
    fixture.option = option
    fixture.choice, fixture.old = option(CHOICE_HANDLE, 0), option(OLD_HANDLE, options.ExistingChoice and 1 or 0)
    fixture.group = dataContext("ls.VMCharacterCreationPassives", {
        MaxSelectedPassiveCount = 1, SelectedPassiveCount = options.ExistingChoice and 1 or 0,
        IsComplete = options.ExistingChoice == true, Passives = { fixture.choice, fixture.old }
    })
    fixture.creation.RaceProgressionDetails = { NotSubPassiveSelectors = { fixture.group }, SubPassiveSelectors = {} }
    fixture.calls = {}
    fixture.creation.TogglePassive = commandProperty(function(item)
        assert(item == fixture.choice or item == fixture.old, "A stale proxy or a string was passed to TogglePassive")
        fixture.calls[#fixture.calls + 1] = item.Name
        if not options.Deferred then
            item.Value = 1 - item.Value
            fixture.group.SelectedPassiveCount = fixture.choice.Value + fixture.old.Value
            fixture.group.IsComplete = fixture.group.SelectedPassiveCount == 1
        end
    end)
    return environment, fixture
end

do
    local environment, fixture = racialChoiceFixture("run-racial-passive-panel")
    fixture.elements.gameplayTabs.SelectedItem = fixture.elements.backgroundTab
    local panel = fixture.elements.racePanel
    fixture.elements.racePanel = nil
    environment.RunNextTimer()
    assert(fixture.elements.gameplayTabs.SelectedItem == fixture.elements.raceTab and #fixture.calls == 0)
    environment.RunNextTimer()
    assert(#fixture.calls == 0 and fixture.flow.SelectedIndex == 0, "A missing race panel did not block passive selection")
    fixture.elements.racePanel = panel
    for _ = 1, 8 do environment.RunNextTimer() end
    assert(#fixture.calls == 1 and fixture.flow.SelectedIndex == 3, "Opening Background later reopened the race panel")
end

-- SE v33 renders Noesis in parallel with Lua. The race tab write from a timer callback closed BG3;
-- every Noesis access must wait for Ext.UI.Defer.
do
    local environment, fixture = racialChoiceFixture("run-racial-passive-ui-thread", { Defer = true })
    fixture.elements.gameplayTabs.SelectedItem = fixture.elements.backgroundTab
    local tabWrites = {}
    fixture.elements.gameplayTabs.SetProperty = function(self, name, value)
        table.insert(tabWrites, { name = name, onUiThread = environment.OnUiThread() })
        rawset(self, name, value)
    end
    environment.RunTimerOnly()
    assert(#environment.ThreadViolations == 0, "The creation timer touched Noesis: " .. tostring(environment.ThreadViolations[1]))
    assert(#tabWrites == 0 and environment.DeferredUiCount() == 1, "The race tab write was not deferred to the UI update")
    environment.RunTimerOnly()
    assert(environment.DeferredUiCount() == 1, "A second UI step was queued before the first one ran")
    assert(environment.FlushUi() == 1)
    assert(#tabWrites == 1 and tabWrites[1].name == "SelectedItem" and tabWrites[1].onUiThread,
        "The race tab was not selected inside the UI update")
    for _ = 1, 10 do environment.RunNextTimer() end
    assert(#environment.ThreadViolations == 0, "Creation touched Noesis outside the UI update: "
        .. tostring(environment.ThreadViolations[1]))
    assert(#fixture.calls == 1 and fixture.flow.SelectedIndex == 3, "Deferred UI steps did not reach Naming")
    local diagnostics = environment.SavedValue(environment.RunRoot .. "/ui-diagnostics.json")
    assert(diagnostics and diagnostics.UiDispatch == "deferred", "UI diagnostics do not record the deferred dispatch")
end

-- Without Ext.UI.Defer (SE v32) the same steps run in place and still reach Naming.
do
    local environment, fixture = racialChoiceFixture("run-racial-passive-direct-dispatch")
    fixture.elements.gameplayTabs.SelectedItem = fixture.elements.backgroundTab
    for _ = 1, 10 do environment.RunNextTimer() end
    assert(#fixture.calls == 1 and fixture.flow.SelectedIndex == 3, "Direct UI steps did not reach Naming")
    local diagnostics = environment.SavedValue(environment.RunRoot .. "/ui-diagnostics.json")
    assert(diagnostics and diagnostics.UiDispatch == "direct", "UI diagnostics do not record the direct dispatch")
end

-- A UI update that never runs the queued step fails the run instead of hanging silently.
do
    local environment, fixture = racialChoiceFixture("run-racial-passive-ui-stall", { Defer = true })
    environment.RunTimerOnly()
    environment.SetEpochMilliseconds(2000 + 119999)
    environment.RunTimerOnly()
    assert(environment.SavedValue(environment.RunRoot .. "/client-error.json") == nil and environment.TimerCount() == 1)
    environment.SetEpochMilliseconds(2000 + 120000)
    environment.RunTimerOnly()
    local failure = environment.SavedValue(environment.RunRoot .. "/client-error.json")
    assert(failure and failure.error.code == "ui-defer-stalled", "A stalled UI step did not fail the run")
    assert(environment.DeferredUiCount() == 1 and fixture.flow.SelectedIndex == 0)
end

-- Movie skips stay on the timer: the engine input queue is never written from the UI update.
do
    local environment = createEnvironment("run-deferred-movie-input", "character-creation", { Defer = true })
    environment.SetStateStates(noesisCollection({ noesisCollection({
        { State = { Name = "Movie" }, States = noesisCollection({}) }
    }) }))
    environment.RunNextTimer()
    environment.SetEpochMilliseconds(4000)
    environment.RunNextTimer()
    assert(#environment.ThreadViolations == 0, "Movie handling crossed threads: " .. tostring(environment.ThreadViolations[1]))
    assert(#environment.InputEvents == 1 and #environment.RawInputEvents == 2,
        "The timer did not skip the movie observed by the UI update")
end

do
    local environment, fixture = racialChoiceFixture("run-racial-passive-async", { ExistingChoice = true, Deferred = true })
    for _ = 1, 4 do environment.RunNextTimer() end
    assert(#fixture.calls == 1 and fixture.calls[1] == OLD_HANDLE and fixture.flow.SelectedIndex == 0)
    assert(environment.SavedValue(environment.RunRoot .. "/client-racial-passive.json").status == "before-toggle")
    for _ = 1, 3 do environment.RunNextTimer() end
    assert(#fixture.calls == 1, "A deferred deselection was dispatched more than once")
    fixture.old = fixture.option(OLD_HANDLE, 0)
    fixture.choice = fixture.option(CHOICE_HANDLE, 0)
    fixture.group.Passives = { fixture.choice, fixture.old }
    fixture.group.SelectedPassiveCount, fixture.group.IsComplete = 0, false
    environment.RunNextTimer()
    environment.RunNextTimer()
    assert(#fixture.calls == 2 and fixture.calls[2] == CHOICE_HANDLE and fixture.flow.SelectedIndex == 0)
    for _ = 1, 3 do environment.RunNextTimer() end
    assert(#fixture.calls == 2 and fixture.flow.SelectedIndex == 0, "A command return was mistaken for an applied choice")
    fixture.choice.Value, fixture.group.SelectedPassiveCount, fixture.group.IsComplete = 1, 1, true
    for _ = 1, 6 do environment.RunNextTimer() end
    assert(fixture.flow.SelectedIndex == 3 and #fixture.calls == 2)
    local observation = environment.SavedValue(environment.RunRoot .. "/client-racial-passive.json")
    assert(observation.status == "verified" and observation.passiveId == CHOICE_ID and observation.actionCount == 2)
    assert(environment.SavedValue(environment.RunRoot .. "/client-background.json").racialPassiveSelection.verified)
    fixture.choice.Value, fixture.group.SelectedPassiveCount, fixture.group.IsComplete = 0, 0, false
    fixture.creation.IsCharacterComplete = true
    environment.RunNextTimer()
    assert(fixture.flow.SelectedIndex == 3 and #fixture.calls == 2, "Confirmation changed or accepted a lost passive choice")
end

for _, issue in ipairs({ "already-selected", "duplicate-name", "wrong-case", "disabled", "blocked", "count-mismatch", "wrong-capacity", "command-disabled", "command-error", "mutate-then-error", "incoherent-completion", "missing-stats" }) do
    local environment, fixture = racialChoiceFixture("run-racial-passive-" .. issue)
    if issue == "already-selected" then
        fixture.choice.Value, fixture.group.SelectedPassiveCount, fixture.group.IsComplete = 1, 1, true
    elseif issue == "duplicate-name" then fixture.old.Name = CHOICE_HANDLE
    elseif issue == "wrong-case" then fixture.choice.Name = CHOICE_HANDLE:upper()
    elseif issue == "disabled" then fixture.choice.Enabled = false
    elseif issue == "blocked" then fixture.choice.Blocked = true
    elseif issue == "count-mismatch" then fixture.group.SelectedPassiveCount = 1
    elseif issue == "wrong-capacity" then fixture.group.MaxSelectedPassiveCount = 2
    elseif issue == "command-disabled" then fixture.creation.TogglePassive.CanExecute = function() return false end
    elseif issue == "command-error" then fixture.creation.TogglePassive.Execute = function() error("Native command failed") end
    elseif issue == "mutate-then-error" then fixture.creation.TogglePassive.Execute = function()
        fixture.choice.Value, fixture.group.SelectedPassiveCount, fixture.group.IsComplete = 1, 1, true
        error("Native command failed after changing its target")
    end
    elseif issue == "incoherent-completion" then fixture.group.IsComplete = true
    else Ext.Stats.Get = function() return nil end end
    for _ = 1, 7 do environment.RunNextTimer() end
    assert(#fixture.calls == 0, issue .. " must not toggle a passive")
    if issue == "already-selected" then assert(fixture.flow.SelectedIndex == 3)
    else
        assert(fixture.flow.SelectedIndex == 0, issue .. " must block Naming")
        environment.SetEpochMilliseconds(182001)
        environment.RunNextTimer()
        assert(environment.SavedValue(environment.RunRoot .. "/client-error.json"), issue .. " must terminate by the phase deadline")
    end
end

do
    local environment, fixture = racialChoiceFixture("run-racial-passive-diagnostic-retention", { Deferred = true })
    local captures = 0
    environment.Harness.RacialSelectionDiagnostics = { Read = function(plan)
        assert(plan.racePassiveId == CHOICE_ID)
        captures = captures + 1
        return { capture = captures }
    end }
    fixture.choice.Name = "h12345678g1234g1234g1234g123456789014"
    for _ = 1, 3 do environment.RunNextTimer() end
    local path = environment.RunRoot .. "/client-racial-passive.json"
    local original = environment.SavedValue(path).nativeDefinitions
    assert(original.capture == 1 and original.observedAtEpochMs == 2000)
    fixture.choice.Name = CHOICE_HANDLE
    environment.RunNextTimer()
    assert(environment.SavedValue(path).status == "before-toggle" and environment.SavedValue(path).nativeDefinitions == original,
        "Recovery from missing data discarded its previous static definitions snapshot")
    fixture.choice.Value, fixture.group.SelectedPassiveCount, fixture.group.IsComplete = 1, 1, true
    environment.RunNextTimer()
    assert(environment.SavedValue(path).status == "command-observed" and environment.SavedValue(path).nativeDefinitions == original)
    for _ = 1, 4 do environment.RunNextTimer() end
    assert(environment.SavedValue(path).status == "verified" and environment.SavedValue(path).nativeDefinitions.capture == 2
        and captures == 2, "Final acceptance did not recapture definitions exactly once")
end

do
    local environment, fixture = racialChoiceFixture("run-racial-passive-write-failure")
    local save = Ext.IO.SaveFile
    Ext.IO.SaveFile = function(path, value)
        if path:match("/client%-racial%-passive%.json$") then return false end
        return save(path, value)
    end
    for _ = 1, 6 do environment.RunNextTimer() end
    assert(#fixture.calls == 0 and fixture.flow.SelectedIndex == 0,
        "A native toggle was issued before its observation could be persisted")
    environment.SetEpochMilliseconds(182001)
    environment.RunNextTimer()
    local failure = environment.SavedValue(environment.RunRoot .. "/client-error.json")
    assert(failure and failure.error.code == "racial-passive-observation-write-failed")
end

for _, issue in ipairs({ "orphan", "number", "hyphen", "too-long", "case-mismatch", "missing-command-choice" }) do
    local plan, commandPlan = speciesPlan(), speciesPlan()
    plan.racePassiveId, commandPlan.racePassiveId = CHOICE_ID, CHOICE_ID
    if issue == "orphan" then plan.raceUuid, plan.subRaceUuid = nil, nil
    elseif issue == "number" then plan.racePassiveId = 1
    elseif issue == "hyphen" then plan.racePassiveId = "EX-Bad"
    elseif issue == "too-long" then plan.racePassiveId = string.rep("x", 151)
    elseif issue == "case-mismatch" then commandPlan.racePassiveId = CHOICE_ID:lower()
    else commandPlan.racePassiveId = nil end
    local environment = createEnvironment("run-racial-passive-plan-" .. issue, "character-creation", {
        CreationPlan = plan, CommandCreationPlan = commandPlan
    })
    assert(not environment.Harness.CharacterCreationAutomationStarted and environment.TimerCount() == 0,
        issue .. " must not arm creation")
end

-- A race with eight traits from a pool selector and one extra trait from a second one.
local function traitHandle(index) return string.format("h%08xg1234g1234g1234g123456789012", index) end
local function groupsFixture(runId, options)
    options = options or {}
    local plan = speciesPlan()
    local poolIds, stats = {}, {}
    for index = 1, 8 do
        poolIds[index] = "EX_Trait" .. index
        stats[poolIds[index]] = { DisplayName = traitHandle(index) }
    end
    stats.EX_Extra = { DisplayName = traitHandle(200) }
    plan.racePassiveGroups = { { capacity = 8, passiveIds = poolIds } }
    if not options.SingleGroup then plan.racePassiveGroups[2] = { capacity = 1, passiveIds = { "EX_Extra" } } end
    local environment = createEnvironment(runId, "character-creation", {
        CreationPlan = plan, ResumePhase = "avatar-background", Stats = stats, Defer = options.Defer
    })
    local fixture = installBackgroundFixture(environment)
    fixture.elements.raceTab = dataContext("Noesis::ListBoxItem", { Tag = "race" })
    fixture.elements.racePanel = dataContext("Noesis::StackPanel", {})
    fixture.elements.raceListBox = dataContext("Noesis::ListBox", {})
    fixture.elements.gameplayTabs.SelectedItem = fixture.elements.raceTab
    fixture.creation.SelectedRace, fixture.creation.SelectedSubRace = raceItem(ELF), raceItem(WOOD_ELF)
    fixture.creation.SelectableRaces = { fixture.creation.SelectedRace }
    fixture.creation.SelectableSubRaces = { fixture.creation.SelectedSubRace }
    local function option(handle, value)
        return dataContext("ls.VMCharacterCreationPassive", { Name = handle, Value = value, Enabled = true, Blocked = false })
    end
    -- The pool holds 40 entries; eight are requested, the first two unrequested ones start selected.
    local pool = {}
    for index = 1, 40 do pool[index] = option(traitHandle(index), 0) end
    if options.Preselected then pool[20].Value, pool[21].Value = 1, 1 end
    fixture.pool = dataContext("ls.VMCharacterCreationPassives", {
        MaxSelectedPassiveCount = 8, SelectedPassiveCount = options.Preselected and 2 or 0, IsComplete = false, Passives = pool
    })
    -- The extra-trait selector shares one entry with the pool, as the traditional list does.
    local extra = { option(traitHandle(200), 0), option(traitHandle(3), 0) }
    fixture.extra = dataContext("ls.VMCharacterCreationPassives", {
        MaxSelectedPassiveCount = 1, SelectedPassiveCount = 0, IsComplete = false, Passives = extra
    })
    local groups = { fixture.pool }
    if not options.SingleGroup then groups[2] = fixture.extra end
    if options.DuplicatePool then
        local copy = {}
        for index = 1, 40 do copy[index] = option(traitHandle(index), 0) end
        groups[#groups + 1] = dataContext("ls.VMCharacterCreationPassives", {
            MaxSelectedPassiveCount = 8, SelectedPassiveCount = 0, IsComplete = false, Passives = copy })
    end
    fixture.creation.RaceProgressionDetails = { NotSubPassiveSelectors = { groups[1] },
        SubPassiveSelectors = { table.unpack(groups, 2) } }
    fixture.calls = {}
    local function recount(group)
        local count = 0
        for _, item in ipairs(group.Passives) do count = count + item.Value end
        group.SelectedPassiveCount = count
        group.IsComplete = count == group.MaxSelectedPassiveCount
    end
    fixture.creation.TogglePassive = commandProperty(function(item)
        fixture.calls[#fixture.calls + 1] = item.Name
        if options.Deferred then return end
        item.Value = 1 - item.Value
        for _, group in ipairs(groups) do recount(group) end
    end)
    fixture.recount = function() for _, group in ipairs(groups) do recount(group) end end
    return environment, fixture
end

do
    local environment, fixture = groupsFixture("run-racial-passive-groups", { Preselected = true })
    for _ = 1, 80 do if fixture.flow.SelectedIndex ~= 3 then environment.RunNextTimer() end end
    assert(fixture.flow.SelectedIndex == 3, "Eight traits and the extra trait did not reach Naming")
    assert(#fixture.calls == 11, "Expected two deselections and nine selections, got " .. #fixture.calls)
    assert(fixture.calls[1] == traitHandle(20) and fixture.calls[2] == traitHandle(21), "Unrequested entries were not cleared first")
    for index = 1, 8 do assert(fixture.pool.Passives[index].Value == 1, "Pool trait not selected: " .. index) end
    assert(fixture.pool.Passives[20].Value == 0 and fixture.pool.SelectedPassiveCount == 8 and fixture.pool.IsComplete)
    assert(fixture.extra.Passives[1].Value == 1 and fixture.extra.Passives[2].Value == 0, "The extra selector chose the wrong entry")
    local observation = environment.SavedValue(environment.RunRoot .. "/client-racial-passive-groups.json")
    assert(observation.status == "verified" and #observation.groups == 2 and observation.groups[1].capacity == 8)
    assert(observation.groups[1].entries == 40 and observation.actionCount == 11)
    assert(environment.SavedValue(environment.RunRoot .. "/client-background.json").racialPassiveGroupsSelection.verified)
    -- A lost choice before confirmation blocks the avatar and is never re-toggled.
    fixture.pool.Passives[4].Value = 0
    fixture.recount()
    fixture.creation.IsCharacterComplete = true
    environment.RunNextTimer()
    assert(#fixture.calls == 11, "Confirmation re-toggled a lost trait")
end

do
    local environment, fixture = groupsFixture("run-racial-passive-groups-deferred", { SingleGroup = true, Deferred = true })
    for _ = 1, 4 do environment.RunNextTimer() end
    assert(#fixture.calls == 1, "A pending command was dispatched again before it was observed")
    fixture.pool.Passives[1].Value = 1
    fixture.recount()
    for _ = 1, 4 do environment.RunNextTimer() end
    assert(#fixture.calls == 2 and fixture.calls[2] == traitHandle(2), "The next trait waited for the observed command")
end

for _, issue in ipairs({ "missing-group", "ambiguous-group", "missing-entry", "duplicate-entry", "disabled", "blocked", "count-mismatch", "missing-stats" }) do
    local environment, fixture = groupsFixture("run-racial-passive-groups-" .. issue, { DuplicatePool = issue == "ambiguous-group" })
    if issue == "missing-group" then fixture.pool.MaxSelectedPassiveCount = 7
    elseif issue == "missing-entry" then fixture.pool.Passives[5].Name = traitHandle(300)
    elseif issue == "duplicate-entry" then fixture.pool.Passives[30].Name = traitHandle(2)
    elseif issue == "disabled" then fixture.pool.Passives[1].Enabled = false
    elseif issue == "blocked" then fixture.pool.Passives[1].Blocked = true
    elseif issue == "count-mismatch" then fixture.pool.SelectedPassiveCount = 3
    elseif issue == "missing-stats" then Ext.Stats.Get = function() return nil end end
    for _ = 1, 7 do environment.RunNextTimer() end
    assert(#fixture.calls == 0, issue .. " must not toggle a trait")
    assert(fixture.flow.SelectedIndex == 0, issue .. " must block Naming")
    environment.SetEpochMilliseconds(182001)
    environment.RunNextTimer()
    assert(environment.SavedValue(environment.RunRoot .. "/client-error.json"), issue .. " must terminate by the phase deadline")
end

do
    -- The native command budget stops a selector that never settles.
    local environment, fixture = groupsFixture("run-racial-passive-groups-budget", { SingleGroup = true })
    fixture.creation.TogglePassive = commandProperty(function(item)
        fixture.calls[#fixture.calls + 1] = item.Name
        item.Value = 1 - item.Value
        fixture.recount()
        -- An engine-side refresh drops the choice again right away.
        item.Value = 0
        fixture.recount()
    end)
    for _ = 1, 120 do environment.RunNextTimer() end
    assert(#fixture.calls <= 24, "The command budget was exceeded: " .. #fixture.calls)
    assert(fixture.flow.SelectedIndex == 0)
end

for _, issue in ipairs({ "orphan", "both", "short", "capacity", "mismatch" }) do
    local plan, commandPlan = speciesPlan(), speciesPlan()
    for _, candidate in ipairs({ plan, commandPlan }) do
        candidate.racePassiveGroups = { { capacity = 2, passiveIds = { "EX_A", "EX_B" } } }
    end
    if issue == "orphan" then plan.raceUuid, plan.subRaceUuid = nil, nil
    elseif issue == "both" then plan.racePassiveId, commandPlan.racePassiveId = CHOICE_ID, CHOICE_ID
    elseif issue == "short" then plan.racePassiveGroups[1].passiveIds[2] = nil
    elseif issue == "capacity" then plan.racePassiveGroups[1].capacity = 0
    else commandPlan.racePassiveGroups[1].passiveIds[2] = "EX_C" end
    local environment = createEnvironment("run-racial-passive-groups-plan-" .. issue, "character-creation", {
        CreationPlan = plan, CommandCreationPlan = commandPlan
    })
    assert(not environment.Harness.CharacterCreationAutomationStarted and environment.TimerCount() == 0,
        issue .. " must not arm creation")
end
print("Character creation racial passive groups: 16 cases passed")

-- Campaign start: BG3 can stay in Running after FinishCreating, behind a message box that nobody reads.
-- The healthy starts leave that screen in 0.7 to 7.4 s.
local TUTORIALS_TITLE, TUTORIALS_TEXT = "h402bb6d3gff93g4f4fga983g36460a611cab", "h86f06e64g4588g4798gb828gf6e0268122af"
local function startWorld(name, settings)
    settings = settings or {}
    local environment = createEnvironment("run-start-" .. name, "character-creation", { Defer = true,
        SavePolicy = "discard-campaign", ResumePhase = settings.Phase or "guardian", Translations = settings.Translations })
    local world = { Environment = environment, Now = 2000, Finished = 0, Pressed = 0, Answered = 0 }
    world.Creation = dataContext("gui::DCCharacterCreation", { CharacterCreationStep = "Companion", IsCharacterComplete = true,
        FinishCreating = commandProperty(function()
            world.Finished = world.Finished + 1
            if settings.OnFinish then settings.OnFinish(world) end
        end),
        CheckShowTutorialsQuestion = commandProperty(function(parameter)
            assert(parameter == false, "The tutorials must stay as they are")
            world.Answered = world.Answered + 1
            if settings.OnAnswer then settings.OnAnswer(world) end
        end) })
    if settings.Page ~= false then environment.SetRoot(visualWithContext(world.Creation)) end
    local function button(event, label)
        return dataContext("ls.VMMessageBoxAction", { Name = label, BoundEvent = event,
            ActionCommand = commandProperty(function() world.Pressed = world.Pressed + 1 end) })
    end
    function world.ShowBox(fields)
        local properties = { Actions = { button("UIAccept", "Load"), fields.Second and button("UICancel", "Delete") or nil } }
        for key, value in pairs(fields) do properties[key] = value end
        environment.SetStateWidget(visualWithContext(textContext("ls.DCMessageBox", properties,
            { TitleProperty = "ls.LocaString", CheckBox = "Boolean", Actions = "Object" })))
    end
    function world.CloseBox() environment.SetStateWidget(nil) end
    function world.Error() return environment.SavedValue(environment.RunRoot .. "/client-error.json") end
    function world.Diagnostics() return environment.SavedValue(environment.RunRoot .. "/ui-diagnostics.json").CampaignStart end
    -- Plays the time in polls of the harness and returns how long the automation went on.
    function world.Play(milliseconds)
        local from = world.Now
        while world.Now < from + milliseconds and environment.TimerCount() > 0 and world.Error() == nil do
            world.Now = world.Now + 250
            environment.SetEpochMilliseconds(world.Now)
            environment.RunNextTimer()
        end
        assert(#environment.ThreadViolations == 0, name .. " read the UI outside its thread: "
            .. table.concat(environment.ThreadViolations, ","))
        return world.Now - from
    end
    return world
end

do
    local world = startWorld("unknown-box", { Translations = { h11111111g2222g3333g4444g555555555555 = "Connection lost" },
        OnFinish = function(world)
            world.ShowBox({ TitleProperty = "h11111111g2222g3333g4444g555555555555", TextProperty = "Load the last save?",
                CheckBox = true, Second = true })
        end })
    local elapsed = world.Play(560000)
    local failure = world.Error()
    assert(failure and failure.error.code == "campaign-start-message-box" and elapsed <= 11000,
        "A box after FinishCreating cost " .. elapsed .. " ms and ended with " .. tostring(failure and failure.error.code))
    for _, part in ipairs({ "Connection lost", "h11111111g2222g3333g4444g555555555555", "Load the last save?",
        'UIAccept "Load"', 'UICancel "Delete"', "phase campaign-starting" }) do
        assert(failure.error.message:find(part, 1, true), "The error lost " .. part .. ": " .. failure.error.message)
    end
    assert(world.Pressed == 0 and world.Answered == 0 and world.Finished == 1, "The harness pressed a button of an unknown box")
    local start = world.Diagnostics()
    assert(start.Phase == "campaign-starting" and start.GameState == "Running" and start.ListedBox == nil
        and start.MessageBox.title.text == "Connection lost" and start.MessageBox.text.text == "Load the last save?"
        and #start.MessageBox.buttons == 2 and start.MessageBox.fields.CheckBox == "true"
        and start.MessageBox.fields.Actions == "<table>", "The diagnostics did not keep the box")
end

do
    local world = startWorld("silent")
    local elapsed = world.Play(560000)
    local failure = world.Error()
    assert(failure and failure.error.code == "campaign-start-stalled" and elapsed >= 30000 and elapsed <= 31000,
        "A start that never left the creation screen cost " .. elapsed .. " ms")
    assert(failure.error.message:find("creation screen", 1, true) and world.Diagnostics().CreationStep == "Companion"
        and world.Diagnostics().MessageBox == nil and world.Finished == 1, "A silent stall lost its evidence")
end

for _, case in ipairs({
    { Name = "handle", Box = { TitleProperty = TUTORIALS_TITLE } },
    { Name = "name", Box = { UUIDProperty = "UUIDTutorialsCheck", TitleProperty = "Tutorials" } },
    { Name = "translated-title", Box = { TitleProperty = "Tutorials" } },
    { Name = "translated-text", Box = { TitleProperty = "Tutorials", TextProperty = "Show the\ntutorials again?" } },
    { Name = "shared-title", Box = { TitleProperty = "Tutorials", TextProperty = "Delete every save?" }, Unknown = true },
    -- Many boxes of the game share this name.
    { Name = "shared-name", Box = { UUIDProperty = "GameMsgID", TitleProperty = "Overwrite" }, Unknown = true },
    { Name = "another-handle", Box = { TitleProperty = "h11111111g2222g3333g4444g555555555555" }, Unknown = true },
    { Name = "unread", Box = {}, Unknown = true }
}) do
    for _, phase in ipairs({ "guardian", "avatar-naming" }) do
        local world = startWorld("tutorials-" .. case.Name .. "-" .. phase, { Phase = phase,
            Translations = { [TUTORIALS_TITLE] = "Tutorials", [TUTORIALS_TEXT] = "Show the<br>tutorials again?" },
            OnFinish = phase == "guardian" and function(world) world.ShowBox(case.Box) end or nil,
            OnAnswer = function(world)
                world.CloseBox()
                if phase == "guardian" then world.Environment.GameStateChanged("LoadLevel") end
            end })
        if phase == "avatar-naming" then world.ShowBox(case.Box) end
        local elapsed = world.Play(12000)
        local label = case.Name .. " in " .. phase
        assert(world.Pressed == 0, "The harness pressed a button: " .. label)
        if case.Unknown then
            assert(world.Answered == 0 and world.Error().error.code == "campaign-start-message-box" and elapsed <= 11000,
                "An unknown box did not end the start: " .. label)
        else
            assert(world.Answered == 1 and world.Error() == nil, "The listed question was not answered once: " .. label)
        end
    end
end

do
    -- The box that the game itself opens in some campaigns. Its first button resets the tutorials of the profile.
    for _, order in ipairs({ { "UIAccept", "UICancel" }, { "UICancel", "UIAccept" } }) do
        local pressed = {}
        local world = startWorld("tutorials-welcome-back-" .. order[1], { OnFinish = function(world)
            local buttons = {}
            for index, event in ipairs(order) do
                buttons[index] = dataContext("ls.VMMessageBoxAction", { BoundEvent = event, ActionCommand = commandProperty(function()
                    pressed[#pressed + 1] = event
                    world.CloseBox()
                    world.Environment.GameStateChanged("LoadLevel")
                end) })
            end
            world.ShowBox({ TitleProperty = "h9ba0158egeb2ag40e8g84f4g23f979fadf09", TextProperty = "h6fa04b19g93a0g424ag8cd2g5a1e961affde",
                UUIDProperty = "GameMsgID", Actions = buttons })
        end })
        world.Play(12000)
        assert(table.concat(pressed, ",") == "UICancel" and world.Error() == nil,
            "The welcome back box was answered with " .. table.concat(pressed, ","))
    end
end

do
    -- A listed question that stays up after its answer is answered once and then reported.
    local world = startWorld("tutorials-stuck", { OnFinish = function(world) world.ShowBox({ TitleProperty = TUTORIALS_TITLE }) end })
    local elapsed = world.Play(560000)
    assert(world.Answered == 1 and world.Error().error.code == "campaign-start-message-box" and elapsed <= 21000
        and world.Diagnostics().ListedBox == "tutorials" and world.Diagnostics().ClosedBoxes == 1, "A stuck question was not reported")
end

do
    -- The slowest healthy start: 7.4 s on the creation screen, 41.6 s in one loading state and videos in between.
    local world = startWorld("healthy", { OnFinish = function(world) world.LeavesAt = world.Now + 7400 end })
    local searches, find = 0, Ext.UI.GetRoot
    world.Play(7400)
    assert(world.Finished == 1 and world.Error() == nil, "The start did not finish the creation")
    Ext.UI.GetRoot = function(...) searches = searches + 1; return find(...) end
    for _, step in ipairs({ { "StartLoading", 500 }, { "LoadLevel", 41600 }, { "SwapLevel", 1000 }, { "PrepareRunning", 110000 } }) do
        world.Environment.GameStateChanged(step[1])
        world.Play(step[2])
    end
    world.Environment.GameStateChanged("Running")
    -- A scenario may open its own boxes and take its whole time.
    world.ShowBox({ TitleProperty = "Scenario box" })
    world.Play(390000)
    assert(world.Error() == nil and searches == 0 and world.Pressed == 0, "A campaign that started was still watched: "
        .. tostring(world.Error() and world.Error().error.message))
    world.Play(100000)
    assert(world.Error().error.code == "character-creation-timeout"
        and world.Error().error.message:find("the campaign had started", 1, true),
        "The expiry did not say that the scenario, and not the start, was slow")
end

for _, case in ipairs({ { "guardian", "LoadLevel" }, { "avatar-background", "LoadSession" } }) do
    local world = startWorld("loading-" .. case[2], { Phase = case[1], Page = case[1] == "guardian" })
    world.Play(500)
    world.Environment.GameStateChanged(case[2])
    local elapsed = world.Play(560000)
    local failure = world.Error()
    assert(failure and failure.error.code == "campaign-start-stalled" and failure.error.message:find(case[2], 1, true)
        and elapsed >= 120000 and elapsed <= 121000, "A frozen load cost " .. elapsed .. " ms: " .. case[2])
end

do
    local world = startWorld("menu-box", { Phase = "main-menu", Page = false })
    world.ShowBox({ TitleProperty = "A notice" })
    local elapsed = world.Play(560000)
    assert(world.Error().error.code == "campaign-start-message-box" and world.Pressed == 0 and elapsed <= 21000,
        "A box over the main menu cost " .. elapsed .. " ms")
end
print("Campaign start watch: 21 cases passed")

-- Menu return: the real client harness opens the game menu, runs its command and accepts the native prompt.
local MAIN_MENU_TITLE = "hcd513626gb5dag4f11gbb01gf07ec2826423"
local function menuReturnWorld(name, overrides)
    local settings = overrides or {}
    local environment = createEnvironment("run-menu-return-" .. name, "character-creation", {
        MenuReturnProbe = settings.Flag ~= false and settings.Session == nil and true or nil,
        Session = settings.Session, SavePolicy = settings.SavePolicy or "discard-campaign",
        ResumePhase = "campaign-starting", Defer = settings.Defer ~= false
    })
    local world = { Environment = environment, Now = 2000, MenuCommands = 0, Accepted = 0, Refused = 0,
        EvidenceRoot = environment.RunRoot }
    local function action(event, label, onExecute)
        return dataContext("ls.VMMessageBoxAction", { Name = label, BoundEvent = event, ActionCommandParameter = label,
            ActionCommand = commandProperty(function(parameter) assert(parameter == label); onExecute() end) })
    end
    world.Actions = {
        action("UICancel", "No", function() world.Refused = world.Refused + 1 end),
        action("UIAccept", "Yes", function()
            assert(environment.SavedValue(world.EvidenceRoot .. "/menu-return-confirming.json"),
                "The prompt was accepted before its evidence")
            world.Accepted = world.Accepted + 1
            if not settings.Stuck then environment.GameStateChanged("UnloadLevel") end
        end)
    }
    local box = dataContext("ls.DCMessageBox", { TitleProperty = settings.Title or MAIN_MENU_TITLE, Actions = world.Actions })
    local menu = visualWithContext(dataContext("ls.DCGameMenu", { MainMenuCommand = commandProperty(function()
        world.MenuCommands = world.MenuCommands + 1
        environment.SetStateWidget(nil)
        environment.SetRoot(visualWithContext(box))
        if settings.OnPrompt then settings.OnPrompt(world) end
    end) }))
    menu.Name, menu.IsVisible = "GameMenu", true
    -- In a loaded level the state machine lists nothing and the menu hangs from the canvas.
    function world.Open()
        if not settings.Canvas then environment.SetStateWidget(menu); return end
        menu.Type = "ls.UIWidget"
        local grid = { Type = "Grid", VisualChildrenCount = 1, VisualChild = function() return menu end }
        environment.SetRoot({ Type = "ls.UICanvas", VisualChildrenCount = 1, VisualChild = function() return grid end })
    end
    -- Escape opens the menu on the attempt the case asks for.
    function world.Run(count)
        for _ = 1, count do
            world.Now = world.Now + 125
            environment.SetEpochMilliseconds(world.Now)
            if environment.TimerCount() == 0 then return end
            environment.RunNextTimer()
            local attempts = #environment.RawInputEvents // 2 + #environment.InputEvents
            if world.MenuCommands == 0 and attempts >= (settings.OpensAt or 1) then world.Open() end
        end
    end
    function world.Finish()
        environment.PutParsedFile(environment.RunRoot .. "/result.json", "RESULT", { schemaVersion = 2,
            runId = "run-menu-return-" .. name, scenarioId = "example.background-creation", status = "passed",
            startedAtEpochMs = 2000, completedAtEpochMs = 2000 })
    end
    function world.Request(runId)
        environment.PutParsedFile(environment.RunRoot .. "/menu-return-request.json", "REQUEST", { schemaVersion = 2,
            runId = runId or "run-menu-return-" .. name, scenarioId = "example.background-creation", status = "requested" })
    end
    function world.Saved(stage) return environment.SavedValue(world.EvidenceRoot .. "/menu-return-" .. stage .. ".json") end
    return world
end

for _, case in ipairs({ { true }, { false }, { true, true } }) do
    local defer = case[1]
    local world = menuReturnWorld("accepted-" .. tostring(defer) .. "-" .. tostring(case[2]), { Defer = defer, OpensAt = 2, Canvas = case[2] })
    world.Request(); world.Run(10)
    assert(#world.Environment.RawInputEvents == 0, "The probe touched the menu before the scenario ended")
    world.Finish(); world.Run(60)
    assert(world.MenuCommands == 1 and world.Accepted == 1 and world.Refused == 0,
        "The probe did not execute the menu command and its confirmation once")
    local fields = world.Saved("confirming")
    assert(fields.status == "confirming" and fields.details.boxTitle == MAIN_MENU_TITLE and fields.details.inputs == 2
        and fields.details.box == "UICancel=No;UIAccept=Yes" and world.Saved("error") == nil, "The confirmation lost its evidence")
    assert(#world.Environment.RawInputEvents == 2 and #world.Environment.InputEvents == 1
        and world.Environment.InputEvents[1].EventId == 77, "Escape and the logical event must alternate")
    assert(#world.Environment.ThreadViolations == 0, "The probe broke the UI thread rule: "
        .. table.concat(world.Environment.ThreadViolations, ","))
    assert(world.Environment.TimerCount() == 0, "The finished probe or automation kept polling")
end

for _, case in ipairs({
    { Name = "never-opens", OpensAt = 99, Code = "menu-return-timeout", Reason = "menu-not-found" },
    { Name = "another-prompt", Code = "message-box-unexpected", Title = "h0" },
    { Name = "no-accept", Code = "message-box-without-accept", Change = function(world) world.Actions[2] = nil end },
    { Name = "two-accepts", Code = "message-box-ambiguous",
        Change = function(world) world.Actions[1].BoundEvent = "UIAccept" end },
    { Name = "disabled", Code = "confirmation-command-disabled",
        Change = function(world) world.Actions[2].ActionCommand.CanExecute = function() return false end end },
    { Name = "guard-lost", Code = "autosave-guard-lost", OpensAt = 99, Change = function(world)
        world.Environment.SetGlobalSwitchesAvailable(false)
    end },
}) do
    local world = menuReturnWorld(case.Name, { OpensAt = case.OpensAt, Title = case.Title })
    world.Finish(); world.Request()
    if case.Change then case.Change(world) end
    world.Run(500)
    local failure = world.Saved("error")
    assert(failure and failure.details.code == case.Code and (not case.Reason or failure.details.reason == case.Reason),
        case.Name .. " ended with " .. tostring(failure and failure.details.code))
    assert(world.Accepted == 0 and #world.Environment.RawInputEvents // 2 + #world.Environment.InputEvents <= 8,
        "A failed probe acted without its evidence: " .. case.Name)
end

for _, session in ipairs({ false, true }) do
    -- The box was up before the return started, so the error has to say which one it is.
    local world = menuReturnWorld("early-box-" .. tostring(session), {})
    world.Finish(); world.Request()
    local pressed = 0
    world.Environment.SetStateWidget(visualWithContext(dataContext("ls.DCMessageBox", { TitleProperty = "A notice",
        TextProperty = "Overwrite the save?", Actions = { dataContext("ls.VMMessageBoxAction", { Name = "Yes",
            BoundEvent = "UIAccept", ActionCommand = commandProperty(function() pressed = pressed + 1 end) }) } })))
    if session then
        -- One that closes by itself does not refuse the return.
        world.Run(8); world.Environment.SetStateWidget(nil); world.Run(60)
        assert(world.Accepted == 1 and world.Saved("error") == nil, "A box that closed by itself refused the return")
    else
        local before = world.Now
        world.Run(500)
        local details = world.Saved("error").details
        assert(details.code == "message-box-before-command" and world.Now - before <= 12000, "The refused return was slow")
        assert(details.messageBox.title.text == "A notice" and details.messageBox.text.text == "Overwrite the save?"
            and details.messageBox.buttons[1].event == "UIAccept" and details.messageBox.buttons[1].name.text == "Yes"
            and details.messageBox.summary:find("Overwrite the save?", 1, true), "The refused return did not say which box it met")
        assert(world.MenuCommands == 0 and #world.Environment.RawInputEvents == 0, "The refused return touched the game")
    end
    assert(pressed == 0, "The return pressed a button of an unknown box")
end

for _, case in ipairs({ { Name = "no-flag", Flag = false }, { Name = "saving", SavePolicy = "create-test-fixture" } }) do
    local world = menuReturnWorld(case.Name, case)
    world.Finish(); world.Request(); world.Run(60)
    assert(#world.Environment.RequiredModules == 0 and #world.Environment.RawInputEvents == 0 and world.MenuCommands == 0,
        "The probe ran without its own arm: " .. case.Name)
end
do
    local world = menuReturnWorld("foreign", {})
    world.Finish(); world.Request("run-other"); world.Run(60)
    assert(#world.Environment.RawInputEvents == 0 and world.Saved("error") == nil, "Another run's request drove the probe")
end
print("Menu return probe client: 14 cases passed")

-- A campaign session asks for the same return in the channel of its next run, after the finished run lost its own.
local function sessionReturnWorld(name, overrides)
    local settings = overrides or {}
    local runId = "run-menu-return-" .. name
    settings.Session = { sessionId = "session-run-1", position = 2, launchRunId = "run-1", previousRunId = "run-1" }
    local world = menuReturnWorld(name, settings)
    local environment = world.Environment
    local nextRoot = "BG3InGameHarness/TestHarness/runs/run-next"
    world.NextArm = arm("run-next")
    world.NextArm.savePolicy = "discard-campaign"
    world.NextArm.createdAtEpochMs, world.NextArm.expiresAtEpochMs = 9500, 609500
    world.NextArm.session = { sessionId = "session-run-1", position = 3, launchRunId = "run-1", previousRunId = runId }
    world.NextRequest = { schemaVersion = 2, runId = "run-next", scenarioId = world.NextArm.scenarioId,
        sessionId = "session-run-1", previousRunId = runId, saveId = "__new_campaign__", requestedAtEpochMs = 9600 }
    -- The server finalizes, the client closes, and then the runner archives and removes the finished channel.
    -- The runner may do that before this state reads the end: the server does not wait for the client of a discarded campaign.
    function world.EndRun(unseen)
        if not unseen then
            environment.PutParsedFile(environment.RunRoot .. "/server-finalizing.json", "FINALIZING", { schemaVersion = 2,
                runId = runId, scenarioId = world.NextArm.scenarioId, status = "finalizing", finalizingAtEpochMs = 2000 })
            world.Run(8)
            assert(environment.SavedValue(environment.RunRoot .. "/client-closed.json"), "The automation did not close")
        end
        for _, file in ipairs({ "/server-finalizing.json", "/command.json", "/autosave-guard.json", "/client-progress.json" }) do
            environment.RemoveFile(environment.RunRoot .. file)
        end
        environment.RemoveFile(ARM_PATH)
        world.EvidenceRoot = nextRoot
        world.Now = 10000
        environment.SetEpochMilliseconds(world.Now)
    end
    function world.ArmNext() environment.PutParsedFile(ARM_PATH, "NEXT_ARM", world.NextArm) end
    function world.RequestNext()
        environment.PutParsedFile(nextRoot .. "/reload-request.json", "NEXT_REQUEST", world.NextRequest)
    end
    function world.Answer(fileName) return environment.SavedValue(nextRoot .. "/" .. fileName) end
    function world.Untouched()
        return #environment.RawInputEvents == 0 and #environment.InputEvents == 0 and world.MenuCommands == 0
            and world.Accepted == 0
    end
    return world
end

do
    local world = sessionReturnWorld("session-accepted", { OpensAt = 2, Canvas = true })
    world.RequestNext(); world.Run(8)
    assert(world.Untouched(), "The return started while the scenario was still running")
    world.Environment.RemoveFile("BG3InGameHarness/TestHarness/runs/run-next/reload-request.json")
    world.EndRun(); world.Run(10)
    assert(world.Untouched(), "The return started without a next arm")
    world.ArmNext(); world.Run(10)
    assert(world.Untouched(), "The return started before the request")
    world.RequestNext()
    local acknowledged
    world.Actions[2].ActionCommand.CanExecute = function()
        acknowledged = world.Answer("reload-requested.json")
        return true
    end
    world.Run(60)
    assert(world.MenuCommands == 1 and world.Accepted == 1 and world.Refused == 0, "The campaign was not left exactly once")
    assert(acknowledged and acknowledged.status == "reloading" and acknowledged.runId == "run-next"
        and acknowledged.sessionId == "session-run-1" and acknowledged.previousRunId == "run-menu-return-session-accepted"
        and acknowledged.saveId == "__new_campaign__" and acknowledged.acknowledgedAtEpochMs >= 9500,
        "The prompt was accepted before the acknowledgement")
    assert(world.Saved("confirming").runId == "run-next" and world.Answer("reload-error.json") == nil, "The return lost its evidence")
    assert(world.Environment.SavedValue(world.Environment.RunRoot .. "/menu-return-confirming.json") == nil,
        "The return wrote into the finished channel")
    assert(#world.Environment.ThreadViolations == 0 and world.Environment.TimerCount() == 0, "The finished return kept polling")
end

do
    local world = sessionReturnWorld("session-end-unseen", { Canvas = true })
    world.EndRun(true); world.Run(10)
    assert(world.Untouched(), "The return started without a next arm")
    world.ArmNext(); world.RequestNext(); world.Run(60)
    assert(world.Accepted == 1 and world.Answer("reload-requested.json") and world.Environment.TimerCount() == 0,
        "A campaign whose end was read only by the runner was never left")
    assert(world.Environment.SavedValue(world.Environment.RunRoot .. "/client-error.json") == nil, "The ended run reported an error")
end

for _, case in ipairs({
    { Name = "never-opens", OpensAt = 99, Code = "menu-return-timeout" },
    { Name = "another-prompt", Title = "h0", Code = "message-box-unexpected", Says = 'title "h0"' },
    { Name = "guard-lost-before", Code = "autosave-guard-lost", Before = function(world)
        world.Environment.Switches.CanAutoSave = true
    end },
    { Name = "guard-lost-during", OpensAt = 3, Code = "autosave-guard-lost", After = function(world)
        world.Environment.Switches.CanAutoSave = true
    end },
    { Name = "another-save", Code = "invalid-reload-request", Before = function(world)
        world.NextRequest.saveId = "ProtectedSave__AutoSave_0"
    end },
    { Name = "another-predecessor", Code = "invalid-reload-request", Before = function(world)
        world.NextRequest.previousRunId = "run-1"
    end },
    { Name = "outside-window", Code = "invalid-reload-request", Before = function(world)
        world.NextRequest.requestedAtEpochMs = 9499
    end },
}) do
    local world = sessionReturnWorld("session-" .. case.Name, { OpensAt = case.OpensAt, Title = case.Title })
    world.EndRun()
    if case.Before then case.Before(world) end
    world.Run(4)
    world.ArmNext(); world.RequestNext(); world.Run(6)
    if case.After then case.After(world) end
    world.Run(500)
    local failure = world.Answer("reload-error.json")
    assert(failure and failure.runId == "run-next" and failure.status == "error" and failure.error.code == case.Code
        and type(failure.error.message) == "string", case.Name .. " ended with " .. tostring(failure and failure.error.code))
    assert(case.Says == nil or failure.error.message:find(case.Says, 1, true), "The runner was not told which box it was")
    assert(world.Accepted == 0 and world.Answer("reload-requested.json") == nil, "A refused return was acknowledged: " .. case.Name)
    assert(world.Saved("error").details.code == case.Code, "A refused return lost its evidence: " .. case.Name)
end

for _, case in ipairs({
    { "another-session", function(next) next.session.sessionId = "session-other" end },
    { "another-launch", function(next) next.session.launchRunId = "run-0" end },
    { "a-skipped-position", function(next) next.session.position = 4 end },
    { "another-previous-run", function(next) next.session.previousRunId = "run-1" end },
    { "no-session", function(next) next.session = nil end },
    { "a-saving-campaign", function(next) next.savePolicy = "create-test-fixture" end },
    { "a-loaded-save", function(next)
        next.mode, next.savePolicy, next.saveId, next.creationPlan = "runtime", "never", "harness-fixture__AutoSave_0", nil
    end },
}) do
    local world = sessionReturnWorld("session-foreign-" .. case[1], {})
    world.EndRun()
    case[2](world.NextArm)
    world.ArmNext(); world.RequestNext(); world.Run(60)
    assert(world.Untouched() and world.Answer("reload-requested.json") == nil and world.Answer("reload-error.json") == nil,
        "An arm of " .. case[1] .. " drove the return")
    assert(world.Environment.TimerCount() == 0, "The watch survived a foreign arm: " .. case[1])
end

do
    -- The runner withdraws the arm while the prompt is open: nothing is accepted and nothing is acknowledged.
    local world = sessionReturnWorld("session-withdrawn", { OnPrompt = function(world)
        world.Environment.RemoveFile(ARM_PATH)
    end })
    world.EndRun(); world.ArmNext(); world.RequestNext(); world.Run(60)
    assert(world.MenuCommands == 1 and world.Accepted == 0 and world.Answer("reload-requested.json") == nil,
        "A withdrawn return was accepted")
end

do
    local world = sessionReturnWorld("session-late", {})
    world.EndRun(); world.Now = 601000 + 180000; world.Run(4)
    world.NextArm.createdAtEpochMs, world.NextArm.expiresAtEpochMs = world.Now, world.Now + 600000
    world.NextRequest.requestedAtEpochMs = world.Now
    world.ArmNext(); world.RequestNext(); world.Run(60)
    assert(world.Untouched() and world.Environment.TimerCount() == 0, "The watch outlived its window")
end

do
    local world = menuReturnWorld("session-saving", { SavePolicy = "create-test-fixture", Session = {
        sessionId = "session-run-1", position = 1, launchRunId = "run-menu-return-session-saving" } })
    world.Finish(); world.Run(20)
    assert(#world.Environment.RequiredModules == 0, "A campaign that saves watched for a return")
end
print("Campaign session return client: 19 cases passed")

print("BG3 character creation client runtime tests passed")

-- Subclass campaigns select their real parent class before finalizing the avatar.
do
    local plan = creationPlan()
    plan.classUuid = "a865965f-501b-46e9-9eaa-7748e8c04d09"
    local environment = createEnvironment("run-class-wizard", "character-creation", {
        CreationPlan = plan, ResumePhase = "avatar-background"
    })
    Ext.Require = function(mod, path) path = path or mod; return dofile("mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/" .. path) end
    local fixture = installBackgroundFixture(environment)
    Ext.StaticData = { Get = function(uuid, kind)
        return uuid == plan.classUuid and kind == "ClassDescription" and { Name = "Wizard" } or nil
    end }
    local wizard = textContext("ls.VMSelectableClass", { Guid = "", IDString = "Wizard" }, {})
    fixture.creation.SelectableClasses = noesisCollection({ wizard })
    fixture.creation.SelectedClass = nil
    for _ = 1, 8 do if environment.TimerCount() > 0 then environment.RunNextTimer() end end
    assert(fixture.creation.SelectedClass == wizard, "Requested class did not reach the native creation model")
    local observation = environment.SavedValue(environment.RunRoot .. "/client-background.json")
    assert(observation and observation.classSelection.verified, "Class selection lacks stable evidence")
end
print("Character creation class plan: 2 assertions passed")
-- Optional class steering is matched between the arm and the command before any UI work.
do
    local plan, commandPlan = creationPlan(), creationPlan()
    plan.classUuid = 'b4225a4b-4bbe-4d97-9e3c-4719dbd1487c'
    commandPlan.classUuid = plan.classUuid
    local environment = createEnvironment('run-class-plan', 'character-creation', {
        CreationPlan = plan, CommandCreationPlan = commandPlan
    })
    assert(environment.Harness.CharacterCreationAutomationStarted, 'Valid class plan must arm character creation')
end
for _, bad in ipairs({'invalid', 'e8b1eab0-ef11-40a2-8a0b-cee8d062bf2a'}) do
    local plan, commandPlan = creationPlan(), creationPlan()
    plan.classUuid = 'b4225a4b-4bbe-4d97-9e3c-4719dbd1487c'
    commandPlan.classUuid = bad
    local environment = createEnvironment('run-class-plan-rejected-' .. bad, 'character-creation', {
        CreationPlan = plan, CommandCreationPlan = commandPlan
    })
    assert(not environment.Harness.CharacterCreationAutomationStarted, 'Mismatched class must not arm creation')
end
print('BG3 class plan tests passed: 3')
