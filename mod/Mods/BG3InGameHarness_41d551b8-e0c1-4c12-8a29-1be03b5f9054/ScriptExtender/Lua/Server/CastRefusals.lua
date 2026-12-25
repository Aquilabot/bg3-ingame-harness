-- CastSpellFailed says nothing about its cause. BG3 publishes the reason in SpellCastFinishedEvent on
-- the entity of the cast. From the first fixture of a scenario until its cleanup, every cast that ends
-- with a reason is written to the log with what a refusal depends on, and the assertion or the error
-- that fails afterwards carries the last reasons in its own text. An assertion that passes is left
-- alone, so a scenario that expects a refusal ends as before.
-- One CastSpellFailed is no failure: a spell whose own effect takes away the status that unlocks it
-- runs whole, and BG3 then closes it with CantCast because its caster no longer has the spell.
local Refusals = { KEEP = 40, SHOWN = 3 }
-- The harness cuts the actual value of an assertion and refuses a longer message here, and the reasons
-- take at most this much of it.
local LIMIT, TOLD = 4000, 900
local run, installed = nil, false
-- One watch for each context, however often it is asked for.
local watches = setmetatable({}, { __mode = "k" })

local function canonical(value) return Mods.BG3InGameHarness.EntityIdentity.Canonical(value) end
local function round(value) return math.floor(value * 100 + 0.5) / 100 end
-- 'CantCast' from the plain label or from SpellCastFailReason(CantCast).
local function label(value)
    local text = tostring(value)
    return text:match("%((%w+)%)") or text
end
local function try(read)
    local ok, value = pcall(read)
    if ok then return value end
    return nil
end
local function place(entity)
    local at = entity.Transform.Transform.Translate
    return { round(at[1]), round(at[2]), round(at[3]) }
end

local function target(row, from)
    local entity = row.Target
    local point = try(function() return { round(row.Position[1]), round(row.Position[2]), round(row.Position[3]) } end)
    local value = { Target = try(function() return canonical(entity) end), Position = point }
    local at = point or try(function() return place(entity) end)
    if at and from then
        value.Flat = round(math.sqrt((at[1] - from[1]) ^ 2 + (at[3] - from[3]) ^ 2))
        value.Rise = round(at[2] - from[2])
    end
    return value
end

