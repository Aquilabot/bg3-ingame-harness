-- What a runtime scenario lends to the host, and how the host gets back what it had. A loan is
-- everything a fixture adds to it: boosts (maximum hit points, spell slots and other pools),
-- passives, spells, and the statuses that BG3 or a rules mod add because of them. It is one loan per
-- scenario, opened before the first of them: RuntimeFixture opens it by itself in Boost and
-- PrepareActor, and a scenario that lends with an Osi call of its own asks for it first with
-- fixture:LendHost().
--
-- CombatTurnClock is the only reader. It takes its baseline once the loan is Still, because BG3
-- publishes what was lent some ticks after the call: one baseline lacked a slot that
-- the next reading had. After the cleanup Return tells what is still owed, and gives the
-- validator of the scenario a baseline without the loan, so no scenario takes its own loan out.
-- WoundedStatus and MarkPattern are yours to set. The first is the status that a rules mod puts on a
-- character below half of its hit points, if yours has one. The second is a Lua pattern for the ids of
-- statuses that hold nothing and only note that a passive of yours was created, such as
-- "^MYMOD_%u+_INIT$": BG3 creates the passives of a character again when a status brings one of its
-- own, so such a mark comes back in the middle of a fight. It is no loan and no change of the host.
local Loans = { WoundedStatus = nil, MarkPattern = nil }
local Pools = Mods.BG3InGameHarness.HostPools
-- The boosts of a loan are published 300 to 500 ms after the call. A passive also makes BG3
-- publish statuses again, and the outgoing ones leave later.
local BOOST_MS, PASSIVE_MS = 600, 1500
function Loans.IsMark(id) return Loans.MarkPattern ~= nil and id:match(Loans.MarkPattern) ~= nil end
local function unmarked(rows)
    local result = {}; for _, row in ipairs(rows) do if not Loans.IsMark(row.Id) then result[#result + 1] = row end end
    return result
end
local function copy(value)
    if type(value) ~= 'table' then return value end
    local result = {}; for key, item in pairs(value) do result[key] = copy(item) end; return result
end
local function ids(rows)
    local result = {}; for _, row in ipairs(rows) do result[row.Id] = true end; return result
end
-- Health, Resources and Statuses of an actor, in the shape of a CombatTurnClock snapshot.
local function read(actor)
    local entity = Ext.Entity.Get(actor)
    local health, statuses = entity.Health, {}
    for _, row in pairs(entity.ServerCharacter.StatusManager.Statuses) do
        statuses[#statuses + 1] = { Id = row.StatusId, Handle = tostring(row.StatusHandle) }
    end
    return { Health = { health.Hp, health.MaxHp, health.TemporaryHp, health.MaxTemporaryHp },
        Resources = Pools.Read(actor), Statuses = statuses }
end
-- One text that changes when anything that a loan can change does.
local function signature(state)
    local parts = {}
    for _, row in ipairs(state.Statuses) do parts[#parts + 1] = row.Id .. '|' .. row.Handle end
    for id, rows in pairs(state.Resources) do
        for _, row in ipairs(rows) do parts[#parts + 1] = ('%s|%s|%s|%s'):format(id, row.Level, row.Amount, row.MaxAmount) end
    end
    table.sort(parts)
    return table.concat(state.Health, '/') .. ';' .. table.concat(parts, ';')
end
-- Whether two readings of one pool differ in what it can hold. What was spent or refilled between
-- them is no loan.
local function reshaped(id, a, b)
    local function capacity(rows)
        local result = {}
        for index, row in ipairs(rows or {}) do result[index] = { Level = row.Level, Amount = 0, MaxAmount = row.MaxAmount } end
        return { [id] = result }
    end
    return Pools.Drift(capacity(a), capacity(b)) ~= nil
end
-- Open(actor, state) remembers what the host has now. `state` is a snapshot of the clock that was
-- just read, for a scenario that has lent nothing yet.
function Loans.Open(actor, state)
    local had = copy(state or read(actor))
    local owned, loan = ids(had.Statuses), {}
    local maximum, quiet, untold, last, since = false, BOOST_MS, false, nil, nil
    -- The fixture says what it lends, just before it does.
    function loan:Lent(what)
        untold = true
        if what.Passives then quiet = PASSIVE_MS end
        if what.Boosts and what.Boosts:find('IncreaseMaxHP', 1, true) then maximum = true end
    end
    -- Whether everything lent has been published: nothing of the host changed for a while.
    function loan:Still()
        local now, current = Ext.Timer.MonotonicTime(), signature(read(actor))
        if current ~= last then last, since = current, now end
        return now - since >= quiet
    end
    -- Return(current, before) compares two snapshots of the clock after the cleanup: the host now
    -- and the baseline, which holds the loan. It gives both back without what was lent, and a
    -- third value while something is still owed, in words. It pays the hit points itself, and only
    -- once the lent maximum has left: at 14 of 114 the host would be wounded.
    function loan:Return(current, before)
        current, before = copy(current), copy(before)
        current.Statuses, before.Statuses = unmarked(current.Statuses), unmarked(before.Statuses)
        local owed
        local function owe(text) owed = owed or text end
        if maximum or before.Health[1] ~= had.Health[1] or before.Health[2] ~= had.Health[2] then
            if current.Health[2] ~= had.Health[2] then
                owe(('lent maximum hit points not returned: %s, was %s'):format(current.Health[2], had.Health[2]))
            elseif current.Health[1] ~= had.Health[1] then
                Osi.SetHitpoints(actor, had.Health[1], 'Guaranteed')
                owe(('hit points not returned: %s, was %s'):format(current.Health[1], had.Health[1]))
            end
            before.Health = copy(had.Health)
        end
        -- The fall of a loan is no wound of the host: 14 of 114 put the status on a host that had 14 of
        -- 14 again a moment later, and only a heal would have taken it away.
        local wounded = Loans.WoundedStatus
        if wounded and not owned[wounded] and ids(current.Statuses)[wounded] and not owed
            and current.Health[1] * 2 >= current.Health[2] then
            Osi.RemoveStatus(actor, wounded)
            owe(wounded .. ' left on a host that is not wounded')
        end
        local pools = {}
        for _, map in ipairs({ current.Resources, before.Resources, had.Resources }) do
            for id in pairs(map) do pools[id] = true end
        end
        local names = {}; for id in pairs(pools) do names[#names + 1] = id end; table.sort(names)
        for _, id in ipairs(names) do
            local lent = reshaped(id, before.Resources[id], had.Resources[id])
            if lent then before.Resources[id] = copy(had.Resources[id]) end
            local drift = Pools.Drift({ [id] = current.Resources[id] }, { [id] = before.Resources[id] })
            if drift == nil then current.Resources[id] = copy(before.Resources[id])
            elseif lent then owe('lent pool not returned: ' .. drift) end
        end
        -- A status that the baseline had and the host had not came with the loan and leaves with
        -- it. One that the loan replaced may be back or not: its own time may be over.
        local now, base, kept = ids(current.Statuses), ids(before.Statuses), {}
        for _, row in ipairs(before.Statuses) do
            if owned[row.Id] then kept[#kept + 1] = row
            elseif now[row.Id] then owe('lent status not returned: ' .. row.Id) end
        end
        before.Statuses = kept; kept = {}
        for _, row in ipairs(current.Statuses) do
            if base[row.Id] or not owned[row.Id] then kept[#kept + 1] = row end
        end
        current.Statuses = kept
        if not owed and untold then
            untold = false
            pcall(function()
                Ext.Utils.Print('[BG3 In-Game Harness host loan] ' .. Ext.Json.Stringify({ Actor = actor, Returned = read(actor), Had = had }))
            end)
        end
        return current, before, owed
    end
    return loan
end
return Loans
