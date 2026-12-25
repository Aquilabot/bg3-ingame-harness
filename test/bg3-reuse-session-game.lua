-- The game side of a runtime session with --reuse-world for bg3-reuse-session-files.test.ts. The real startup
-- bridge and server harness, runtime fixture and world baseline run here on the folder that the real runner code
-- writes; Osiris LoadGame starts new Lua states on a new copy of the save. Only Script Extender, the world and the
-- scenario bodies are doubles. Arguments: the Script Extender folder, the load order, and a file that says what each
-- scenario body does: one line per started run, "pass", "fail", "wound" (passes and hurts the host) or "exit".
local extenderRoot, loadOrder = arg[1], {}
for uuid in arg[2]:gmatch("[^,]+") do loadOrder[#loadOrder + 1] = uuid end
local plays = {}
for line in io.lines(arg[3]) do plays[#plays + 1] = line end
local CORE = "mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/"
local ARM_PATH = "BG3InGameHarness/TestHarness/arm.json"
local json = dofile("lua-tests/fixtures/plain-json.lua")
local World = dofile("lua-tests/fixtures/reuse-world.lua")

local function loadFile(path)
    local file = io.open(extenderRoot .. "/" .. path, "rb")
    if file == nil then return nil end
    local contents = file:read("a")
    file:close()
    return contents
end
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
local game = { Clock = 0, States = {}, Switches = { CanAutoSave = true }, Started = 0 }

local function newState()
    local state = { Timers = {}, Serial = 0 }
    local environment = setmetatable({ ModuleUUID = "41d551b8-e0c1-4c12-8a29-1be03b5f9054", Mods = { BG3InGameHarness = {} }, Osi = {} },
        { __index = _G })
    function state.Load(path) return assert(loadfile(path, "t", environment))() end
    environment.Ext = {
        Require = function(_, path) return state.Load(CORE .. path) end,
        IO = { LoadFile = loadFile, SaveFile = saveFile },
        Json = { Parse = json.Decode, Stringify = json.Encode },
        Timer = {
            -- Whole seconds, one ahead so that a write of this fast game never precedes the arm it answers.
            ClockEpoch = function() return os.time() + 1 end,
            MonotonicTime = function() return game.Clock end,
            Cancel = function(id) state.Timers[id] = nil; return true end,
            WaitForRealtime = function(delay, callback)
                state.Serial = state.Serial + 1
                state.Timers[state.Serial] = { At = game.Clock + delay, Run = callback }
                return state.Serial
            end
        },
        Utils = { GetGameState = function() return "Running" end, GetGlobalSwitches = function() return game.Switches end,
            Include = function() end, Print = function() end, PrintError = say },
        Mod = { GetLoadOrder = function() return loadOrder end, IsModLoaded = function(uuid) return uuid == World.MOD end },
        UI = { GetRoot = function() return nil end, GetStateMachine = function() return nil end },
        Input = {},
        Events = { GameStateChanged = { Subscribe = function() end, Unsubscribe = function() end },
            SessionLoaded = { Subscribe = function(_, callback) state.SessionLoaded = callback end } }
    }
    state.Environment = environment
    game.States[#game.States + 1] = state
    return state
end

-- The engine log line that the runner counts, and the two Lua states of the loaded save.
local function loadSave(saveId)
    say("LOAD " .. saveId)
    game.States = {}
    newState().Load("bridge/client-startup-bridge.lua")
    local server = newState()
    local environment = server.Environment
    local core = environment.Mods.BG3InGameHarness
    core.EntityIdentity = server.Load(CORE .. "Server/EntityIdentity.lua")
    core.RuntimeFixture = server.Load(CORE .. "Server/RuntimeFixture.lua")
    core.WorldRestore = server.Load(CORE .. "Server/WorldRestore.lua")
    core.WorldBaseline = server.Load(CORE .. "Server/WorldBaseline.lua")
    local world = World.Create(environment.Ext, environment.Osi, environment.Mods)
    environment.Osi.LoadGame = function(id) game.Next = function() loadSave(id) end end
    local harness = server.Load(CORE .. "Server/TestHarness.lua")
    local registered = {}
    for id in loadFile("scenarios.txt"):gmatch("%S+") do
        local required = {}
        local name, assertions = id:match("^([^=]+)=(.*)$")
        for assertion in assertions:gmatch("[^,]+") do required[#required + 1] = assertion end
        if not registered[name] then
            registered[name] = true
            harness.RegisterScenario({ Id = name, Mode = "runtime", SavePolicy = "never", Run = function(context)
                game.Started = game.Started + 1
                local play = plays[game.Started] or "pass"
                say("RUN " .. name .. " " .. play)
                if play == "exit" then os.exit(1) end
                if play == "loot" then world.Item(("88888888-8888-4888-8888-%012d"):format(game.Started), 1) end
                if play == "wound" then world.Host.Health.Hp = world.Host.Health.Hp - 1 end
                for _, assertion in ipairs(required) do context:Assert(assertion, play ~= "fail", assertion .. " holds") end
                context:Finish()
            end })
        end
    end
    server.SessionLoaded()
end

loadSave(json.Decode(loadFile(ARM_PATH)).saveId)
local deadline = os.time() + 60
local steps = 0
while os.time() < deadline do
    steps = steps + 1
    game.Clock = game.Clock + 50
    for _, state in ipairs(game.States) do
        local due = {}
        for id, timer in pairs(state.Timers) do if timer.At <= game.Clock then due[#due + 1] = id end end
        table.sort(due)
        for _, id in ipairs(due) do
            local timer = state.Timers[id]
            state.Timers[id] = nil
            if timer then timer.Run() end
        end
    end
    if game.Next then
        local enter = game.Next
        game.Next = nil
        enter()
    end
    -- Each sleep starts a process, which is what costs time on a busy machine.
    -- The 120 s in which the bridge repeats the load order have to last more than one second here: its time stamps are
    -- whole seconds, and the runner waits for two of them. A launch right after a full second otherwise never went on.
    if steps % 10 == 0 then os.execute("sleep 0.006") end
end