-- What the caster holds of each resource that the spell names, and its slots.
local function resources(caster, costs)
    local found = {}
    for id, rows in pairs(caster.ActionResources.Resources) do
        local name = Ext.StaticData.Get(id, "ActionResource").Name
        if name == "SpellSlot" or costs:find(name, 1, true) then
            local values = {}
            for _, row in pairs(rows) do values[#values + 1] = tostring(row.Level) .. ":" .. tostring(row.Amount) end
            table.sort(values)
            found[name] = table.concat(values, " ")
        end
    end
    return found
end

local function book(caster, spell)
    local rows = {}
    for _, entry in pairs(caster.SpellBook.Spells) do
        if tostring(entry.Id.Prototype) == spell then
            rows[#rows + 1] = label(entry.Id.SourceType) .. "/" .. label(entry.PrepareType)
        end
    end
    return rows
end

local function note(handle, component)
    local result = label(component.Result)
    local cast = Ext.Entity.Get(handle)
    if result == "None" then
        try(function() run.Spent[canonical(cast.SpellCastState.Caster) .. "|" .. tostring(cast.SpellCastState.SpellId.Prototype)] = nil end)
        return
    end
    local state = cast.SpellCastState
    local caster, spell = state.Caster, tostring(state.SpellId.Prototype)
    local who = canonical(caster)
    local from = try(function() return place(caster) end)
    local costs = try(function() return Ext.Stats.Get(spell).UseCosts end) or ""
    local row = { Scenario = run.Scenario, Result = result, Spell = spell, Caster = who,
        -- 0: BG3 refused the cast before it began. Any other: it cut a cast that was running.
        Action = try(function() return tonumber(cast.ServerSpellCastState.StoryActionId) end),
        Ms = Ext.Timer.MonotonicTime() - run.Since, From = from, Costs = costs,
        Grant = try(function() return label(state.SpellId.SourceType) end),
        Book = try(function() return book(caster, spell) end), Has = try(function() return resources(caster, costs) end),
        -- What changed the boosts of the caster last, and how many milliseconds ago (CasterQuiet.lua).
        Changed = who ~= nil and try(function() return Mods.BG3InGameHarness.CasterQuiet.LastChange(who) end) or nil,
        Targets = {} }
    try(function() for _, entry in pairs(state.Targets) do row.Targets[#row.Targets + 1] = target(entry, from) end end)
    -- It began, and at its end the SpellBook of the caster does not list it.
    row.Spent = result == "CantCast" and (row.Action or 0) > 0 and row.Book ~= nil and #row.Book == 0 or nil
    if who ~= nil then run.Spent[who .. "|" .. spell] = row.Spent end
    -- The creatures of the level cast too: the log ends at KEEP rows and the last ones are always known.
    run.Count = run.Count + 1
    run.Rows[#run.Rows + 1] = row
    if #run.Rows > Refusals.SHOWN then table.remove(run.Rows, 1) end
    if run.Count > Refusals.KEEP then return end
    Ext.Utils.Print("[BG3 In-Game Harness cast refused] " .. Ext.Json.Stringify(row))
end

local function listen()
    if installed or Ext.Entity == nil or type(Ext.Entity.OnCreate) ~= "function" then return end
    installed = true
    Ext.Entity.OnCreate("SpellCastFinishedEvent", function(handle, _, component)
        if run == nil then return end
        local ok, failure = pcall(note, handle, component)
        if not ok then Ext.Utils.PrintWarning("[BG3 In-Game Harness cast refused] unreadable: " .. tostring(failure)) end
    end)
end

-- The last reasons, oldest first, or nil while BG3 refused nothing.
local function reasons(own)
    if own.Count == 0 then return nil end
    local parts = {}
    for index, row in ipairs(own.Rows) do
        parts[index] = row.Result .. " " .. row.Spell .. " of " .. tostring(row.Caster) .. " action " .. tostring(row.Action)
            .. (row.Spent and " (it ran, and its caster no longer had the spell)" or "")
    end
    return ("BG3 ended " .. own.Count .. " cast(s) with a reason: " .. table.concat(parts, "; ")):sub(1, TOLD)
end

-- Whether the last cast of `spell` by `caster` in this scenario began and was closed because the caster
-- no longer had the spell. Count it as a cast that went through once its effect is proved.
function Refusals.SpentItself(caster, spell)
    local who = canonical(caster)
    return run ~= nil and who ~= nil and run.Spent[who .. "|" .. tostring(spell)] == true
end

-- Watches the casts of one scenario until its cleanup.
function Refusals.Watch(context, scenario)
    if watches[context] then return end
    local own = { Scenario = scenario, Rows = {}, Count = 0, Spent = {}, Since = Ext.Timer.MonotonicTime() }
    watches[context], run = true, own
    listen()
    local assertion, failure = context.Assert, context.Error
    if type(assertion) == "function" then
        context.Assert = function(self, id, passed, message, expected, actual)
            local told = passed == false and reasons(own) or nil
            if told then actual = actual == nil and told or tostring(actual):sub(1, LIMIT - #told - 3) .. " [" .. told .. "]" end
            return assertion(self, id, passed, message, expected, actual)
        end
    end
    if type(failure) == "function" then
        context.Error = function(self, code, message)
            local told = type(message) == "string" and reasons(own) or nil
            if told then message = message:sub(1, LIMIT - #told - 3) .. " [" .. told .. "]" end
            return failure(self, code, message)
        end
    end
    context:Defer(function() if run == own then run = nil end end)
end

return Refusals
