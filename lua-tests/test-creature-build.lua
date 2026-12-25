-- The end of a creature that may have just appeared (Server/CreatureBuild.lua), over
-- the engine of lua-tests/fixtures/creature-build.lua: a character that leaves before its stats arrive
-- closes BG3. The cleanup of a scenario has its own cases in lua-tests/test-bg3-harness-runtime.lua.
local CreatureBuild = dofile('lua-tests/fixtures/creature-build.lua')
local cases = 0
local function case(name, run)
    local ok, failure = pcall(run)
    if not ok then error(name .. ': ' .. tostring(failure), 0) end
    cases = cases + 1
end
local function eq(actual, wanted, text) assert(actual == wanted, text .. ': ' .. tostring(actual) .. ', not ' .. tostring(wanted)) end

case('the engine closes only for a creature between its first tick and its stats', function()
    for _, row in ipairs({ { 0, false }, { 1, true }, { 89, true }, { 90, false }, { 5000, false } }) do
        local engine = CreatureBuild.Engine(); engine.Create('npc'); engine.Advance(row[1])
        eq(not pcall(engine.Remove, 'npc'), row[2], row[1] .. ' ms'); eq(engine.Closed ~= nil, row[2], row[1] .. ' ms')
    end
end)
case('a creature is deleted at any age without harm', function()
    for _, buildMs in ipairs({ 16, 90, 400, 2000 }) do
        for _, age in ipairs({ 0, 1, 16, 89, 90, 300, 3000 }) do
            local engine = CreatureBuild.Engine(buildMs); engine.Create('npc'); engine.Advance(age)
            local built, before = engine.Built('npc'), engine.Now
            engine.Build.Delete('npc')
            eq(engine.Creatures.npc == nil, built, 'a built creature leaves at once and no other')
            engine.Advance(4000)
            eq(#engine.Deleted, 1, 'deleted once, at ' .. age .. ' of ' .. buildMs)
            assert(engine.Closed == nil and engine.Now - before <= 4000)
        end
    end
end)
case('the stats have to stay half a second, and a creature without any is not waited for beyond the limit', function()
    local engine = CreatureBuild.Engine(250); engine.Create('npc')
    local at
    engine.Build.After('npc', function() at = engine.Now end); engine.Advance(4000)
    eq(at, 800, 'the poll that saw the stats and half a second')
    engine = CreatureBuild.Engine(); engine.Create('npc'); engine.Creatures.npc.Never = true
    engine.Build.After('npc', function() at = engine.Now end); engine.Advance(4000)
    eq(at, 3000, 'the limit')
end)
case('a creature that is gone needs no end', function()
    local engine = CreatureBuild.Engine(); engine.Create('npc'); engine.Build.Delete('npc')
    engine.Creatures.npc = nil; engine.Advance(4000)
    eq(#engine.Deleted, 0, 'deleted'); engine.Build.Delete('nobody'); eq(#engine.Deleted, 0, 'never there')
end)

print('Creature build: ' .. cases .. ' cases passed')
