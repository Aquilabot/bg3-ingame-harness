-- lua-tests/fixtures/status-law.lua: which of several applications of a status acts.
local Law = dofile('lua-tests/fixtures/status-law.lua')
local checks = 0
local function eq(actual, expected, label)
    checks = checks + 1
    if actual ~= expected then error(label .. ': expected ' .. tostring(expected) .. ', got ' .. tostring(actual), 2) end
end
local STATS = {
    Free = {}, Cleared = { StackId = '', StackType = '' }, Own = { StackId = 'Own' }, Twin = { StackId = 'Own' },
    Adds = { StackType = 'Additive' }, Over = { StackId = 'Over', StackType = 'Overwrite' }, Once = { StackType = 'Ignore' },
    High = { StackId = 'Own', StackPriority = '10' }, Off = { StackType = 'Deactivate' },
}
local clock, law
local function world() clock = 0; law = Law.New({ Now = function() return clock end, Field = function(id, name) return STATS[id][name] end }) end
-- How many of the applications of one tick act.
local function count(...)
    local total = 0
    for _, ask in ipairs({ ... }) do if law:Acts('goblin', ask[1], ask[2], ask[3]) then total = total + 1 end end
    return total
end
for _, sources in ipairs({ { 'ally', 'ally' }, { 'ally', 'other' } }) do
    for _, seconds in ipairs({ 0, 6, -1 }) do
        local label = seconds .. ' s, ' .. sources[2]
        world(); eq(count({ 'Free', seconds, sources[1] }, { 'Free', seconds, sources[2] }, { 'Free', seconds, sources[2] }), 3, 'rows of their own, ' .. label)
        world(); eq(count({ 'Cleared', seconds, sources[1] }, { 'Cleared', seconds, sources[2] }), 2, 'cleared fields, ' .. label)
        world(); eq(count({ 'Own', seconds, sources[1] }, { 'Own', seconds, sources[2] }), 1, 'one StackId, ' .. label)
        world(); eq(count({ 'Own', seconds, sources[1] }, { 'Twin', seconds, sources[2] }), 1, 'two statuses with one StackId, ' .. label)
        world(); eq(count({ 'Adds', seconds, sources[1] }, { 'Adds', seconds, sources[2] }), 1, 'Additive, ' .. label)
        world(); eq(count({ 'Over', seconds, sources[1] }, { 'Over', seconds, sources[2] }), 1, 'Overwrite, ' .. label)
        world(); eq(count({ 'Once', seconds, sources[1] }, { 'Once', seconds, sources[2] }), 1, 'Ignore, ' .. label)
    end
end
-- Another tick: a StackId lets the next one in, and Additive swallows it as long as the first lives.
world(); eq(count({ 'Own', 0, 'ally' }), 1, 'first'); clock = 100; eq(count({ 'Own', 0, 'ally' }), 1, 'a StackId, 100 ms later')
world(); count({ 'Adds', 0, 'ally' }); clock = 100; eq(count({ 'Adds', 0, 'ally' }), 0, 'Additive, 100 ms later')
clock = 600; eq(count({ 'Adds', 0, 'ally' }), 1, 'Additive, once the row is gone')
world(); count({ 'Adds', 6, 'ally' }, { 'Adds', 6, 'ally' }); clock = 11000; eq(count({ 'Adds', 6, 'ally' }), 0, 'Additive, in the time that it added')
world(); count({ 'Over', 6, 'ally' }); clock = 100
local acts, _, ended = law:Acts('goblin', 'Over', 6, 'other'); eq(acts, true, 'Overwrite later'); eq(ended[1].Source, 'ally', 'the row that Overwrite ends')
-- Priority and time left.
world(); count({ 'High', 6, 'ally' }); clock = 100; eq(count({ 'Own', 600, 'ally' }), 0, 'under a higher priority')
world(); count({ 'Own', 600, 'ally' }); clock = 100; eq(count({ 'High', 6, 'ally' }), 1, 'over a lower priority')
world(); count({ 'Own', 60, 'ally' }); clock = 100; eq(count({ 'Twin', 6, 'ally' }), 0, 'shorter than the row that is there')
eq(count({ 'Twin', 60, 'ally' }), 1, 'longer than the row that is there')
world(); count({ 'Own', -1, 'ally' }); clock = 100; eq(count({ 'Twin', -1, 'ally' }), 1, 'permanent over permanent')
world(); count({ 'Own', 60, 'ally' }); clock = 100; eq(count({ 'Twin', -1, 'ally' }), 0, 'without end next to one that ends')
world(); count({ 'Own', -1, 'ally' }); clock = 100; eq(count({ 'Twin', 6, 'ally' }), 1, 'in the place of one without end')
world(); law:Acts('goblin', 'Own', 6, 'ally'); acts, _, ended = law:Acts('goblin', 'Twin', 60, 'ally')
eq(acts and ended[1].Status, 'Own', 'a longer one of the same tick')
world(); count({ 'Off', 6, 'ally' }); clock = 100; eq(count({ 'Off', 6, 'ally' }), 0, 'Deactivate'); eq(count({ 'Off', 6, 'ally' }), 1, 'after Deactivate')
world(); count({ 'Once', -1, 'ally' }); law:Removed('goblin', 'Once'); eq(count({ 'Once', 0, 'ally' }), 1, 'after a removal')
world(); count({ 'Own', 0, 'ally' }); eq(law:Acts('ogre', 'Own', 0, 'ally'), true, 'another creature')
-- What Osiris hears of the second application of one tick.
for id, heard in pairs({ Free = true, Own = true, Over = true, Adds = false, Once = false, Off = false }) do
    world(); law:Acts('goblin', id, 0, 'ally'); local _, told = law:Acts('goblin', id, 0, 'ally'); eq(told, heard, 'StatusApplied of ' .. id)
end
print('Status law: ' .. checks .. ' checks passed')
