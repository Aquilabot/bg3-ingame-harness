-- A scenario sets the real InterruptPreferences entry of one fixture-owned actor, never
-- the host, to Enabled without Ask, so BG3 runs the interrupt of the mod without a prompt.
-- Lua never dispatches the reaction or answers a window here; that is InterruptProbe.lua.
-- BG3SE GameDefinitions/Enumerations/ECS.inl, InterruptInteractionTypes is a
-- bitmask: Ask = 1, Enabled = 2. Most interrupts ship as "Enabled;Ask" (3).
-- Ask without Enabled switches the reaction off: BG3 neither asks nor reacts.
local Preferences = { ASK = 1, ENABLED = 2, PROMPT = 3,
    -- The interrupts that a probe may request and count as those of the mod under test. Narrow it to the
    -- prefix of your mod, e.g. "^Interrupt_MyMod_": the windows of any other interrupt are then foreign,
    -- which the probe reports and never answers.
    OwnInterruptPattern = "^Interrupt_" }
local Identity = Mods.BG3InGameHarness.EntityIdentity
-- A character of level 14 with a large mod held 264 interrupts, more than the first budget of 256.
local CONTAINER_BUDGET = 1024

local function nativeInterrupt(interrupt)
    return type(interrupt) == "string" and #interrupt <= 200 and interrupt:match("^Interrupt_[%w_]+$") ~= nil
end

local function validInterrupt(interrupt)
    return nativeInterrupt(interrupt) and interrupt:match(Preferences.OwnInterruptPattern) ~= nil
end
Preferences.Owned = validInterrupt

local function scalar(value)
    local kind = type(value)
    if value == nil or kind == "number" or kind == "boolean" then return value end
    return tostring(value)
end

-- SE returns each stored preference as an InterruptInteractionTypes bitfield
-- userdata, not a number: tostring gives "InterruptInteractionTypes(Enabled)"
-- and JSON gives ["Enabled"]. Every value that leaves
-- this module is its numeric __Value, so callers compare plain masks.
local function mask(value)
    if value == nil or type(value) == "number" then return value end
    local ok, number = pcall(function() return value.__Value end)
    if ok and type(number) == "number" then return number end
    return nil, tostring(value):sub(1, 120)
end

