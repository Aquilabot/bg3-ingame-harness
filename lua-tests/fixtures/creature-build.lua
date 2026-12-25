-- The real Server/CreatureBuild.lua, for a double that loads one of its consumers, and the engine
-- behaviour that it exists for.
--   CreatureBuild(env)      the module, with `env` as its globals when the runtime has its own;
--   CreatureBuild.Engine()  a clock and creatures that BG3 builds over several ticks.
local PATH = 'mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/Server/CreatureBuild.lua'
local CreatureBuild = setmetatable({}, { __call = function(_, env) return assert(loadfile(PATH, 't', env or _G))() end })

-- A creature that appears reads hit points -1 of -1 and Constitution 0 until its stats arrive, 76 to
-- 99 ms later as measured and later than that after a load. One that is deleted in the tick of its
-- creation leaves without harm and so does a built one; between the two, BG3 closes itself.
function CreatureBuild.Engine(buildMs)
    local engine = { Now = 0, Creatures = {}, Deleted = {}, BuildMs = buildMs or 90 }
    local timers = {}
    function engine.Create(id) engine.Creatures[id] = { Born = engine.Now } end
    function engine.Built(id)
        local creature = engine.Creatures[id]
        return creature ~= nil and not creature.Never and engine.Now - creature.Born >= engine.BuildMs
    end
    function engine.Remove(id)
        local creature = engine.Creatures[id]
        if creature == nil then return end
        if engine.Now > creature.Born and not engine.Built(id) and not creature.Never then
            engine.Closed = string.format('BG3 closed itself: %s deleted %d ms after it appeared', id, engine.Now - creature.Born)
            error(engine.Closed)
        end
        engine.Creatures[id], engine.Deleted[#engine.Deleted + 1] = nil, id
    end
    engine.Osi = {
        Exists = function(id) return engine.Creatures[id] and 1 or 0 end,
        GetAbility = function(id) return engine.Built(id) and 10 or 0 end,
        RequestDeleteTemporary = engine.Remove,
    }
    function engine.Entity(id)
        if engine.Creatures[id] == nil then return nil end
        local hp = engine.Built(id) and 22 or -1
        return { Health = { Hp = hp, MaxHp = hp } }
    end
    function engine.Later(ms, fn) timers[#timers + 1] = { At = engine.Now + ms, Fn = fn } end
    engine.Timer = { MonotonicTime = function() return engine.Now end, WaitFor = engine.Later }
    engine.Build = CreatureBuild({ Osi = engine.Osi, Ext = { Entity = { Get = engine.Entity }, Timer = engine.Timer },
        pcall = pcall, math = math })
    function engine.Advance(ms)
        local stop = engine.Now + ms
        while true do
            local first
            for index, row in ipairs(timers) do if row.At <= stop and (first == nil or row.At < timers[first].At) then first = index end end
            if first == nil then break end
            local row = table.remove(timers, first)
            engine.Now = math.max(engine.Now, row.At); row.Fn()
        end
        engine.Now = stop
    end
    return engine
end

return CreatureBuild
