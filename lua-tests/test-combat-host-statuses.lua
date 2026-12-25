-- The production FIRST_ATTACK_TURN tracker, loaded alone with plain row copies
-- in the shape CombatTurnClock passes to its actor validators.
local H = '11111111-2222-3333-4444-555555555555'
local CORE = 'mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/'
local HostStatuses = assert(loadfile(CORE .. 'Server/CombatHostStatuses.lua', 't', setmetatable({}, {__index=_G})))()
local cases = 0
local function row(id, handle) return { Id = id, Handle = handle, Owner = H } end
local function first(handle) return row('FIRST_ATTACK_TURN', handle) end
local OTHER, LATER = row('EXAMPLE_FEAT_SPELL', '1026820723630409730'), row('EXAMPLE_FEAT_CHOSEN', '1026820723630409731')
local BASELINE = { OTHER, first('1026820723630407826'), LATER }
local function rows(...) local list = {}; for _, value in ipairs({...}) do list[#list + 1] = value end; return list end
local function ids(list) local out = {}; for _, value in ipairs(list) do out[#out + 1] = value.Id .. ':' .. value.Handle end; return table.concat(out, ',') end
local function tracker()
    cases = cases + 1
    local observed = {}
    local value = HostStatuses.FirstAttack(function(phase, snapshot) observed[#observed + 1] = { Phase = phase, Snapshot = snapshot } end)
    return value, observed
end
local function fails(reason, fn)
    local ok, err = pcall(fn)
    assert(not ok, 'accepted: ' .. reason)
    assert(tostring(err):find(reason, 1, true), reason .. ' expected, got ' .. tostring(err))
end
-- Before the clock's entry the rows stay in both sides, so the caller's
-- comparison remains strict.
do
    local t = tracker()
    for _, phase in ipairs({ 'preparing', 'prepared' }) do
        local current, before = t:Strip(rows(OTHER, first('1026820723630407826'), LATER), BASELINE, phase, 'prepared')
        assert(ids(current) == ids(BASELINE) and ids(before) == ids(BASELINE), 'rows stripped before entry')
    end
    local history = t:History()
    assert(#history == 1 and history[1].Handle == '1026820723630407826' and history[1].Baseline and history[1].Ended == nil)
end
fails('first attack turn changed before combat entry', function()
    tracker():Strip(rows(OTHER, first('1026820723630409793'), LATER), BASELINE, 'preparing', 'prepared')
end)
fails('first attack turn changed before combat entry', function()
    tracker():Strip(rows(OTHER, LATER), BASELINE, 'prepared', 'prepared')
end)
-- A cast replaced the baseline instance during the host's first turn.
do
    local t, observed = tracker()
    t:Strip(rows(OTHER, first('1026820723630407826'), LATER), BASELINE, 'prepared', 'prepared')
    local current, before = t:Strip(rows(OTHER, LATER, first('1026820723630409793')), BASELINE, 'turn', 'casting')
    assert(ids(current) == ids(rows(OTHER, LATER)) and ids(before) == ids(rows(OTHER, LATER)), 'replacement not stripped from both sides')
    -- The instance disappears when the host reaches its second turn.
    current, before = t:Strip(rows(OTHER, LATER), BASELINE, 'turn', 'second-casting')
    assert(ids(current) == ids(before))
    -- The withdrawal report and cleanup keep the state the combat left.
    t:Strip(rows(OTHER, LATER), BASELINE, 'withdrawn', 'withdrawn')
    t:Strip(rows(OTHER), rows(OTHER, BASELINE[2]), 'after-cleanup', 'win-removed')
    local history = t:History()
    assert(#history == 2, 'history size ' .. #history)
    assert(history[1].Handle == '1026820723630407826' and history[1].Ended.ReplacedBy == '1026820723630409793'
        and history[1].Ended.Phase == 'casting' and history[1].Ended.ValidationPhase == 'turn')
    assert(history[2].Handle == '1026820723630409793' and not history[2].Baseline and history[2].Seen.Phase == 'casting'
        and history[2].Ended.ReplacedBy == nil and history[2].Ended.Phase == 'second-casting')
    assert(#observed == 2 and observed[1].Phase == 'first-attack-turn-replaced' and observed[2].Phase == 'first-attack-turn-expired')
    assert(observed[2].Snapshot.Handle == '1026820723630409793' and observed[2].Snapshot.Phase == 'second-casting')
    -- The returned history is a copy.
    history[1].Handle = 'changed'; assert(t:History()[1].Handle == '1026820723630407826')
end
-- An instance may appear inside the combat when the baseline has none.
do
    local t, observed = tracker()
    t:Strip(rows(OTHER), rows(OTHER), 'prepared', 'prepared')
    t:Strip(rows(OTHER, first('7')), rows(OTHER), 'entering', 'entering')
    t:Strip(rows(OTHER, first('7')), rows(OTHER), 'drained', 'withdrawn')
    local history = t:History()
    assert(#history == 1 and history[1].Handle == '7' and history[1].Seen.ValidationPhase == 'entering' and observed[1].Phase == 'first-attack-turn-appeared')
end
-- Each window accepts the clock's own phases and the consumers' report phase.
for _, phase in ipairs({ 'entering', 'turn', 'advancing', 'withdrawing' }) do
    local t = tracker()
    t:Strip(rows(OTHER), BASELINE, phase, 'any')
    assert(t:History()[1].Ended.ValidationPhase == phase)
end
-- A cast added the new instance before the old
-- one left, so one validation held both.
do
    local t, observed = tracker()
    t:Strip(BASELINE, BASELINE, 'prepared', 'prepared')
    local current, before = t:Strip(rows(OTHER, first('1026820723630407826'), first('1026820723630409798'), LATER), BASELINE, 'turn', 'casting')
    assert(ids(current) == ids(rows(OTHER, LATER)) and ids(before) == ids(rows(OTHER, LATER)), 'overlap not stripped from both sides')
    t:Strip(rows(OTHER, first('1026820723630409798'), first('1026820723630407826'), LATER), BASELINE, 'turn', 'casting')
    t:Strip(rows(OTHER, first('1026820723630409798'), LATER), BASELINE, 'turn', 'casting')
    t:Strip(rows(OTHER, first('1026820723630409798'), LATER), BASELINE, 'withdrawn', 'withdrawn')
    local history = t:History()
    assert(#history == 2 and history[1].Ended.ReplacedBy == '1026820723630409798' and history[1].Ended.Phase == 'casting')
    assert(history[2].Overlapped.Phase == 'casting' and history[2].Seen.ValidationPhase == 'turn' and history[2].Ended == nil)
    assert(#observed == 2 and observed[1].Phase == 'first-attack-turn-overlapped' and observed[1].Snapshot.Handle == '1026820723630409798'
        and observed[2].Phase == 'first-attack-turn-replaced' and observed[2].Snapshot.ReplacedBy == '1026820723630409798')
end
-- An overlap may also resolve into the tracked instance or into none.
do
    local t = tracker()
    t:Strip(rows(first('1026820723630407826'), first('9')), BASELINE, 'turn', 'casting')
    t:Strip(rows(first('1026820723630407826')), BASELINE, 'turn', 'casting')
    local history = t:History()
    assert(history[1].Ended == nil and history[2].Ended.ValidationPhase == 'turn' and history[2].Ended.ReplacedBy == nil)
    t = tracker()
    t:Strip(rows(first('1026820723630407826'), first('9')), BASELINE, 'turn', 'casting')
    t:Strip(rows(OTHER), BASELINE, 'advancing', 'advancing')
    history = t:History()
    assert(history[1].Ended.ValidationPhase == 'advancing' and history[2].Ended.ValidationPhase == 'advancing')
end
fails('more than one first attack turn without the tracked instance', function()
    tracker():Strip(rows(OTHER, first('8'), first('9')), BASELINE, 'turn', 'casting')
end)
fails('more than one first attack turn beyond a replacement', function()
    tracker():Strip(rows(first('1026820723630407826'), first('8'), first('9')), BASELINE, 'turn', 'casting')
end)
fails('more than one first attack turn changed during an overlap', function()
    local t = tracker()
    t:Strip(rows(first('1026820723630407826'), first('9')), BASELINE, 'turn', 'casting')
    t:Strip(rows(first('1026820723630407826'), first('10')), BASELINE, 'turn', 'casting')
end)
fails('first attack turn changed during an overlap', function()
    local t = tracker()
    t:Strip(rows(first('1026820723630407826'), first('9')), BASELINE, 'turn', 'casting')
    t:Strip(rows(first('10')), BASELINE, 'turn', 'casting')
end)
fails('more than one first attack turn beyond the replacement overlap', function()
    local t = tracker()
    for _ = 1, 17 do t:Strip(rows(first('1026820723630407826'), first('9')), BASELINE, 'turn', 'casting') end
end)
do
    local t = tracker()
    for _ = 1, 16 do t:Strip(rows(first('1026820723630407826'), first('9')), BASELINE, 'turn', 'casting') end
    t:Strip(rows(first('9')), BASELINE, 'turn', 'casting')
end
fails('more than one first attack turn unresolved at combat exit', function()
    local t = tracker()
    t:Strip(rows(first('1026820723630407826'), first('9')), BASELINE, 'withdrawing', 'withdrawing')
    t:Strip(rows(first('1026820723630407826')), BASELINE, 'withdrawn', 'withdrawn')
end)
fails('more than one first attack turn outside the combat window', function()
    local t = tracker()
    t:Strip(rows(first('1026820723630407826'), first('9')), BASELINE, 'withdrawing', 'withdrawing')
    t:Strip(rows(first('1026820723630407826'), first('9')), BASELINE, 'drained', 'withdrawn')
end)
fails('more than one first attack turn outside the combat window', function()
    tracker():Strip(rows(first('1026820723630407826'), first('9')), BASELINE, 'prepared', 'prepared')
end)
fails('more than one first attack turn', function()
    local t = tracker(); t:Strip(rows(OTHER), BASELINE, 'turn', 'casting')
    t:Strip(rows(first('8'), first('9')), BASELINE, 'withdrawn', 'withdrawn')
end)
fails('duplicate baseline first attack turn', function()
    tracker():Strip(rows(OTHER), rows(first('5'), first('6')), 'turn', 'casting')
end)
fails('first attack turn baseline changed', function()
    local t = tracker(); t:Strip(BASELINE, BASELINE, 'prepared', 'prepared')
    t:Strip(rows(OTHER), rows(OTHER, first('6')), 'turn', 'casting')
end)
fails('first attack turn handle reappeared', function()
    local t = tracker()
    t:Strip(rows(OTHER), BASELINE, 'turn', 'casting')
    t:Strip(rows(OTHER, first('1026820723630407826')), BASELINE, 'turn', 'next-caster')
end)
-- After the clock reports withdrawal and exit no change is admitted.
for _, change in ipairs({ rows(OTHER), rows(OTHER, first('11')) }) do
    for _, phase in ipairs({ 'drained', 'withdrawn', 'after-cleanup' }) do
        fails('first attack turn changed after combat exit', function()
            local t = tracker()
            t:Strip(rows(OTHER, first('10')), BASELINE, 'withdrawing', 'withdrawing')
            t:Strip(change, BASELINE, phase, 'withdrawn')
        end)
    end
end
fails('first attack turn changed after combat exit', function()
    local t = tracker()
    t:Strip(BASELINE, BASELINE, 'prepared', 'prepared')
    t:Strip(rows(OTHER, LATER), BASELINE, 'after-cleanup', 'withdrawn')
end)
fails('validation phase turn out of order', function()
    local t = tracker(); t:Strip(BASELINE, BASELINE, 'withdrawn', 'withdrawn')
    t:Strip(BASELINE, BASELINE, 'turn', 'casting')
end)
fails('validation phase prepared out of order', function()
    local t = tracker(); t:Strip(BASELINE, BASELINE, 'turn', 'casting')
    t:Strip(BASELINE, BASELINE, 'prepared', 'prepared')
end)
fails('unknown validation phase', function() tracker():Strip(BASELINE, BASELINE, 'casting', 'casting') end)
fails('unknown validation phase', function() tracker():Strip(BASELINE, BASELINE, nil, 'casting') end)
-- The history is bounded; churn beyond it fails instead of dropping handles.
do
    local t = tracker()
    for handle = 1, 7 do t:Strip(rows(first(tostring(100 + handle))), BASELINE, 'turn', 'casting') end
    assert(#t:History() == 8)
    fails('first attack turn history exceeds budget', function() t:Strip(rows(first('200')), BASELINE, 'turn', 'casting') end)
end
-- BG3 reapplies the statuses of a renewed passive with new handles.
do
    cases = cases + 1
    local seen = {}
    local names = { 'EXAMPLE_FEAT_CANTRIP', 'EXAMPLE_FEAT_SPELL' }
    local r = HostStatuses.Reapplied(function(phase, value) seen[#seen + 1] = { phase, value } end, names)
    local base = rows(LATER, row(names[1], '100'), row(names[2], '101'))
    local current, before = r:Strip(rows(LATER, row(names[1], '200'), row(names[2], '101')), base, 'turn', 'casting')
    assert(ids(current) == ids(rows(LATER)) and ids(before) == ids(rows(LATER)), 'reapplied rows not stripped')
    r:Strip(rows(LATER, row(names[1], '200'), row(names[2], '101')), base, 'turn', 'casting')
    local history = r:History()
    assert(#history == 1 and history[1].Id == names[1] and history[1].From == '100' and history[1].Handle == '200' and #seen == 1, 'reapply history')
end
-- The new instance arrives before the old one leaves.
do
    cases = cases + 1
    local seen = {}
    local a, b = 'EXAMPLE_FEAT_CANTRIP', 'EXAMPLE_FEAT_SPELL'
    local r = HostStatuses.Reapplied(function(phase, value) seen[#seen + 1] = { phase, value } end, { a, b })
    local base = rows(LATER, row(a, '100'), row(b, '101'))
    for _ = 1, 3 do
        local current, before = r:Strip(rows(LATER, row(a, '100'), row(b, '101'), row(b, '301')), base, 'turn', 'casting')
        assert(ids(current) == ids(rows(LATER)) and ids(before) == ids(rows(LATER)), 'overlap rows not stripped')
    end
    r:Strip(rows(LATER, row(a, '100'), row(b, '301')), base, 'turn', 'casting')
    r:Strip(rows(LATER, row(a, '100'), row(b, '301')), base, 'after-cleanup', 'cleanup')
    local history = r:History()
    assert(#history == 1 and history[1].Id == b and history[1].From == '101' and history[1].Handle == '301' and history[1].Overlap
        and history[1].Resolved.Handle == '301' and #seen == 1 and seen[1][1] == 'host-status-reapply-overlapped', 'overlap history')
end
-- The overlap may also resolve back into the tracked instance.
do
    cases = cases + 1
    local a, b = 'EXAMPLE_FEAT_CANTRIP', 'EXAMPLE_FEAT_SPELL'
    local r = HostStatuses.Reapplied(nil, { a, b })
    local base = rows(row(a, '1'), row(b, '2'))
    r:Strip(rows(row(a, '1'), row(a, '3'), row(b, '2')), base, 'turn', 'x')
    r:Strip(rows(row(a, '1'), row(b, '2')), base, 'turn', 'x')
    assert(r:History()[1].Resolved.Handle == '1', 'overlap resolved into the tracked instance')
end
local function overlapped(r, a, b, count)
    for _ = 1, count do r:Strip(rows(row(a, '1'), row(a, '3'), row(b, '2')), rows(row(a, '1'), row(b, '2')), 'turn', 'x') end
end
for _, case in ipairs({
    { 'appeared or disappeared', function(r, a, b) r:Strip(rows(LATER, row(a, '1')), rows(LATER, row(a, '1'), row(b, '2')), 'turn', 'x') end },
    { 'appeared or disappeared', function(r, a, b) r:Strip(rows(LATER, row(a, '1'), row(b, '2')), rows(LATER, row(a, '1')), 'turn', 'x') end },
    { 'more than one ' .. 'EXAMPLE_FEAT_CANTRIP', function(r, a, b)
        r:Strip(rows(row(a, '1'), row(a, '3'), row(b, '2')), rows(row(a, '1'), row(b, '2')), 'prepared', 'x') end },
    { 'more than one EXAMPLE_FEAT_CANTRIP', function(r, a, b)
        r:Strip(rows(row(a, '1'), row(a, '3'), row(a, '4'), row(b, '2')), rows(row(a, '1'), row(b, '2')), 'turn', 'x') end },
    { 'without the tracked instance', function(r, a, b)
        r:Strip(rows(row(a, '3'), row(a, '4'), row(b, '2')), rows(row(a, '1'), row(b, '2')), 'turn', 'x') end },
    { 'changed during an overlap', function(r, a, b)
        overlapped(r, a, b, 1); r:Strip(rows(row(a, '1'), row(a, '5'), row(b, '2')), rows(row(a, '1'), row(b, '2')), 'turn', 'x') end },
    { 'changed during an overlap', function(r, a, b)
        overlapped(r, a, b, 1); r:Strip(rows(row(a, '5'), row(b, '2')), rows(row(a, '1'), row(b, '2')), 'turn', 'x') end },
    { 'beyond the reapply overlap', function(r, a, b) overlapped(r, a, b, 17) end },
    { 'overlap unresolved at combat exit', function(r, a, b)
        overlapped(r, a, b, 1); r:Strip(rows(row(a, '3'), row(b, '2')), rows(row(a, '1'), row(b, '2')), 'withdrawn', 'x') end },
    { 'more than one EXAMPLE_FEAT_SPELL in the baseline', function(r, a, b)
        r:Strip(rows(row(a, '1'), row(b, '2')), rows(row(a, '1'), row(b, '2'), row(b, '6')), 'turn', 'x') end },
    { 'unknown validation phase', function(r, a, b) r:Strip(rows(row(a, '1'), row(b, '2')), rows(row(a, '1'), row(b, '2')), 'casting', 'x') end },
}) do
    fails(case[1], function()
        cases = cases + 1
        local a, b = 'EXAMPLE_FEAT_CANTRIP', 'EXAMPLE_FEAT_SPELL'
        case[2](HostStatuses.Reapplied(nil, { a, b }), a, b)
    end)
end
print('Combat host status tests passed (' .. cases .. ' cases)')
