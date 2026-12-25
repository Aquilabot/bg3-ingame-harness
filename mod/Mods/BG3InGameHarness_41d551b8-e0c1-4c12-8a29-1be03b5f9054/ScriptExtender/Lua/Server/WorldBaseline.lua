-- The world as the fixture save left it, and whether a finished scenario left it like that.
-- A session with --reuse-world runs the next scenario in the same world only while every
-- fact read here is equal to the one read before the first scenario of the load. The
-- comparison is always with that first reading, so small differences never add up.
--
-- A difference that WorldRestore.lua can undo exactly is undone first, and the comparison with
-- that first reading then decides again.
--
-- A fact is a label with a scalar, a position or a map from a name to a scalar. A list, such
-- as the statuses of an actor, is the map of its names to how often each one appears. A fact
-- that cannot be read refuses the reuse: the runner then reloads, which is always correct.
local Baseline = {
    POLL_MS = 500,
    -- Equal readings in a row: one second without a difference lets late engine events of the
    -- finished scenario, such as a status that expires or an item that drops, show up.
    EQUAL = 3,
    -- A world that differs may still be settling. After this it is refused.
    SETTLE_MS = 5000,
    -- No restore starts later than this after the question. The runner waits 30 s for the answer.
    RESTORE_MS = 12000,
    -- The first reading after a load must repeat itself within this time.
    CAPTURE_MS = 5000,
    POSITION_METRES = 0.5,
    -- Statuses of the characters of the level are compared around the host only.
    NEAR_METRES = 30,
    -- One point for every tile of the navigation grid, which is 0.5 m wide.
    SURFACE_METRES = 18, SURFACE_STEP = 0.5,
    DIFFERENCES = 4, TEXT = 900,
    -- The answer of the harness holds 1000 characters.
    REASON = 260, LONGEST = 1000,
}

Baseline.MOD_VARIABLES = {}

