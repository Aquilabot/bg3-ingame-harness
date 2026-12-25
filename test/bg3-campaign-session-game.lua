-- The game side of a campaign session for bg3-campaign-session-files.test.ts. The real startup bridge, client harness
-- and server harness run here on the folder that the real runner code writes, in one new environment for every Lua state
-- the game creates. Only Script Extender, the pages and the scenario body are doubles.
-- Arguments: the Script Extender folder, the load order, and the title of the prompt that leaves a campaign.
local extenderRoot, loadOrder, promptTitle = arg[1], {}, arg[3]
for uuid in arg[2]:gmatch("[^,]+") do loadOrder[#loadOrder + 1] = uuid end
local CORE = "mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/"
local ARM_PATH = "BG3InGameHarness/TestHarness/arm.json"

local json = dofile("lua-tests/fixtures/plain-json.lua")
local encode, decode = json.Encode, json.Decode

local function loadFile(path)
    local file = io.open(extenderRoot .. "/" .. path, "rb")
    if file == nil then return nil end
    local contents = file:read("a")
    file:close()
    return contents
end

-- Script Extender creates missing folders, so a late write of an old state would bring a removed channel back.
local function saveFile(path, contents)
    local target = extenderRoot .. "/" .. path
    local file = io.open(target, "wb")
    if file == nil then
        os.execute("mkdir -p '" .. target:match("^(.*)/") .. "'")
        file = assert(io.open(target, "wb"))
    end
    file:write(contents)
    file:close()
    return true
end

local function say(line) print(line); io.stdout:flush() end
local game = { Clock = 0, States = {}, Inputs = {}, Switches = {}, State = "Menu" }

local function newState()
    local state = { Timers = {} }
    local environment = setmetatable({ ModuleUUID = "41d551b8-e0c1-4c12-8a29-1be03b5f9054", Mods = { BG3InGameHarness = {} } },
        { __index = _G })
    function state.Load(path) return assert(loadfile(path, "t", environment))() end
    environment.Osi = setmetatable({}, { __index = function(_, name) say("OSIRIS " .. name); error("no Osiris call is allowed") end })
    environment.Ext = {
        Require = function(_, path) return state.Load(CORE .. path) end,
        IO = { LoadFile = loadFile, SaveFile = saveFile },
        Json = { Parse = decode, Stringify = encode },
        Timer = {
            -- Whole seconds, one ahead so that a write of this fast game never precedes the arm it answers.
            ClockEpoch = function() return os.time() + 1 end,
            MonotonicTime = function() return game.Clock end,
            Cancel = function() return true end,
            WaitForRealtime = function(_, callback) state.Timers[#state.Timers + 1] = callback; return #state.Timers end
        },
        Utils = {
            GetGameState = function() return game.State end,
            GetGlobalSwitches = function() return game.Switches end,
            Include = function() end, Print = function() end, PrintError = say
        },
        Mod = {
            GetLoadOrder = function() return loadOrder end,
            IsModLoaded = function(uuid)
                for _, loaded in ipairs(loadOrder) do if loaded == uuid then return true end end
                return false
            end
        },
        UI = {
            Defer = function(callback) callback() end,
            GetRoot = function() return nil end,
            GetStateMachine = function()
                return { State = { Widgets = {}, StateWidgets = { game.Page }, States = {} } }
            end
        },
        Input = { InjectKeyPress = function() end, GetInputManager = function()
            return { InputDefinitions = {}, DeviceEventInjects = {}, InputInjects = game.Inputs }
        end },
        Events = {
            GameStateChanged = { Subscribe = function() end, Unsubscribe = function() end },
            SessionLoaded = { Subscribe = function(_, callback) state.SessionLoaded = callback end }
        }
    }
    game.States[#game.States + 1] = state
    return state
end

local function command(run) return { CanExecute = function() return true end, Execute = function() run() end } end
local function page(contextType, context, name)
    context.Type = contextType
    return { Name = name, IsVisible = true, DataContext = context, VisualChildrenCount = 0, Find = function() end }
end
local function clientState()
    local client = newState()
    client.Load("bridge/client-startup-bridge.lua")
    client.Load(CORE .. "Client/TestHarness.lua")
end

local enterMenu
local function enterCampaign()
    local arm = decode(loadFile(ARM_PATH))
    say("CAMPAIGN " .. arm.runId .. " " .. tostring(game.Switches.CanAutoSave))
    game.States, game.Inputs, game.Page, game.State = {}, {}, nil, "Running"
    -- The creation screens are not played here: their client suite covers them.
    saveFile("BG3InGameHarness/TestHarness/runs/" .. arm.runId .. "/client-progress.json", encode({ schemaVersion = 2,
        runId = arm.runId, scenarioId = arm.scenarioId, phase = "campaign-starting", updatedAtEpochMs = arm.createdAtEpochMs }))
    clientState()
    local server = newState()
    server.Load(CORE .. "Server/TestHarness.lua").RegisterScenario({
        Id = arm.scenarioId, Mode = arm.mode, SavePolicy = arm.savePolicy,
        Run = function(context)
            for _, id in ipairs(arm.requiredAssertionIds) do context:Assert(id, true, id .. " holds") end
            context:Finish()
        end
    })
    server.SessionLoaded()
end

-- The engine may leave any value in the switch between two Lua states, so the menu starts with autosaves on.
enterMenu = function()
    say("MENU")
    game.States, game.Inputs, game.State, game.Switches = {}, {}, "Menu", { CanAutoSave = true }
    game.Page = page("gui::DCMainMenu", { StartGameCommand = command(function()
        game.Page = page("gui::DCDMSettings", { Presets = { {} }, PresetSelectedIndex = 0,
            StartNewGame = command(function() game.Next = enterCampaign end) })
    end) })
    clientState()
end

local function openGameMenu()
    game.Page = page("ls.DCGameMenu", { MainMenuCommand = command(function()
        game.Page = page("ls.DCMessageBox", { TitleProperty = promptTitle, Actions = {
            { BoundEvent = "UICancel", Name = "No", ActionCommand = command(function() say("REFUSED") end) },
            { BoundEvent = "UIAccept", Name = "Yes", ActionCommand = command(function() game.Next = enterMenu end) }
        } })
    end) }, "GameMenu")
end

enterMenu()
local deadline = os.time() + 60
while os.time() < deadline do
    game.Clock = game.Clock + 250
    for _, state in ipairs(game.States) do
        local pending = state.Timers
        state.Timers = {}
        for _, callback in ipairs(pending) do callback() end
    end
    if game.State == "Running" and game.Page == nil and #game.Inputs > 0 then openGameMenu() end
    if game.Next then
        local enter = game.Next
        game.Next = nil
        enter()
    end
    os.execute("sleep 0.01")
end