-- The actor's InterruptData entities registered for one interrupt ID. Proxies
-- are consumed in this call; only handles leave it, for same-call indexing.
local function handles(entity, interrupt)
    local result, count = {}, 0
    local container = entity and entity.InterruptContainer
    if container == nil or container.Interrupts == nil then return result end
    for _, handle in pairs(container.Interrupts) do
        count = count + 1
        if count > CONTAINER_BUDGET then error("interrupt container budget exceeded") end
        local owner = Ext.Entity.Get(handle)
        local data = owner and owner.InterruptData
        if data ~= nil and tostring(data.Interrupt) == interrupt then result[#result + 1] = handle end
    end
    return result
end

-- Scalars only: the stored preference, the registered interrupts and,
-- per registered interrupt, what ServerInterruptManagement holds for it. Which of
-- these the engine consults for an automatic answer has not been measured.
-- scope.Native also reads interrupts outside OwnInterruptPattern, as in Write.
function Preferences.Snapshot(actor, interrupt, scope)
    local id = Identity.Canonical(actor)
    if id == nil or not (validInterrupt(interrupt) or scope and scope.Native and nativeInterrupt(interrupt)) then error("Interrupt preference snapshot requires an actor and an owned interrupt") end
    local entity = Ext.Entity.Get(id)
    local component = entity and entity.InterruptPreferences
    local result = { Actor = id, Interrupt = interrupt, Component = component ~= nil and component.Preferences ~= nil }
    if result.Component then
        local stored = component.Preferences[interrupt]
        local number, unreadable = mask(stored)
        result.Preference = number
        result.PreferenceText = stored ~= nil and tostring(stored):sub(1, 120) or "absent"
        if unreadable ~= nil then result.PreferenceError = "no numeric __Value: " .. unreadable end
    end
    local list = handles(entity, interrupt)
    result.Registered = #list
    -- BG3 marks a registered interrupt whose EnableCondition is false, and never offers it.
    result.Disabled = 0
    for _, handle in ipairs(list) do
        local read, mark = pcall(function() return Ext.Entity.Get(handle).InterruptConditionallyDisabled end)
        if not read then result.Disabled = "unreadable" break end
        if mark then result.Disabled = result.Disabled + 1 end
    end
    local ok, management = pcall(function() return Ext.System.ServerInterruptManagement end)
    if not ok or management == nil then
        result.Management = "unavailable"
        return result
    end
    result.Management = {}
    for index, handle in ipairs(list) do
        local read, row = pcall(function()
            -- JSON drops nil fields; an absent map entry is named so the row is never {}.
            local ask, enabled = management.IsAsk[handle], management.IsEnabled[handle]
            return { IsAsk = ask == nil and "absent" or scalar(ask), IsEnabled = enabled == nil and "absent" or scalar(enabled) }
        end)
        result.Management[index] = read and row or { Error = tostring(row):sub(1, 200) }
    end
    return result
end

-- Requests replication of the component to clients. The outcome is evidence,
-- not a precondition: a scenario can answer the popup when it cannot replicate.
local function replicate(entity)
    local ok, failure = pcall(function() entity:Replicate("InterruptPreferences") end)
    return ok, not ok and tostring(failure):sub(1, 200) or nil
end

-- InterruptDefaultValue of the Stats as a mask, or nil when the interrupt has none.
local function defaultMask(interrupt)
    local stats = Ext.Stats.Get(interrupt)
    local default = stats and stats.InterruptDefaultValue
    if type(default) ~= "table" then return nil end
    local ask, enabled = 0, 0
    for _, flag in pairs(default) do
        if tostring(flag) == "Ask" then ask = Preferences.ASK elseif tostring(flag) == "Enabled" then enabled = Preferences.ENABLED end
    end
    return ask + enabled
end

-- BG3 stores the default of an interrupt some time after it registers the interrupt, over
-- what a script wrote meanwhile. An observer whose reactions were all turned off in the poll that
-- registered them was still asked at the next hit; written again two seconds later, they obeyed.
-- Waiting until the entry exists is not enough either: three runs wrote over defaults that were
-- already stored, less than a second after the observer became a player, and the popup was open at
-- the hit. So every written value is guarded for GUARD_MS, whether its entry was there or not, and
-- as often as the default comes back. The default is the one of the Stats: usually PROMPT, but ASK
-- in an interrupt that ships switched off.
local GUARD_POLL_MS, GUARD_MS = 100, 10000
local guarded, polling = {}, false

local function guard()
    local open, now = false, Ext.Timer.MonotonicTime()
    for id, rows in pairs(guarded) do
        local entity = Osi.Exists(id) == 1 and Ext.Entity.Get(id) or nil
        local component, late = entity and entity.InterruptPreferences, {}
        for interrupt, row in pairs(rows) do
            local stored = component and mask(component.Preferences[interrupt])
            if component == nil or now >= row.Until then rows[interrupt] = nil
            elseif stored ~= nil and stored ~= row.Value and stored == (defaultMask(interrupt) or Preferences.PROMPT) then
                component.Preferences[interrupt] = row.Value
                late[#late + 1] = ("%s=%.0f, %s the choice, %.0f ms after it"):format(interrupt, row.Value,
                    row.Stored and "stored again over" or "stored first over", now - row.At)
            -- A scenario may have moved the entry itself since the last poll.
            elseif stored ~= nil then row.Value = stored end
        end
        if #late > 0 then
            replicate(entity)
            table.sort(late)
            Ext.Utils.Print("[BG3 In-Game Harness interrupt preferences] default of BG3 replaced on " .. id .. " in " .. #late .. ": " .. late[1])
        end
        if next(rows) == nil then guarded[id] = nil else open = true end
    end
    polling = open
    if open then Ext.Timer.WaitFor(GUARD_POLL_MS, guard) end
end

-- Sets several entries of one actor at once: values = { [interrupt] = mask }.
-- scope widens it on purpose. Native also takes the interrupts outside OwnInterruptPattern, whose
-- default arrives as late. Avatar takes the host, only for a creation scenario that discards its campaign.
-- GetHostCharacter names whoever the player controls, and after a turn in Force Turn Based that is the
-- member the scenario made. So the ban on the host spares the actors that
-- the fixtures of the run own, which never hold the avatar of the save. Created says the same for a
-- caller whose owns reads the ownership of the fixture.
-- An automatic reaction (ENABLED) turns off every other one that would ask this actor. BG3 opens one
-- window for all that answer the same event, the automatic one among them, and the cast that raised
-- them waits in its hit until somebody answers.
-- Returns { Before = { [interrupt] = mask }, Silenced, Replicated, ReplicateError }; Before lacks the
-- absent ones. The previous values, also the absent ones, return when the run cleans up.
function Preferences.Write(context, actor, values, owns, scope)
    scope = scope or {}
    local id = Identity.Canonical(actor)
    local allowed = scope.Avatar or scope.Created or type(context) == "table" and type(context.OwnsActor) == "function" and context:OwnsActor(id)
    if id == nil or (not allowed and id == Identity.Canonical(Osi.GetHostCharacter())) or type(owns) ~= "function" or not owns(id) then
        error("Interrupt preferences require a scenario-owned actor other than the host")
    end
    for interrupt in pairs(values) do
        if not validInterrupt(interrupt) and not (scope.Native and nativeInterrupt(interrupt)) then
            error("Interrupt preferences require an owned interrupt")
        end
    end
    if type(context) ~= "table" or type(context.Defer) ~= "function" then error("Interrupt preferences require a run context") end
    local entity = Ext.Entity.Get(id)
    local component = entity and entity.InterruptPreferences
    if component == nil or component.Preferences == nil then error("Native interrupt preferences unavailable") end
    local wanted, silenced, automatic = {}, {}, false
    for interrupt, value in pairs(values) do wanted[interrupt], automatic = value, automatic or value == Preferences.ENABLED end
    if automatic then silenced = Preferences.Prompting(id, values) end
    for _, interrupt in ipairs(silenced) do wanted[interrupt] = Preferences.ASK end
    values = wanted
    local before = {}
    for interrupt in pairs(values) do
        local stored, unreadable = mask(component.Preferences[interrupt])
        if unreadable ~= nil then error("Native interrupt preference unreadable: " .. unreadable) end
        before[interrupt] = stored
    end
    context:Defer(function()
        for interrupt in pairs(values) do if guarded[id] then guarded[id][interrupt] = nil end end
        if Osi.Exists(id) ~= 1 then return end
        local current = Ext.Entity.Get(id)
        if current == nil or current.InterruptPreferences == nil then error("Cannot restore interrupt preferences") end
        for interrupt in pairs(values) do current.InterruptPreferences.Preferences[interrupt] = before[interrupt] end
        replicate(current)
    end)
    local rows, now = guarded[id] or {}, Ext.Timer.MonotonicTime()
    for interrupt, wanted in pairs(values) do
        component.Preferences[interrupt] = wanted
        if mask(component.Preferences[interrupt]) ~= wanted then error("Native interrupt preference did not update") end
        rows[interrupt] = { Value = wanted, At = now, Until = now + GUARD_MS, Stored = before[interrupt] ~= nil }
    end
    if next(rows) ~= nil then
        guarded[id] = rows
        if not polling then polling = true; Ext.Timer.WaitFor(GUARD_POLL_MS, guard) end
    end
    local replicated, failure = replicate(entity)
    return { Before = before, Silenced = silenced, Replicated = replicated, ReplicateError = failure }
end

-- The stored masks of several interrupts of one actor: { [interrupt] = mask }. An absent entry
-- is missing, so a caller can wait for the late defaults or see what replaced its own values.
function Preferences.Masks(actor, interrupts)
    local entity = Ext.Entity.Get(Identity.Canonical(actor))
    local component = entity and entity.InterruptPreferences
    if component == nil or component.Preferences == nil then error("Native interrupt preferences unavailable") end
    local result = {}
    for _, interrupt in ipairs(interrupts) do result[interrupt] = mask(component.Preferences[interrupt]) end
    return result
end

-- Automatic makes BG3 react without a prompt. Prompted makes it ask, and the
-- scenario then answers the popup through context:ProbeInterrupt.
-- Both return the written mask and a report { Before, After, Silenced, Replicated, ReplicateError },
-- plain numbers and names (Before is nil when the entry was absent).
local function write(context, actor, interrupt, owns, wanted)
    local report = Preferences.Write(context, actor, { [tostring(interrupt)] = wanted }, owns)
    return wanted, { Before = report.Before[interrupt], After = wanted, Silenced = report.Silenced, Replicated = report.Replicated, ReplicateError = report.ReplicateError }
end

function Preferences.Automatic(context, actor, interrupt, owns)
    return write(context, actor, interrupt, owns, Preferences.ENABLED)
end

function Preferences.Prompted(context, actor, interrupt, owns)
    return write(context, actor, interrupt, owns, Preferences.PROMPT)
end

-- Without a stored entry BG3 falls back on InterruptDefaultValue.
local function prompts(stored, interrupt)
    if stored ~= nil then return mask(stored) == Preferences.PROMPT end
    return defaultMask(interrupt) == Preferences.PROMPT
end

-- The interrupts that BG3 would ask this actor about, those of BG3 and other mods too, sorted. `keep`
-- names the ones to leave out, as { [interrupt] = true }.
function Preferences.Prompting(actor, keep)
    local entity = Ext.Entity.Get(Identity.Canonical(actor))
    local found, list, count = {}, {}, 0
    for _, handle in pairs(entity.InterruptContainer and entity.InterruptContainer.Interrupts or {}) do
        count = count + 1
        if count > CONTAINER_BUDGET then error("interrupt container budget exceeded") end
        local owner = Ext.Entity.Get(handle)
        local id = owner and owner.InterruptData and tostring(owner.InterruptData.Interrupt)
        if nativeInterrupt(id) and not found[id] and not (keep and keep[id]) and prompts(entity.InterruptPreferences.Preferences[id], id) then
            found[id], list[#list + 1] = true, id
        end
    end
    table.sort(list)
    return list
end

-- Turns off every reaction that BG3 would ask this actor about: a cast of a player waits in its
-- own hit until somebody answers the window. `keep` names the ones that the scenario measures.
-- scope.Avatar as in Write.
function Preferences.Silence(context, actor, owns, scope, keep)
    local list, values = Preferences.Prompting(actor, keep), {}
    for _, id in ipairs(list) do values[id] = Preferences.ASK end
    local report = Preferences.Write(context, actor, values, owns, { Avatar = scope and scope.Avatar, Native = true })
    report.Silenced = list
    return report
end

return Preferences