-- What mods save. The PersistentVars of every loaded mod table are read without being named. Script
-- Extender has no list of the mod variables, so a mod that registers any names them here from its
-- server bootstrap; a variable that nobody named is not compared.
function Baseline.TrackModVariables(moduleUuid, names)
    if type(moduleUuid) ~= 'string' or not moduleUuid:lower():match('^%x+%-%x+%-%x+%-%x+%-%x+$')
        or type(names) ~= 'table' or #names == 0 then
        error('Tracked mod variables need the UUID of their module and a list of names', 2)
    end
    moduleUuid = moduleUuid:lower()
    local tracked = Baseline.MOD_VARIABLES[moduleUuid] or {}
    for _, name in ipairs(names) do
        if type(name) ~= 'string' or name == '' then error('The name of a mod variable must be a string', 2) end
        tracked[#tracked + 1] = name
    end
    Baseline.MOD_VARIABLES[moduleUuid] = tracked
end

local UUID = '%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x'
local function identity() return Mods.BG3InGameHarness.EntityIdentity end
local function restore() return Mods.BG3InGameHarness.WorldRestore end
local function need(value, label)
    if value == nil then error(label .. ' is not readable', 0) end
    return value
end
local function number(value, label) return string.format('%.2f', need(tonumber(value), label)) end
local function add(counts, name) counts[name] = (counts[name] or 0) + 1 end
local function entities(component)
    return need(Ext.Entity.GetAllEntitiesWithComponent(component), component)
end

local function position(actor)
    local x, y, z = Osi.GetPosition(actor)
    return { need(tonumber(x), 'position'), need(tonumber(y), 'position'), need(tonumber(z), 'position') }
end
local function distance(a, b)
    return math.sqrt((a[1] - b[1]) ^ 2 + (a[2] - b[2]) ^ 2 + (a[3] - b[3]) ^ 2)
end

local function partyMembers()
    local members, seen = {}, {}
    local function insert(value)
        local actor = identity().Canonical(value)
        if actor ~= nil and not seen[actor] then seen[actor] = true; members[#members + 1] = actor end
    end
    insert(need(Osi.GetHostCharacter(), 'host'))
    for _, database in ipairs({ 'DB_PartyMembers', 'DB_Players' }) do
        for _, row in pairs(need(Osi[database]:Get(nil), database)) do insert(row[1]) end
    end
    table.sort(members)
    return members
end

local function statuses(entity)
    local counts = {}
    for _, id in pairs(need(entity.StatusContainer, 'statuses').Statuses) do add(counts, tostring(id)) end
    return counts
end
local function passives(entity)
    local counts = {}
    for _, handle in pairs(need(entity.PassiveContainer, 'passives').Passives) do
        local passive = need(handle.Passive, 'passive')
        -- PassiveComponent.Disabled of Script Extender is inverted: true while the passive is enabled.
        add(counts, tostring(passive.PassiveId) .. (passive.ToggledOn == true and ' on' or '')
            .. (passive.Disabled == false and ' disabled' or ''))
    end
    return counts
end
local function boosts(entity)
    local counts = {}
    for _, entry in pairs(need(entity.BoostsContainer, 'boosts').Boosts) do
        for _, handle in pairs(entry.Boosts) do
            local info = handle.BoostInfo
            local params = info and info.Params
            add(counts, tostring(entry.Type) .. (params and '(' .. tostring(params.Params) .. ','
                .. tostring(params.Params2) .. ')' or ''))
        end
    end
    return counts
end
local function spells(rows, id)
    local counts = {}
    for _, row in pairs(rows) do add(counts, tostring(id(row))) end
    return counts
end
local function resources(entity)
    local amounts = {}
    for resource, rows in pairs(need(entity.ActionResources, 'action resources').Resources) do
        for index, row in pairs(rows) do
            amounts[tostring(resource) .. ' ' .. tostring(index) .. ' level ' .. tostring(row.Level)] =
                number(row.Amount, 'resource') .. '/' .. number(row.MaxAmount, 'resource')
        end
    end
    return amounts
end
-- Every stack the actor carries, with the inventory it is in, which tells worn from carried.
local function inventory(actor)
    local stacks, seen = {}, {}
    local function visit(entity, depth)
        for index, handle in pairs(entity.InventoryOwner and entity.InventoryOwner.Inventories or {}) do
            local bag = Ext.Entity.Get(handle)
            for _, slot in pairs(bag and bag.InventoryContainer and bag.InventoryContainer.Items or {}) do
                local id = identity().Canonical(slot.Item)
                if id ~= nil and not seen[id] then
                    seen[id] = true
                    stacks[id] = 'inventory ' .. depth .. '.' .. tostring(index) .. ' x' .. tostring((Osi.GetStackAmount(id)))
                    local item = Ext.Entity.Get(id)
                    if item ~= nil and depth < 4 then visit(item, depth + 1) end
                end
            end
        end
    end
    visit(need(Ext.Entity.Get(actor), 'entity'), 1)
    return stacks
end
local function list(values)
    local result = {}
    for index = 1, #need(values, 'list') do result[tostring(index)] = tostring(values[index]) end
    return result
end

local function memberFacts(actor, facts)
    local entity = need(Ext.Entity.Get(actor), 'entity')
    local function fact(label, read)
        local ok, value = pcall(read)
        if not ok then error(actor .. ' ' .. label .. ': ' .. tostring(value), 0) end
        facts[#facts + 1] = { Label = actor .. ' ' .. label, Value = value }
    end
    fact('position', function() return { Position = position(actor) } end)
    fact('health', function()
        local health = need(entity.Health, 'health')
        return { hp = number(health.Hp, 'hp'), maxHp = number(health.MaxHp, 'maximum hp'),
            temporaryHp = number(health.TemporaryHp or 0, 'temporary hp'),
            maxTemporaryHp = number(health.MaxTemporaryHp or 0, 'maximum temporary hp') }
    end)
    fact('turn', function()
        return { combat = tostring((Osi.IsInCombat(actor))), forceTurnBased = tostring((Osi.IsInForceTurnBasedMode(actor))),
            zone = tostring(entity.IsInFTB ~= nil) }
    end)
    fact('statuses', function() return statuses(entity) end)
    fact('passives', function() return passives(entity) end)
    fact('boosts', function() return boosts(entity) end)
    fact('spells', function()
        return spells(need(entity.SpellBook, 'spell book').Spells, function(row) return row.Id.Prototype end)
    end)
    fact('prepared spells', function()
        local component = entity.SpellBookPrepares
        return spells(component and component.PreparedSpells or {}, function(row) return row.OriginatorPrototype end)
    end)
    fact('spell cooldowns', function()
        local component = entity.SpellBookCooldowns
        return spells(component and component.Cooldowns or {}, function(row) return row.SpellId.Prototype end)
    end)
    fact('action resources', function() return resources(entity) end)
    fact('concentration', function()
        local component = entity.Concentration
        return component and tostring(component.SpellId.Prototype) or ''
    end)
    fact('inventory', function() return inventory(actor) end)
    fact('gold', function() return tostring((Osi.GetGoldInMagicPockets(actor))) end)
    fact('level', function()
        return { level = tostring(need(entity.EocLevel, 'level').Level),
            experience = tostring(entity.Experience and entity.Experience.TotalExperience) }
    end)
    fact('abilities', function() return list(need(entity.Stats, 'abilities').Abilities) end)
    fact('defences', function()
        local component = need(entity.Resistances, 'resistances')
        local result = list(component.Resistances)
        result.armorClass = tostring(component.AC)
        return result
    end)
    fact('allegiance', function()
        return { faction = tostring((Osi.GetFaction(actor))), canFight = tostring((Osi.CanFight(actor))),
            canJoinCombat = tostring((Osi.CanJoinCombat(actor))), controlled = tostring((Osi.IsControlled(actor))) }
    end)
    fact('interrupt preferences', function()
        local component, result = entity.InterruptPreferences, {}
        for id, value in pairs(component and component.Preferences or {}) do result[tostring(id)] = tostring(value) end
        return result
    end)
end

-- A row is an entry whose key is an id or a place in a list. A row that names actors or items
-- which no longer exist, and nothing that still does, cannot act again and is left out. That
-- is judged row by row: a row that names something alive counts whole, whatever else it or its
-- neighbours name, and so does every entry under a field name.
local function eachId(value, visit)
    if type(value) == 'table' then
        for key, entry in pairs(value) do eachId(key, visit); eachId(entry, visit) end
    elseif type(value) == 'string' then
        for id in value:lower():gmatch(UUID) do visit(id) end
    end
end
-- Whether `value` names any id, and whether one of them is alive.
local function names(value, alive)
    local any, living = false, false
    eachId(value, function(id) any = true; living = living or alive(id) end)
    return any, living
end
-- Whether a scalar, or a field of a record, names an id.
local function namesOne(value)
    if type(value) ~= 'table' then return (names(value, function() return false end)) end
    for _, entry in pairs(value) do
        if type(entry) ~= 'table' and namesOne(entry) then return true end
    end
    return false
end
local function flatten(value, path, alive, result, whole)
    if type(value) ~= 'table' then result[path] = tostring(value); return end
    for key, entry in pairs(value) do
        local named, living = names(key, alive)
        local row = not whole and (named or tonumber(key) ~= nil and namesOne(entry))
        if row and not living then living = select(2, names(entry, alive)) end
        if not row or living then
            flatten(entry, path .. '.' .. tostring(key), alive, result, whole or row)
        end
    end
end
-- `known` holds the ids that were alive in the first reading: a row about one of them always counts.
local function savedState(known)
    local result, exists = {}, {}
    -- A query that fails is an error, which refuses the reuse.
    local function alive(id)
        if exists[id] == nil then exists[id] = known[id] == true or Osi.Exists(id) == 1 end
        return exists[id]
    end
    for name, mod in pairs(Mods) do
        if type(mod) == 'table' then flatten(mod.PersistentVars or {}, name, alive, result) end
    end
    for module, names in pairs(Baseline.MOD_VARIABLES) do
        if Ext.Mod.IsModLoaded(module) then
            -- Script Extender gives this proxy no equality, so even `== nil` raises on it.
            local variables = Ext.Vars.GetModVariables(module)
            if not variables then error('mod variables are not readable', 0) end
            for _, name in ipairs(names) do flatten(variables[name] or {}, name, alive, result) end
        end
    end
    return result, alive
end
local function livingIds(state, alive)
    local known = {}
    for path, value in pairs(state) do
        eachId(path .. ' ' .. value, function(id) if alive(id) then known[id] = true end end)
    end
    return known
end

local function describe(handle)
    local ok, text = pcall(function()
        local id = identity().Canonical(handle)
        return id and id .. ' ' .. tostring(Osi.GetTemplate(id)) .. ' exists=' .. tostring(Osi.Exists(id))
    end)
    return ok and text or tostring(handle)
end
local function handles(component, names)
    local result = {}
    for _, entity in pairs(entities(component)) do
        local key = tostring(entity)
        result[key] = true
        names[key] = entity
    end
    return result
end

-- The cells around `centre`, and one point of each. A point without a tile repeats the cell read
-- before it, so a cell takes its first point, and the cell that opens the scan, which may be such
-- a repetition of the previous scan, takes none until another one was read.
local function surfaces(centre)
    local cells, points, opening, moved = {}, {}, nil, false
    local reach, step = Baseline.SURFACE_METRES, Baseline.SURFACE_STEP
    for column = -math.floor(reach / step), math.floor(reach / step) do
        for row = -math.floor(reach / step), math.floor(reach / step) do
            local dx, dz = column * step, row * step
            if dx * dx + dz * dz <= reach * reach then
                -- A shared row that keeps the previous tile when a point has none: that repeats a
                -- cell already read. Each field is read before the next call.
                local point = { centre[1] + dx, centre[2], centre[3] + dz }
                local tile = Ext.Level.GetTileDebugInfo(point)
                local key = restore().Cell(tile)
                if key ~= nil then
                    cells[key] = tostring(tile.GroundSurface) .. '/' .. tostring(tile.CloudSurface)
                    opening = opening or key
                    moved = moved or key ~= opening
                    if moved and points[key] == nil then points[key] = point end
                end
            end
        end
    end
    return cells, points
end

-- The three groups of facts, cheapest first. A comparison stops at the first group that
-- differs. `frame` is nil for the first reading, which chooses the actors, the centre and
-- the ids that every later one looks at.
local GROUPS = {
    function(facts, frame, own)
        local members = partyMembers()
        own.Members = frame and frame.Members or members
        local present, names = {}, {}
        for _, actor in ipairs(members) do present[actor], names[actor] = true, actor end
        facts[#facts + 1] = { Label = 'party', Value = present, Names = names }
        facts[#facts + 1] = { Label = 'host', Value = tostring(identity().Canonical(Osi.GetHostCharacter())) }
        for _, actor in ipairs(own.Members) do
            if not present[actor] then return end
            memberFacts(actor, facts)
        end
    end,
    function(facts, frame, own)
        local host = Osi.GetHostCharacter()
        own.Centre = frame and frame.Centre or position(host)
        facts[#facts + 1] = { Label = 'region', Value = tostring(need(Osi.GetRegion(host), 'region')) }
        local days = {}
        for _, entity in pairs(entities('CalendarDaysPassed')) do add(days, tostring(entity.CalendarDaysPassed.Days)) end
        facts[#facts + 1] = { Label = 'days', Value = days }
        for _, row in ipairs({ { 'casts', 'SpellCastState' }, { 'combats', 'CombatState' },
            { 'turn based zones', 'FTBZone' }, { 'items', 'ServerItem' } }) do
            local names = {}
            facts[#facts + 1] = { Label = row[1], Value = handles(row[2], names), Names = names }
        end
        local characters, names, near, nearStatuses = {}, {}, {}, {}
        for _, entity in pairs(entities('ServerCharacter')) do
            local key, health = tostring(entity), entity.Health
            characters[key] = health and number(health.Hp, 'hp') .. '+' .. number(health.TemporaryHp or 0, 'temporary hp') or 'no health'
            names[key] = entity
            local transform = entity.Transform
            local at = transform and transform.Transform.Translate
            local chosen
            if frame then chosen = frame.Near[key]
            else chosen = at ~= nil and distance(at, own.Centre) <= Baseline.NEAR_METRES end
            if chosen then
                near[key] = true
                for id, count in pairs(entity.StatusContainer and statuses(entity) or {}) do
                    nearStatuses[key .. ' ' .. id] = count
                end
            end
        end
        own.Near = frame and frame.Near or near
        facts[#facts + 1] = { Label = 'characters', Value = characters, Names = names }
        facts[#facts + 1] = { Label = 'statuses near the host', Value = nearStatuses }
        local saved, alive = savedState(frame and frame.Known or {})
        own.Known = frame and frame.Known or livingIds(saved, alive)
        if frame == nil then own.Saved = restore().Keep() end
        facts[#facts + 1] = { Label = 'saved state', Value = saved }
    end,
    function(facts, _, own)
        local cells, points = surfaces(own.Centre)
        facts[#facts + 1] = { Label = 'surfaces', Value = cells, Points = points,
            Centre = own.Centre, Metres = Baseline.SURFACE_METRES }
    end,
}

-- The text of what differs, or nil, and every changed entry as { Label, Key, Old, New, Entity }.
-- The entries are nil when something differs that has none, such as a position.
local function differences(before, after)
    local found, changes = {}, {}
    local function report(text)
        if #found <= Baseline.DIFFERENCES then found[#found + 1] = text end
    end
    if #before ~= #after then report('facts: ' .. #before .. ' at the load, ' .. #after .. ' now'); changes = nil end
    for index, old in ipairs(before) do
        local new = after[index]
        if new == nil or new.Label ~= old.Label then changes = nil; break end
        if type(old.Value) ~= 'table' or type(new.Value) ~= 'table' then
            if old.Value ~= new.Value then
                changes = nil
                report(old.Label .. ': ' .. tostring(old.Value) .. ' at the load, ' .. tostring(new.Value) .. ' now')
            end
        elseif old.Value.Position ~= nil then
            local moved = distance(old.Value.Position, new.Value.Position)
            if not (moved <= Baseline.POSITION_METRES) then
                changes = nil
                report(old.Label .. string.format(': moved %.2f m', moved))
            end
        else
            local changed = {}
            for key, value in pairs(old.Value) do
                if new.Value[key] ~= value then changed[#changed + 1] = key end
            end
            for key in pairs(new.Value) do
                if old.Value[key] == nil then changed[#changed + 1] = key end
            end
            table.sort(changed)
            for position, key in ipairs(changed) do
                local entity = new.Names and new.Names[key] or old.Names and old.Names[key]
                if changes then
                    changes[#changes + 1] = { Label = old.Label, Key = key, Old = old.Value[key], New = new.Value[key], Entity = entity }
                end
                if position <= 3 then
                    report(old.Label .. ': ' .. (entity and describe(entity) or key) .. ' '
                        .. tostring(old.Value[key]) .. ' at the load, ' .. tostring(new.Value[key]) .. ' now')
                elseif position == 4 then report(old.Label .. ': ' .. #changed .. ' differences') end
            end
        end
    end
    if #found == 0 then return nil end
    return (table.concat(found, '; '):gsub('%s+', ' '):sub(1, Baseline.TEXT)), changes
end

local function readGroup(index, frame, own)
    local facts = {}
    local ok, failure = pcall(GROUPS[index], facts, frame, own)
    if not ok then return nil, 'unreadable world: ' .. tostring(failure):sub(1, Baseline.TEXT - 20) end
    return facts
end

-- One reading of everything, or nil and why it cannot be read.
function Baseline.Read(frame)
    local own, groups = {}, {}
    for index = 1, #GROUPS do
        local facts, failure = readGroup(index, frame, own)
        if not facts then return nil, failure end
        groups[index] = facts
    end
    return { Groups = groups, Frame = own }
end

-- Nil when the world is as `first` saw it; otherwise what differs, and its entries when each
-- difference of that group has one.
function Baseline.Difference(first)
    local own = {}
    for index = 1, #GROUPS do
        local facts, failure = readGroup(index, first.Frame, own)
        if failure then return failure end
        local difference, changes = differences(first.Groups[index], facts)
        if difference then return difference, changes end
    end
    return nil
end

local function monotonic() return Ext.Timer.MonotonicTime() end

-- Reads the loaded world until it repeats itself. done(baseline) or done(nil, why); it is
-- called once, also when a timer cannot be scheduled.
function Baseline.Capture(done)
    local started, equal = monotonic(), 1
    local first, failure = Baseline.Read()
    local cost = monotonic() - started
    local function poll()
        local difference = first == nil and failure or Baseline.Difference(first)
        if difference == nil then equal = equal + 1
        else first, failure = Baseline.Read(); equal = 1 end
        if first ~= nil and equal >= Baseline.EQUAL then
            first.ReadMs, first.SettledMs = cost, monotonic() - started
            done(first)
        elseif monotonic() - started >= Baseline.CAPTURE_MS then
            done(nil, 'the loaded world did not settle: ' .. tostring(difference or failure))
        elseif not pcall(Ext.Timer.WaitForRealtime, Baseline.POLL_MS, poll) then
            done(nil, 'the baseline timer failed')
        end
    end
    if not pcall(Ext.Timer.WaitForRealtime, Baseline.POLL_MS, poll) then done(nil, 'the baseline timer failed') end
end

local function plan(first, changes, undone)
    local facts = {}
    for _, group in ipairs(first.Groups) do
        for _, fact in ipairs(group) do facts[fact.Label] = fact end
    end
    return restore().Plan(changes, first.Frame, facts, undone)
end

-- A refusal in at most LONGEST characters: what differs, and why it was not undone.
local function refusal(difference, why)
    local reason = why and ' | not undone: ' .. tostring(why):gsub('%s+', ' '):sub(1, Baseline.REASON) or ''
    return difference:sub(1, Baseline.LONGEST - #reason) .. reason
end

-- done(nil, restored) once the world was equal to `first` EQUAL readings in a row, or
-- done(difference, restored). A difference that WorldRestore.lua can undo, and that stayed the
-- same for EQUAL readings, is undone, and the world then has to prove itself again: `first` is
-- the only judge. Each thing is undone once in each way, and `restored` names it also after a
-- refusal, whose text ends with the rule that left the rest as it is.
function Baseline.Compare(first, done)
    local begun = monotonic()
    local started, equal, steady, signature = begun, 0, 0, nil
    local undone, restored = {}, {}
    local function finish(difference)
        done(difference, #restored > 0 and restore().Describe(restored) or nil)
    end
    local function poll()
        local difference, changes = Baseline.Difference(first)
        equal = difference == nil and equal + 1 or 0
        if equal >= Baseline.EQUAL then finish(nil); return end
        if difference ~= nil then
            local planned, steps, why = pcall(plan, first, changes, undone)
            if not planned then finish('the restore failed: ' .. tostring(steps) .. '; ' .. difference); return end
            local now = steps and restore().Signature(steps) or nil
            steady = now ~= nil and now == signature and steady + 1 or 1
            signature = now
            if steps and steady >= Baseline.EQUAL and monotonic() - begun < Baseline.RESTORE_MS then
                for _, step in ipairs(steps) do
                    undone[step.Key] = true
                    local ran, failure = pcall(step.Run)
                    if not ran then finish('the restore failed at ' .. step.Text .. ': ' .. tostring(failure)); return end
                    restored[#restored + 1] = step
                end
                started, signature = monotonic(), nil
            elseif monotonic() - started >= Baseline.SETTLE_MS then
                finish(refusal(difference, steps and (steady >= Baseline.EQUAL and 'no time was left' or 'it kept changing') or why))
                return
            end
        else signature = nil end
        if not pcall(Ext.Timer.WaitForRealtime, Baseline.POLL_MS, poll) then finish('the comparison timer failed') end
    end
    poll()
end

return Baseline
