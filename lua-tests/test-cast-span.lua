-- Server/CastSpan.lua: a cast is over with its finished event, although its state lives on.
local PATH = "mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/Server/CastSpan.lua"
local now, timers, loaded, created, destroyed = 1000, {}, {}, {}, {}
Ext = {
    Events = { SessionLoaded = { Subscribe = function(_, fn) loaded[#loaded + 1] = fn end } },
    Entity = { OnCreateDeferred = function(name, fn) assert(name == "SpellCastFinishedEvent"); created[#created + 1] = fn end,
        OnDestroy = function(name, fn) assert(name == "SpellCastState"); destroyed[#destroyed + 1] = fn end },
    Timer = { MonotonicTime = function() return now end, WaitFor = function(ms, fn) timers[#timers + 1] = { At = now + ms, Fn = fn } end }
}
local function pass(ms)
    now = now + ms
    for index = #timers, 1, -1 do if timers[index].At <= now then table.remove(timers, index).Fn() end end
end
-- SE hands out a new proxy of the same entity each time.
local function cast(id) return setmetatable({}, { __tostring = function() return "Entity (" .. id .. ")" end }) end

local Span = dofile(PATH)
assert(#loaded == 0 and not pcall(Span.Over, cast(1)), "loading listens to nothing, and a forgotten Install is an error")
Span.Install(); Span.Install()
assert(#loaded == 1 and #created == 0, "one subscription, and none before the session")
loaded[1]()
assert(not Span.Over(cast(1)))
created[1](cast(1))
assert(Span.Over(cast(1)) and not Span.Over(cast(2)) and not Span.Over(cast(1), Span.TAIL_MS))
pass(1000); created[1](cast(1)); pass(500)
assert(Span.Over(cast(1), Span.TAIL_MS), "a second event moved the end")
destroyed[1](cast(1)); pass(1400); assert(Span.Over(cast(1)), "forgotten while somebody may still follow it")
pass(100); assert(not Span.Over(cast(1)), "the row of a cast that is gone stays for ever")
print("Cast span tests passed")
