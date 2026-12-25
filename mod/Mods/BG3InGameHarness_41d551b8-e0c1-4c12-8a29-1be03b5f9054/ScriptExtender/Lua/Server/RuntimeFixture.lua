local RuntimeFixture = {}
local EntityIdentity = Mods.BG3InGameHarness.EntityIdentity
local NULL_UUID = "00000000-0000-0000-0000-000000000000"
local POLL_MS = 100
local READINESS_TIMEOUT_MS = 5000
-- The largest scenario budget. A one minute duration needs a wait longer than
-- 60 s to be seen ending; the scenario deadline still ends any wait first.
local MAX_WAIT_MS = 300000
-- A character from CreateAt reads Constitution 0 until its stats initialize.
-- A creature that never reports a Constitution is prepared after this wait.
local STATS_WAIT_MS = 3000
-- BG3 publishes the boosts and tags of a new passive after HasPassive reads 1.
local PASSIVE_SETTLE_POLLS = 3
-- PrepareActor says what is still missing before its wait of five seconds ends:
-- the timeout names everything it asked for, and not which part was absent.
local MISSING_REPORT_POLLS = 40
-- A spell from a new boost, status or item enters SpellBook some ticks later.
local SPELLBOOK_WAIT_MS = 3000
local UNLOCKED_MS = 600
-- BG3 answers CantCast to a boost-unlocked spell that is asked for in the poll in which it, or the
-- item just equipped, is first seen, although the SpellBook lists it.
-- The first request of a spell by a created avatar waits this many polls after the fixture saw it.
local FRESH_POLLS = 6
-- BG3 also answers CantCast to a caster whose boosts have just changed, for a spell that it has
-- known all along: an Ability boost and an AC boost, each seen in the poll that sent the
-- request. So a cast leaves this long after the last Boost of the fixture on its caster. Any boost shows 300 to 500 ms after it was given and a roll
-- made before that ignores it, so the creatures the cast names count as well: what pins their
-- save or their Armor Class.
local CHANGED_MS = 600
-- What a mod changes on a caster holds its cast too, this long at most (CasterQuiet.lua).
local CASTER_LIMIT_MS = 4000

-- Construct the existing request without sending it. Diagnostics use this same
-- table to observe supplied fields, without guessing native defaults.
function RuntimeFixture.BuildCastRequest(caster, destination, spellId, targetingType)
    return {
        Caster = caster, Spell = spellId, CastOptions = { "FromClient" },
        Targets = { { Target = destination, TargetingType = targetingType } }
    }
end

-- The list variant keeps the caller's order and adds one native entry per
-- destination. A one element list matches BuildCastRequest.
function RuntimeFixture.BuildCastRequestTargets(caster, destinations, spellId, targetingType)
    local targets = {}
    for index, destination in ipairs(destinations) do
        targets[index] = { Target = destination, TargetingType = targetingType }
    end
    return { Caster = caster, Spell = spellId, CastOptions = { "FromClient" }, Targets = targets }
end

-- A Teleportation that moves another creature (TeleportSelf "No"), such as Teleportation_Revivify. The
-- player picks that creature first, but the request holds the PLACE in its own target and the creature
-- in Target2. BG3 judges Target2 with OriginTargetConditions and the place with TargetConditions, and
-- answers InvalidTarget when Target2 names no creature.
function RuntimeFixture.BuildTeleportRequest(caster, creature, place, spellId)
    return {
        Caster = caster, Spell = spellId, CastOptions = { "FromClient" },
        Targets = { { Position = place, TargetingType = "Teleportation", Target2 = { Target = creature } } }
    }
end

-- Queues one cast request. Every cast a scenario sends goes through here, so that it has a GUID of
-- its own, as each cast of a player or of the AI has. BG3 stores the damage that a reaction
-- reduces or resists by that GUID: under the null one the reaction is accepted, its functors run
-- and nothing is taken off. options.Identified = false keeps the null
-- GUID for a scenario that measures it; options.Queue names another request queue.
function RuntimeFixture.SendCastRequest(request, options)
    if options == nil or options.Identified ~= false then request.RequestGuid = Ext.Utils.GenerateGuid() end
    local queue = Ext.System.ServerCastRequest[options ~= nil and options.Queue or "NetworkStartRequests"]
    queue[#queue + 1] = request
end

-- What BG3 has published of an object or a creature that has just appeared, or nil while it has not.
-- A new one starts with Size.None (-1) and has its size some ticks later: until then every size
-- condition is false for it, "Medium or larger" as well as "Small or smaller". 0 is Tiny, 5 Gargantuan.
function RuntimeFixture.PublishedSize(object)
    local entity = Ext.Entity.Get(object)
    local size = entity ~= nil and entity.ObjectSize ~= nil and tonumber(entity.ObjectSize.Size) or nil
    return size ~= nil and size >= 0 and size <= 5 and size or nil
end

-- DarkvisionRange in metres. It reads 0 in the tick that creates a character and BASE_DARKVISION in one
-- without Darkvision afterwards. That is a floor: a Darkvision of 18 m reads 18, not 20.
RuntimeFixture.BASE_DARKVISION = 2
function RuntimeFixture.PublishedDarkvision(actor)
    local entity = Ext.Entity.Get(actor)
    local range = entity ~= nil and entity.SightData ~= nil and tonumber(entity.SightData.DarkvisionRange) or nil
    return range ~= nil and range > 0 and range or nil
end

local MAX_CAST_TARGETS = 8

local function isFinite(value)
    return type(value) == "number" and value == value
        and value ~= math.huge and value ~= -math.huge
end

-- SE exposes SpellProperties as FunctorGroup[] and named bitfield labels as
-- booleans. Inspect those public fields rather than stringifying native userdata.
-- Positional casts at a ground point are limited to Target spells whose Stats ID
-- matches this Lua pattern. Narrow it to your mod's prefix, e.g. "^Target_MyMod_".
RuntimeFixture.GroundTargetSpellPattern = "^Target_"

local function ownedGroundTarget(spell, definition)
    if not spell:match(RuntimeFixture.GroundTargetSpellPattern) or tostring(definition.SpellType) ~= "Target" then return false end
    local properties = definition.SpellProperties
    if properties == nil then return false end
    -- By index and length: pairs() over a native Stats proxy closes the game under SE v33.
    local functors, found = 0, false
    if #properties > 64 then error("Fixture ground functor group read limit") end
    for index = 1, #properties do
        local list = properties[index].Functors
        if list == nil then error("Fixture ground functor group unavailable") end
        functors = functors + #list
        if functors > 64 then error("Fixture ground functor read limit") end
        for position = 1, #list do
            local context = list[position].PropertyContext
            if context ~= nil and context.GROUND == true then found = true end
        end
    end
    return found
end

-- SE publishes the flags of a Stats entry as a list of labels.
local function spellFlags(definition, purpose)
    local flags, raw = {}, definition.SpellFlags
    if type(raw) == "string" then
        for label in raw:gmatch("[^;%s]+") do flags[label] = true end
    elseif type(raw) == "table" then
        for index, label in ipairs(raw) do
            if index > 64 then error("Fixture " .. purpose .. " flag read limit") end
            flags[tostring(label)] = true
        end
    end
    return flags
end

-- An order to a place, such as moving a summoned hand: a Target spell that takes neither
-- creature nor item and that Lua resolves, so its Stats hold no GROUND functor.
local function ownedOrder(spell, definition)
    if not spell:match(RuntimeFixture.GroundTargetSpellPattern) or tostring(definition.SpellType) ~= "Target" then return false end
    local flags = spellFlags(definition, "order")
    return flags.CannotTargetCharacter == true and flags.CannotTargetItems == true
end

-- A single Offset states a distance; its compass direction is only the first try.
-- A host that stands beside a slope has no ground on that side, and every "+x" spawn
-- between 12 and 24 m failed there. The other seven directions keep that distance. CandidateOffsets stay exactly as the caller wrote them.
local TURNS = { { 0, 1 }, { 0, -1 }, { -1, 0 }, { 1, 1 }, { 1, -1 }, { -1, 1 }, { -1, -1 } }
-- A place where somebody already stands is no ground for the next actor, so a scenario with
-- many actors at once needs more places than the eight of one ring.
local MAX_CANDIDATES = 16
local function compassOffsets(offset)
    if type(offset) ~= "table" or not isFinite(offset[1]) or not isFinite(offset[3])
        or offset[1] == 0 and offset[3] == 0 then return { offset } end
    local result = { offset }
    for _, turn in ipairs(TURNS) do
        local length = math.sqrt(turn[1] * turn[1] + turn[2] * turn[2])
        local cosine, sine = turn[1] / length, turn[2] / length
        result[#result + 1] = { offset[1] * cosine - offset[3] * sine, offset[2],
            offset[1] * sine + offset[3] * cosine }
    end
    return result
end

-- FindValidPosition accepts wadeable deep water, even when it avoids dangerous
-- surfaces, and a creature there cannot burn. An unreadable tile counts as dry.
local function wet(x, y, z)
    local ok, surface = pcall(function() return tostring(Ext.Level.GetTileDebugInfo({ x, y, z }).GroundSurface) end)
    return ok and surface:lower():find("water", 1, true) ~= nil and surface or nil
end

-- Two actors of one formation need this much between them: a place holds one actor. The
-- distance to the anchor itself is the MinHorizontalDistance of each companion.
local COMPANION_SPACE = 1
local MAX_COMPANIONS, MAX_COMPANION_DEPTH = 8, 3

-- Reads where an actor may stand: Offset or CandidateOffsets, Radius, MinHorizontalDistance
-- and Dry, and the Companions that a scenario will spawn around it afterwards, each one with
-- these same fields. Companions may also be a function(x, y, z) that returns them for one
-- place, when they depend on it; only those are read after the first question to the world.
local placement
local function formation(list, depth)
    if type(list) ~= "table" or depth > MAX_COMPANION_DEPTH then
        error("Runtime fixture companions must be placement tables, nested at most twice")
    end
    local total, companions = 0, {}
    for index in pairs(list) do
        total = total + 1
        if type(index) ~= "number" or total > MAX_COMPANIONS then
            error("Runtime fixture companions must be a dense array of 1 to " .. MAX_COMPANIONS .. " placements")
        end
    end
    for index = 1, total do companions[index] = placement(list[index], depth) end
    return companions
end
placement = function(options, depth)
    if type(options) ~= "table" then error("Runtime fixture companions must be placement tables") end
    local radius = options.Radius or 4
    local minimum = options.MinHorizontalDistance
    if minimum == nil then minimum = 0 end
    if not isFinite(radius) or radius <= 0 or not isFinite(minimum) or minimum < 0 then
        error("Runtime fixture spawn requires finite coordinates and a positive radius")
    end
    if not isFinite(minimum * minimum) then error("Runtime fixture minimum spawn distance overflowed") end
    local dry = options.Dry
    if dry ~= nil and type(dry) ~= "boolean" then error("Runtime fixture Dry must be a boolean") end
    if options.CandidateOffsets ~= nil and (options.Offset ~= nil or type(options.CandidateOffsets) ~= "table") then
        error("Runtime fixture placement takes CandidateOffsets or one Offset")
    end
    local count, offsets = 0, {}
    for index, offset in pairs(options.CandidateOffsets or compassOffsets(options.Offset or { 3, 0, 0 })) do
        count = count + 1
        if count > MAX_CANDIDATES or type(index) ~= "number" or index % 1 ~= 0 or index < 1 or index > MAX_CANDIDATES
            or type(offset) ~= "table" or #offset ~= 3
            or not isFinite(offset[1]) or not isFinite(offset[2]) or not isFinite(offset[3]) then
            error("Runtime fixture candidate offsets must be a dense array of 1 to " .. MAX_CANDIDATES .. " finite coordinate triples")
        end
        local fields = 0
        for key in pairs(offset) do
            fields = fields + 1
            if fields > 3 or key ~= 1 and key ~= 2 and key ~= 3 then
                error("Runtime fixture spawn offsets must contain exactly three coordinates")
            end
        end
        if fields ~= 3 then error("Runtime fixture spawn offsets must contain exactly three coordinates") end
        offsets[index] = { offset[1], offset[2], offset[3] }
    end
    if count == 0 then error("Runtime fixture candidate offsets must be a dense array of triples") end
    for index = 1, count do
        if offsets[index] == nil then error("Runtime fixture candidate offsets must be a dense array of triples") end
    end
    local companions = options.Companions
    if type(companions) ~= "function" then companions = formation(companions or {}, companions and depth + 1 or depth) end
    return { Radius = radius, Minimum = minimum, Dry = dry, Offsets = offsets, Companions = companions, Depth = depth }
end
-- Your own offline tests can ask this for every spawn, so that their doubles refuse what
-- SpawnNear would refuse in the game.
function RuntimeFixture.CheckPlacement(options) placement(options, 1) end

-- What WaitUntil asks of a wait and of each answer of its predicate, shared with the same doubles.
-- Lua reads `row and row.Ready` as a condition; a wait that
-- answers nil stops the run.
function RuntimeFixture.CheckWait(label, predicate, ready, timeoutMs)
    if type(label) ~= "string" or #label == 0 or #label > 1000
        or type(predicate) ~= "function" or type(ready) ~= "function"
        or not isFinite(timeoutMs) or timeoutMs < POLL_MS or timeoutMs > MAX_WAIT_MS then
        error("Runtime fixture wait requires a label, callbacks and a bounded timeout")
    end
end

-- The first candidate around `center` with ground for the actor and for every companion of
-- its formation, or nil, the reason of each rejected candidate and the index of the chosen
-- one. `taken` holds the places the rest of the formation already has. Without this look
-- ahead an anchor could land on a strip of ground where nobody else fits.
local function findPlace(place, center, taken, reference, active)
    local positions, rejected = {}, {}
    for index, offset in ipairs(place.Offsets) do
        local position = { center[1] + offset[1], center[2] + offset[2], center[3] + offset[3] }
        if not isFinite(position[1]) or not isFinite(position[2]) or not isFinite(position[3]) then
            error("Runtime fixture spawn coordinates overflowed")
        end
        positions[index] = position
    end
    for index, position in ipairs(positions) do
        active()
        local x, y, z = Osi.FindValidPosition(position[1], position[2], position[3], place.Radius, reference, 1)
        local reason
        if x == nil and y == nil and z == nil then
            reason = string.format("no ground at %.2f, %.2f, %.2f", position[1], position[2], position[3])
        elseif not isFinite(x) or not isFinite(y) or not isFinite(z) then
            error("Runtime fixture received an invalid spawn position tuple for candidate " .. index)
        else
            local dx, dz = x - center[1], z - center[3]
            local distanceSquared = dx * dx + dz * dz
            if not isFinite(distanceSquared) then error("Runtime fixture spawn distance overflowed") end
            if distanceSquared < place.Minimum * place.Minimum then
                reason = string.format("horizontal distance %.2f below %.2f", math.sqrt(distanceSquared), place.Minimum)
            elseif place.Dry and wet(x, y, z) then
                reason = string.format("water at %.2f, %.2f, %.2f", x, y, z)
            end
            for _, other in ipairs(taken) do
                if reason == nil and other ~= center and (other[1] - x) ^ 2 + (other[3] - z) ^ 2 < COMPANION_SPACE ^ 2 then
                    reason = string.format("%.2f, %.2f, %.2f already holds another actor of the formation", x, y, z)
                end
            end
            if reason == nil then
                local used, here = #taken, { x, y, z }
                taken[used + 1] = here
                local companions = place.Companions
                if type(companions) == "function" then companions = formation(companions(x, y, z), place.Depth + 1) end
                for order, companion in ipairs(companions) do
                    local found, why = findPlace(companion, here, taken, reference, active)
                    if found == nil then
                        reason = string.format("no place for companion %d around %.2f, %.2f, %.2f (%d candidates, the last %s)", order, x, y, z, #why, why[#why])
                        break
                    end
                end
                if reason == nil then return here, rejected, index end
                for last = #taken, used + 1, -1 do taken[last] = nil end
            end
        end
        rejected[#rejected + 1] = index .. ": " .. reason
    end
    return nil, rejected
end

local function has(query, actor, identifier)
    local result = query(actor, identifier)
    if result ~= 0 and result ~= 1 then
        error("Runtime fixture cannot inspect actor requirement " .. identifier)
    end
    return result == 1
end

local function requireActor(actor)
    local canonical = EntityIdentity.Canonical(actor)
    if canonical == nil or canonical == NULL_UUID then
        error("Runtime fixture requires a valid actor UUID")
    end
    return canonical
end

-- A dense list of 1 to 8 distinct actor UUIDs, validated before any wait.
-- `repeated` lets one spell aim several of its attacks at the same creature, as the rays of
-- Scorching Ray do.
local function castTargets(values, repeated)
    if type(values) ~= "table" then error("Fixture multi-target cast requires a list of targets") end
    local result, seen, count = {}, {}, 0
    for index, value in pairs(values) do
        count = count + 1
        if count > MAX_CAST_TARGETS or type(index) ~= "number" or index % 1 ~= 0
            or index < 1 or index > MAX_CAST_TARGETS then
            error("Fixture multi-target cast requires a dense list of 1 to 8 targets")
        end
        local target = requireActor(value)
        if seen[target] and not repeated then error("Fixture multi-target cast requires distinct targets") end
        seen[target] = true
        result[index] = target
    end
    if count == 0 then error("Fixture multi-target cast requires a dense list of 1 to 8 targets") end
    for index = 1, count do
        if result[index] == nil then error("Fixture multi-target cast requires a dense list of 1 to 8 targets") end
    end
    return result
end

-- SE prints enums as their label or as Type(Label).
local function enumText(value)
    local ok, label = pcall(function() return value.Label end)
    if ok and type(label) == "string" then return label end
    local text = tostring(value)
    return text:match("%(([%w_]+)%)$") or text
end

local META_KEYS = { "OriginatorPrototype", "Source", "SourceType", "ProgressionSource" }
local function sameMeta(a, b)
    for _, key in ipairs(META_KEYS) do
        if tostring(a[key]) ~= tostring(b[key]) then return false end
    end
    return true
end

-- True when BG3 can cast this SpellBook entry now: it is always prepared, or
-- SpellBookPrepares lists its exact identity. Nil when the entry is unreadable.
local function castableEntry(caster, entry)
    local prepare = entry.PrepareType
    local text = enumText(prepare)
    if text == "AlwaysPrepared" or prepare == 0 then return true end
    if text ~= "RequiresPreparation" and prepare ~= 1 then return nil end
    local prepares = caster.SpellBookPrepares
    for _, meta in pairs(prepares and prepares.PreparedSpells or {}) do
        if sameMeta(entry.Id, meta) then return true end
    end
    return false
end

local function describeEntry(caster, entry)
    return "SourceType=" .. enumText(entry.Id.SourceType) .. " Source=" .. tostring(entry.Id.Source)
        .. " PrepareType=" .. enumText(entry.PrepareType) .. " Castable=" .. tostring(castableEntry(caster, entry))
end

local function castOptions(options)
    if options == nil then return {} end
    if type(options) ~= "table" then error("Fixture cast options must be a table") end
    for key, value in pairs(options) do
        local label = key == "SourceType" and type(value) == "string" and value:match("^%a+$")
        if not label and not (key == "Identified" and type(value) == "boolean") then
            error("Fixture cast options accept only a SourceType label and Identified")
        end
    end
    return options
end

-- Shared by the cast requests: the caster's own SpellBook identity and a
-- supported targeting type, read when the request is about to be queued.
-- A spell can hold several entries, for example a Wizard's unprepared class
-- spell and a boost grant of the same spell. Sending the first one makes BG3
-- answer CantCast, so the request uses the one entry BG3 can cast now, and a
-- caller may name the grant's SourceType. Without one castable entry the first
-- match is sent, as before, and the log lists every entry.
-- `teleports` asks for a Teleportation, which only CastTeleport can send.
local function grantedSpell(caster, spell, options, teleports)
    local sourceType = castOptions(options).SourceType
    local matches = {}
    for _, entry in pairs(caster.SpellBook.Spells) do
        if tostring(entry.Id.Prototype) == spell
            and (sourceType == nil or enumText(entry.Id.SourceType) == sourceType) then
            matches[#matches + 1] = entry
        end
    end
    if #matches == 0 then
        error("Fixture spell is absent from SpellBook: " .. spell .. (sourceType and (" with SourceType " .. sourceType) or ""))
    end
    local chosen = matches[1]
    if #matches > 1 then
        local ready = {}
        for _, entry in ipairs(matches) do
            if castableEntry(caster, entry) == true then ready[#ready + 1] = entry end
        end
        if #ready == 1 then chosen = ready[1] end
        local rows = {}
        for index, entry in ipairs(matches) do
            rows[index] = (entry == chosen and "sent " or "") .. describeEntry(caster, entry)
        end
        pcall(Ext.Utils.Print, "[BG3 In-Game Harness fixture cast] " .. spell .. " has " .. #matches .. " SpellBook entries: "
            .. table.concat(rows, " | "))
    elseif castableEntry(caster, chosen) == false then
        -- Diagnostic: BG3 answers CantCast to a row that is not prepared.
        pcall(function() Ext.Utils.Print("[BG3 In-Game Harness fixture cast] " .. spell .. " has one SpellBook entry that is not ready: " .. describeEntry(caster, chosen)) end)
    end
    local spellId = Ext.Types.Serialize(chosen.Id)
    local definition = Ext.Stats.Get(spell)
    local targetingType = definition ~= nil and tostring(definition.SpellType) or nil
    local supported = targetingType == "Target" or targetingType == "Shout" or targetingType == "Projectile"
    if teleports then supported = targetingType == "Teleportation" end
    if not supported then
        error("Fixture does not support this spell target type: " .. tostring(targetingType))
    end
    return spellId, targetingType
end

-- For a scenario that builds its own request, for example with other cast options.
RuntimeFixture.GrantedSpell = grantedSpell

-- The caster is idle and its SpellBook holds the spell. After the bounded wait the
-- request path runs anyway and reports the absent spell; no request was sent before.
-- BG3 lists a spell that a boost unlocks before it can be cast: a request in the poll that saw it
-- appear ended as CantCast. So a spell that this wait saw missing
-- is asked for once it has been listed for UNLOCKED_MS.
-- A created avatar also waits for `settled`, which covers a spell that was already listed.
local function castReady(actor, spell, options, settled, targets)
    local sourceType, idlePolls, listed, appeared = castOptions(options).SourceType, 0, 0, false
    local wait = {}
    return function()
        local caster = Ext.Entity.Get(actor)
        if caster == nil then error("Fixture caster no longer exists") end
        local known = false
        for _, entry in pairs(caster.SpellBook and caster.SpellBook.Spells or {}) do
            if tostring(entry.Id.Prototype) == spell
                and (sourceType == nil or enumText(entry.Id.SourceType) == sourceType) then known = true break end
        end
        listed = known and listed + 1 or 0
        local rested = known and settled(actor, spell, targets, wait)
        appeared = appeared or not known
        -- The limit of the wait counts from the end of the cast that is still running.
        if caster.SpellCastIsCasting ~= nil then wait.Since = nil return false end
        idlePolls = idlePolls + 1
        if not known then return (idlePolls - 1) * POLL_MS >= SPELLBOOK_WAIT_MS end
        return rested and (not appeared or (listed - 1) * POLL_MS >= UNLOCKED_MS)
    end
end

local function identifiers(values, label)
    if values == nil then
        return {}
    end
    if type(values) ~= "table" then
        error(label .. " must be an array")
    end
    local result = {}
    local seen = {}
    local count = 0
    for index, value in pairs(values) do
        if type(index) ~= "number" or index % 1 ~= 0 or index < 1
            or type(value) ~= "string" or #value == 0 or #value > 256
            or not value:match("^[%w_]+$") or seen[value] then
            error(label .. " must contain unique Stats identifiers")
        end
        seen[value] = true
        result[index] = value
        count = count + 1
    end
    if count > 128 or count ~= #result then
        error(label .. " must be a dense array of at most 128 identifiers")
    end
    return result
end

local function inheritedSpellRequirements(values, passiveIds, directIds)
    values = values or {}
    if type(values) ~= "table" then error("InheritedSpells must map required passives to spells") end
    local passives, direct = {}, {}
    for _, id in ipairs(passiveIds) do passives[id] = true end
    for _, id in ipairs(directIds) do direct[id] = true end
    for passive in pairs(values) do
        if not passives[passive] then error("An inherited spell must name its required passive") end
    end
    local result, sources = {}, {}
    for _, passive in ipairs(passiveIds) do
        for _, spell in ipairs(identifiers(values[passive], "InheritedSpells")) do
            if direct[spell] or sources[spell] then
                error("An inherited spell must have one source and cannot also be direct")
            end
            table.insert(result, spell)
            sources[spell] = passive
        end
    end
    if #result > 128 then error("A fixture can require at most 128 inherited spells") end
    return result, sources
end

-- How many Passive entities of this ID the actor holds, or nil when unreadable.
local function passiveInstances(actor, passive)
    local ok, count = pcall(function()
        local container, read, found = Ext.Entity.Get(actor).PassiveContainer, 0, 0
        for _, entity in pairs(container.Passives) do
            read = read + 1
            if read > 512 then error("Passive read limit") end
            local component = entity.Passive
            if component ~= nil and tostring(component.PassiveId) == passive then found = found + 1 end
        end
        return found
    end)
    if ok then return count end
    return nil
end

function RuntimeFixture.Create(context)
    if type(context) ~= "table" or type(context.Defer) ~= "function"
        or type(context.DeferCheck) ~= "function" then
        error("Runtime fixture requires a scenario cleanup context")
    end

    local closed, quiet = false, nil
    local undo = {}
    local createdActors = {}
    local timers = {}
    local scope = {}
    local function requireOpen()
        if closed then
            error("Runtime fixture is closed")
        end
    end

    context:Defer(function()
        if closed then
            return
        end
        closed = true
        if quiet ~= nil then quiet.Close() end
        for timer in pairs(timers) do
            pcall(Ext.Timer.Cancel, timer)
        end
        timers = {}
        local errors = {}
        for index = #undo, 1, -1 do
            local ok, cleanupError = pcall(undo[index].Callback)
            if not ok then
                table.insert(errors, undo[index].Label .. ": " .. tostring(cleanupError))
            end
        end
        undo = {}
        if #errors > 0 then
            error(table.concat(errors, "; "))
        end
    end)

    -- What a mod changes on a caster. An offline test of your own may load the fixture without it.
    quiet = Mods.BG3InGameHarness.CasterQuiet
    if quiet ~= nil then quiet.Open() end

    local function remember(label, callback)
        table.insert(undo, { Label = label, Callback = callback })
    end

    -- False while a created avatar's spell is too new to be cast. The held weapon is part of what
    -- was seen: equipping one renews the spells of its bearer. Other casters are not delayed, the
    -- free turn of an NPC is shorter than this.
    -- Whatever the caster, a boost that the fixture has just given it, or one of the creatures its
    -- request names, holds that request. An NPC in combat is the exception: BG3 closes its idle turn
    -- before this wait would end.
    -- A spell that a new passive of PrepareActor has brought holds its request too: BG3 lists it, answers
    -- HasSpell and shows its resource, and still refuses a request sent a few polls later. castReady
    -- cannot tell, because the spell was there when it first looked.
    local polls, changedAt, arrivedAt = {}, {}, {}
    local function changed(actor)
        return changedAt[actor] ~= nil and Ext.Timer.MonotonicTime() - changedAt[actor] < CHANGED_MS
    end
    local function settled(actor, spell, targets, wait)
        local arrived = arrivedAt[actor .. "|" .. spell]
        local waits = changed(actor) or arrived ~= nil and Ext.Timer.MonotonicTime() - arrived < UNLOCKED_MS
        for _, target in ipairs(targets or {}) do waits = waits or changed(target) end
        -- Asked in every poll, so that it sees what changes while something else holds the request.
        waits = quiet ~= nil and quiet.Restless(actor, spell, wait, CASTER_LIMIT_MS) or waits
        if waits and (Osi.IsInCombat(actor) ~= 1 or Osi.IsPlayer(actor) == 1) then return false end
        if context.CreatedAvatar == nil or EntityIdentity.Canonical(context.CreatedAvatar) ~= actor then return true end
        local read, weapon = pcall(function() return EntityIdentity.Canonical(Osi.GetEquippedItem(actor, "Melee Main Weapon")) end)
        local key = actor .. "|" .. spell .. "|" .. tostring(read and weapon or nil)
        polls[key] = (polls[key] or 0) + 1
        return polls[key] > FRESH_POLLS
    end

    function scope:WaitUntil(label, predicate, ready, timeoutMs)
        requireOpen()
        timeoutMs = timeoutMs or READINESS_TIMEOUT_MS
        RuntimeFixture.CheckWait(label, predicate, ready, timeoutMs)
        local elapsed = 0
        local finished = false
        local function poll()
            if closed or finished then return end
            local ok, result = pcall(predicate)
            if not ok or type(result) ~= "boolean" then
                finished = true
                context:Error("fixture-readiness-error", label .. ": " .. tostring(result))
            elseif result then
                finished = true
                local completed, callbackError = pcall(ready)
                if not completed then
                    context:Error("fixture-readiness-error", label .. ": " .. tostring(callbackError))
                end
            elseif elapsed >= timeoutMs then
                finished = true
                context:Error("fixture-readiness-timeout", label)
            else
                elapsed = elapsed + POLL_MS
                local timer
                local scheduled, timerOrError = pcall(Ext.Timer.WaitForRealtime, POLL_MS, function()
                    timers[timer] = nil
                    poll()
                end)
                if scheduled then
                    timer = timerOrError
                    timers[timer] = true
                else
                    finished = true
                    context:Error("fixture-readiness-error", label .. ": " .. tostring(timerOrError))
                end
            end
        end
        poll()
    end

    -- Waits until BG3 has published `read` of every one of `objects`, a UUID or a list of them, and
    -- calls ready({ [uuid] = value }). One that never gets it ends the run with its name.
    local function whenPublished(what, read, objects, ready, timeoutMs)
        requireOpen()
        local list = {}
        for index, object in ipairs(type(objects) == "table" and objects or { objects }) do list[index] = requireActor(object) end
        if #list == 0 or #list > 32 or type(ready) ~= "function" then
            error("Fixture " .. what .. " wait requires 1 to 32 UUIDs and a callback")
        end
        local values = {}
        scope:WaitUntil(what .. " published of " .. table.concat(list, ","):sub(1, 900), function()
            for _, object in ipairs(list) do
                values[object] = read(object)
                if values[object] == nil then return false end
            end
            return true
        end, function() ready(values) end, timeoutMs)
    end
    function scope:WhenSized(objects, ready, timeoutMs)
        whenPublished("Size", RuntimeFixture.PublishedSize, objects, ready, timeoutMs)
    end
    function scope:WhenSighted(actors, ready, timeoutMs)
        whenPublished("Sight", RuntimeFixture.PublishedDarkvision, actors, ready, timeoutMs)
    end

    -- While the host is in Force Turn Based, BG3 keeps an NPC's request in its queue for as
    -- long as the players hold the turn: such a request waited
    -- 15 to 20 s without a cast, and it ran the moment the cleanup left the mode. So the
    -- players finish their turn once the request is queued. An owned Player never waits: it
    -- acts in that same turn. Resources of a turn are full again when the next one starts.
    local function yieldTurnTo(actor)
        local host = EntityIdentity.Canonical(Osi.GetHostCharacter())
        if host == nil or Osi.IsInForceTurnBasedMode(host) ~= 1 or Osi.IsPlayer(actor) == 1
            or Osi.IsInCombat(actor) == 1 then return end
        local members, seen, ended = { host }, {}, {}
        for _, row in pairs(Osi.DB_PartyMembers:Get(nil) or {}) do
            members[#members + 1] = EntityIdentity.Canonical(row[1])
        end
        for created in pairs(createdActors) do members[#members + 1] = created end
        -- A turn that is already over is left alone: the mark could end the next one.
        local function holdsTurn(member)
            local entity = Ext.Entity.Get(member)
            return entity ~= nil and (entity.TurnBased == nil or entity.TurnBased.IsActiveCombatTurn ~= false)
        end
        for _, member in ipairs(members) do
            if not seen[member] and Osi.Exists(member) == 1 and Osi.IsInForceTurnBasedMode(member) == 1 and holdsTurn(member) then
                scope:EndForceTurnBasedTurn(member)
                ended[#ended + 1] = member
            end
            seen[member] = true
        end
        if #ended == 0 then return end
        Ext.Utils.Print("[BG3 In-Game Harness fixture] players' Force Turn Based turn ended for an NPC cast "
            .. Ext.Json.Stringify({ Caster = actor, Ended = ended }))
    end

    local function whenSettled(actor, spell, send, targets)
        local wait = {}
        if settled(actor, spell, targets, wait) then send(); return end
        scope:WaitUntil("Caster settled", function() return settled(actor, spell, targets, wait) end, send, READINESS_TIMEOUT_MS)
    end

    -- For a scenario that builds its own request: send() runs when a cast of the fixture would leave,
    -- at once unless something has just changed. targets are the creatures the request rolls against.
    function scope:WhenSettled(actor, spell, send, targets)
        requireOpen()
        local named = {}
        for index, target in ipairs(targets or {}) do named[index] = requireActor(target) end
        if #identifiers({ spell }, "Spell") ~= 1 or type(send) ~= "function" then
            error("Fixture settled request requires one spell identifier and a callback")
        end
        whenSettled(requireActor(actor), spell, send, named)
    end

    -- options.SourceType names the grant to send when the SpellBook holds
    -- the spell more than once, for example "Boost" for an UnlockSpell grant.
    -- options.Identified = false sends the cast without a GUID (SendCastRequest).
    function scope:CastSpell(actor, spell, target, options)
        requireOpen()
        actor = requireActor(actor)
        target = requireActor(target)
        if #identifiers({ spell }, "Spell") ~= 1 then
            error("Fixture cast requires one spell identifier")
        end
        castOptions(options)
        self:WaitUntil("Caster completed previous action", castReady(actor, spell, options, settled, { target }), function()
            local caster = Ext.Entity.Get(actor)
            local destination = Ext.Entity.Get(target)
            if destination == nil then error("Fixture cast target no longer exists") end
            local spellId, targetingType = grantedSpell(caster, spell, options)
            RuntimeFixture.SendCastRequest(RuntimeFixture.BuildCastRequest(caster, destination, spellId, targetingType), options)
            yieldTurnTo(actor)
        end, READINESS_TIMEOUT_MS + SPELLBOOK_WAIT_MS + UNLOCKED_MS + CASTER_LIMIT_MS)
    end

    -- Moves `creature` to `position`, or leaves it where it is without one, as Revivify does with a body.
    function scope:CastTeleport(actor, spell, creature, position, options)
        requireOpen()
        actor, creature = requireActor(actor), requireActor(creature)
        if #identifiers({ spell }, "Spell") ~= 1 then
            error("Fixture teleport requires one spell identifier")
        end
        castOptions(options)
        if position ~= nil and (type(position) ~= "table" or #position ~= 3
            or not (isFinite(position[1]) and isFinite(position[2]) and isFinite(position[3]))) then
            error("Fixture teleport position requires three finite coordinates")
        end
        self:WaitUntil("Caster completed previous action", castReady(actor, spell, options, settled, { creature }), function()
            local moved = Ext.Entity.Get(creature)
            if moved == nil then error("Fixture teleport creature no longer exists") end
            local place = position and { position[1], position[2], position[3] } or { Osi.GetPosition(creature) }
            local caster = Ext.Entity.Get(actor)
            local spellId = grantedSpell(caster, spell, options, true)
            RuntimeFixture.SendCastRequest(RuntimeFixture.BuildTeleportRequest(caster, moved, place, spellId), options)
            yieldTurnTo(actor)
        end, READINESS_TIMEOUT_MS + SPELLBOOK_WAIT_MS + UNLOCKED_MS + CASTER_LIMIT_MS)
    end

    -- One request for several targets, for spells whose native definition
    -- accepts more than one. Every target must still exist and be alive when
    -- the request is queued; BG3 remains the authority on how many it takes.
    function scope:CastSpellTargets(actor, spell, targets, options)
        requireOpen()
        actor = requireActor(actor)
        targets = castTargets(targets, options ~= nil and options.Repeated == true)
        if #identifiers({ spell }, "Spell") ~= 1 then
            error("Fixture cast requires one spell identifier")
        end
        self:WaitUntil("Caster completed previous action", castReady(actor, spell, nil, settled, targets), function()
            local caster = Ext.Entity.Get(actor)
            local destinations = {}
            for index, target in ipairs(targets) do
                local destination = Ext.Entity.Get(target)
                if destination == nil or Osi.Exists(target) ~= 1 or Osi.IsDead(target) ~= 0 then
                    error("Fixture cast target is not a live actor: " .. target)
                end
                destinations[index] = destination
            end
            local spellId, targetingType = grantedSpell(caster, spell)
            RuntimeFixture.SendCastRequest(RuntimeFixture.BuildCastRequestTargets(caster, destinations, spellId, targetingType), options)
            yieldTurnTo(actor)
        end, READINESS_TIMEOUT_MS + SPELLBOOK_WAIT_MS + UNLOCKED_MS + CASTER_LIMIT_MS)
    end

    -- Let the public Osiris API construct the native positional target. This API
    -- does not promise client costs or the grant's SpellId provenance. Callers
    -- must observe both before accepting a mechanical or resource assertion.
    -- The call checks its arguments at once. The first request of a created avatar's spell
    -- leaves after it settled; the native cast and the cleanup barrier are never synchronous.
    -- That API casts with IgnoreSpellRolls, so nobody inside a zone rolls its save, and it
    -- charges nothing. A zone is therefore a client request, which rolls and
    -- pays. The accepted zones name a creature next to their Position: pass one in `aim`.
    -- options.Paid sends a ground Target the same way, for a scenario that judges its costs,
    -- which Osiris leaves whole. It also takes an order to a place, whose Stats have no GROUND functor.
    function scope:CastSpellAtPosition(actor, spell, position, aim, options)
        requireOpen()
        actor = requireActor(actor)
        if aim ~= nil then aim = requireActor(aim) end
        if #identifiers({ spell }, "Spell") ~= 1 or type(position) ~= "table" then
            error("Fixture positional cast requires a spell and a three-coordinate position")
        end
        local coordinates, count = {}, 0
        for key, value in pairs(position) do
            if key ~= 1 and key ~= 2 and key ~= 3 or not isFinite(value) or math.abs(value) > 3.402823466e38 then
                error("Fixture positional position requires three finite coordinates")
            end
            count = count + 1; coordinates[key] = value
        end
        if count ~= 3 then error("Fixture positional position requires three finite coordinates") end
        local function live()
            if type(context.GetDeadlineEpochMs) == "function" and context:GetDeadlineEpochMs() == nil then
                error("Fixture positional cast deadline expired")
            end
        end
        live()
        local caster = Ext.Entity.Get(actor)
        if not caster or caster.SpellCastIsCasting ~= nil then error("Fixture positional caster is unavailable or busy") end
        local x, y, z = Osi.GetPosition(actor)
        if not isFinite(x) or not isFinite(y) or not isFinite(z)
            or math.abs(x) > 3.402823466e38 or math.abs(y) > 3.402823466e38 or math.abs(z) > 3.402823466e38 then
            error("Fixture positional origin is unavailable")
        end
        local dx, dy, dz = coordinates[1] - x, coordinates[2] - y, coordinates[3] - z
        local horizontalSquared = dx * dx + dz * dz
        local lengthSquared = horizontalSquared + dy * dy
        if not isFinite(lengthSquared) then error("Fixture positional distance is unavailable") end
        local definition = Ext.Stats.Get(spell)
        local shape = definition and tostring(definition.Shape)
        local zone = definition and tostring(definition.SpellType) == "Zone" and (shape == "Cone" or shape == "Square")
        local ground = definition and (ownedGroundTarget(spell, definition)
            or options ~= nil and options.Paid == true and ownedOrder(spell, definition))
        if not zone and not ground then
            error("Fixture positional cast only supports Zone cones, Zone lines and owned GROUND Targets")
        end
        if zone and shape == "Square" and (not isFinite(tonumber(definition.Base)) or tonumber(definition.Base) <= 0) then
            error("Fixture positional line requires a positive width")
        end
        if zone and horizontalSquared <= 0 then error("Fixture positional direction is unavailable") end
        local range
        if ground then range = tonumber(definition.TargetRadius) else range = tonumber(definition.Range) end
        if not isFinite(range) or range <= 0 or not isFinite(range * range) or lengthSquared > range * range then
            error("Fixture positional position is outside its native range")
        end
        local spellId, read = nil, 0
        if not caster.SpellBook or not caster.SpellBook.Spells then error("Fixture positional SpellBook unavailable") end
        for _, entry in pairs(caster.SpellBook.Spells) do
            read = read + 1
            if read > 512 then error("Fixture positional SpellBook read limit") end
            if tostring(entry.Id.Prototype) == spell then
                if spellId then error("Fixture positional spell grant is ambiguous") end
                spellId = Ext.Types.Serialize(entry.Id)
                for _, key in ipairs({ "Prototype", "OriginatorPrototype", "SourceType", "Source", "ProgressionSource" }) do
                    if spellId[key] == nil then error("Fixture positional SpellId incomplete: " .. key) end
                end
            end
        end
        if not spellId then error("Fixture positional spell is absent from SpellBook: " .. spell) end
        local function send()
            live()
            if zone then
                local target = aim and Ext.Entity.Get(aim) or nil
                if aim and target == nil then error("Fixture positional aim no longer exists") end
                local request = RuntimeFixture.BuildCastRequest(caster, target, spellId, "Zone")
                request.Targets[1].Position = coordinates
                RuntimeFixture.SendCastRequest(request)
            elseif options ~= nil and options.Paid == true then
                RuntimeFixture.SendCastRequest({ Caster = caster, Spell = spellId, CastOptions = { "FromClient" },
                    Targets = { { Position = coordinates, TargetingType = "Target" } } })
                yieldTurnTo(actor)
            else
                Osi.UseSpellAtPosition(actor, spell, coordinates[1], coordinates[2], coordinates[3], 1)
            end
        end
        whenSettled(actor, spell, send, { aim })
    end

    -- A client jump or flight to a ground position: a Projectile with IsJump
    -- and CannotTargetCharacter, such as Projectile_Fly_Spell. It travels as a
    -- FromClient request, not through Osi.UseSpellAtPosition, so BG3 charges its
    -- Movement cost as it does for a player. Range is the native TargetRadius.
    -- The call checks its arguments at once and leaves as CastSpellAtPosition does.
    function scope:CastFlightAtPosition(actor, spell, position)
        requireOpen()
        actor = requireActor(actor)
        if #identifiers({ spell }, "Spell") ~= 1 or type(position) ~= "table" then
            error("Fixture flight requires a spell and a three-coordinate position")
        end
        local coordinates, count = {}, 0
        for key, value in pairs(position) do
            if key ~= 1 and key ~= 2 and key ~= 3 or not isFinite(value) or math.abs(value) > 3.402823466e38 then
                error("Fixture flight position requires three finite coordinates")
            end
            count = count + 1; coordinates[key] = value
        end
        if count ~= 3 then error("Fixture flight position requires three finite coordinates") end
        if type(context.GetDeadlineEpochMs) ~= "function" or context:GetDeadlineEpochMs() == nil then
            error("Fixture flight deadline expired")
        end
        local definition = Ext.Stats.Get(spell)
        if not definition or tostring(definition.SpellType) ~= "Projectile" then
            error("Fixture flight requires a Projectile spell")
        end
        local flags = spellFlags(definition, "flight")
        if not flags.IsJump or not flags.CannotTargetCharacter then
            error("Fixture flight requires an IsJump Projectile that cannot target characters")
        end
        local caster = Ext.Entity.Get(actor)
        if not caster or caster.SpellCastIsCasting ~= nil then error("Fixture flight caster is unavailable or busy") end
        local x, y, z = Osi.GetPosition(actor)
        if not isFinite(x) or not isFinite(y) or not isFinite(z)
            or math.abs(x) > 3.402823466e38 or math.abs(y) > 3.402823466e38 or math.abs(z) > 3.402823466e38 then
            error("Fixture flight origin is unavailable")
        end
        local dx, dy, dz = coordinates[1] - x, coordinates[2] - y, coordinates[3] - z
        local lengthSquared = dx * dx + dy * dy + dz * dz
        local range = tonumber(definition.TargetRadius)
        if not isFinite(lengthSquared) or dx * dx + dz * dz <= 0 or not isFinite(range) or range <= 0
            or not isFinite(range * range) or lengthSquared > range * range then
            error("Fixture flight destination is outside its native range")
        end
        local spellId
        local read = 0
        if not caster.SpellBook or not caster.SpellBook.Spells then error("Fixture flight SpellBook unavailable") end
        for _, entry in pairs(caster.SpellBook.Spells) do
            read = read + 1
            if read > 512 then error("Fixture flight SpellBook read limit") end
            if tostring(entry.Id.Prototype) == spell then
                if spellId then error("Fixture flight spell grant is ambiguous") end
                spellId = Ext.Types.Serialize(entry.Id)
                for _, key in ipairs({ "Prototype", "OriginatorPrototype", "SourceType", "Source", "ProgressionSource" }) do
                    if spellId[key] == nil then error("Fixture flight SpellId incomplete: " .. key) end
                end
            end
        end
        if not spellId then error("Fixture flight spell is absent from SpellBook: " .. spell) end
        whenSettled(actor, spell, function()
            requireOpen()
            if context:GetDeadlineEpochMs() == nil then error("Fixture flight deadline expired") end
            if Ext.Entity.Get(actor) ~= caster or caster.SpellCastIsCasting ~= nil then
                error("Fixture flight caster changed before dispatch")
            end
            RuntimeFixture.SendCastRequest({ Caster = caster, Spell = spellId, CastOptions = { "FromClient" },
                Targets = { { Position = { coordinates[1], coordinates[2], coordinates[3] }, TargetingType = "Projectile" } } })
        end)
    end

    -- A client cone aimed at an actual character owned by this fixture. SE 9198
    -- InitialTarget accepts both Target and Position; its position getter gives
    -- Position precedence. Do not fabricate a null or self target for the cone.
    function scope:CastZoneAtActor(actor, spell, target, expectedPosition, resourceGroup, beforeEnqueue)
        requireOpen()
        if beforeEnqueue ~= nil and type(beforeEnqueue) ~= "function" then
            error("Fixture client cone enqueue hook must be a function")
        end
        actor, target, resourceGroup = requireActor(actor), requireActor(target), requireActor(resourceGroup)
        if actor == target or not createdActors[target] or #identifiers({spell}, "Spell") ~= 1 then
            error("Fixture client cone requires its own separate target and one spell")
        end
        if type(expectedPosition) ~= "table" then error("Fixture client cone requires an expected position") end
        local coordinates, count = {}, 0
        for key, value in pairs(expectedPosition) do
            if key ~= 1 and key ~= 2 and key ~= 3 or not isFinite(value) or math.abs(value) > 3.402823466e38 then
                error("Fixture client cone position requires three finite float coordinates")
            end
            count = count + 1; coordinates[key] = value
        end
        if count ~= 3 then error("Fixture client cone position is incomplete") end
        local function live()
            requireOpen()
            if type(context.GetDeadlineEpochMs) ~= "function" or context:GetDeadlineEpochMs() == nil then
                error("Fixture client cone deadline expired")
            end
            for _, character in ipairs({actor,target}) do
                if Osi.Exists(character) ~= 1 or Osi.IsCharacter(character) ~= 1 or Osi.IsDead(character) ~= 0 then
                    error("Fixture client cone requires two living characters")
                end
            end
            local x, y, z = Osi.GetPosition(target)
            if x ~= coordinates[1] or y ~= coordinates[2] or z ~= coordinates[3] then
                error("Fixture client cone target moved from its expected position")
            end
        end
        live()
        local caster, destination = Ext.Entity.Get(actor), Ext.Entity.Get(target)
        if not caster or caster.SpellCastIsCasting ~= nil or not destination then
            error("Fixture client cone caster or target is unavailable or busy")
        end
        local x, y, z = Osi.GetPosition(actor)
        if not isFinite(x) or not isFinite(y) or not isFinite(z)
            or math.abs(x) > 3.402823466e38 or math.abs(y) > 3.402823466e38 or math.abs(z) > 3.402823466e38 then
            error("Fixture client cone origin is unreadable")
        end
        local dx, dy, dz = coordinates[1]-x, coordinates[2]-y, coordinates[3]-z
        local lengthSquared = dx*dx + dy*dy + dz*dz
        local definition = Ext.Stats.Get(spell)
        if not definition or tostring(definition.SpellType) ~= "Zone" or tostring(definition.Shape) ~= "Cone"
            or not isFinite(definition.Range) or definition.Range <= 0 or not isFinite(definition.Range^2)
            or not isFinite(definition.Angle) or definition.Angle <= 0 or definition.Angle > 360
            or not isFinite(lengthSquared) or dx*dx+dz*dz <= 0 or lengthSquared > definition.Range^2 then
            error("Fixture client cone definition, direction or range differs")
        end
        local spellId, read = nil, 0
        if not caster.SpellBook or not caster.SpellBook.Spells then error("Fixture client cone SpellBook unavailable") end
        for _, entry in pairs(caster.SpellBook.Spells) do
            read = read + 1
            if read > 512 then error("Fixture client cone SpellBook read limit") end
            if tostring(entry.Id.Prototype) == spell then
                if spellId or entry.PreferredCastingResource ~= resourceGroup then
                    error("Fixture client cone grant is ambiguous or has another casting resource")
                end
                spellId = Ext.Types.Serialize(entry.Id)
                for _, key in ipairs({"Prototype","OriginatorPrototype","SourceType","Source","ProgressionSource"}) do
                    if spellId[key] == nil then error("Fixture client cone SpellId incomplete: "..key) end
                end
            end
        end
        if not spellId then error("Fixture client cone spell is absent from SpellBook") end
        whenSettled(actor, spell, function()
            live()
            if Ext.Entity.Get(actor) ~= caster or Ext.Entity.Get(target) ~= destination or caster.SpellCastIsCasting ~= nil then
                error("Fixture client cone actor changed before dispatch")
            end
            local request = RuntimeFixture.BuildCastRequest(caster, destination, spellId, "Zone")
            request.Targets[1].Position = coordinates
            local index = #Ext.System.ServerCastRequest.NetworkStartRequests + 1
            if not isFinite(index) or index < 1 or index % 1 ~= 0 then error("Fixture client cone queue index is invalid") end
            -- The hook records a possibly applied enqueue, not confirmed success.
            -- All reads precede it; an append error must retain pending cleanup.
            if beforeEnqueue then beforeEnqueue() end
            RuntimeFixture.SendCastRequest(request)
        end, { target })
    end

    -- Ends the open combat turn of `actors`, a UUID or a list of them, and calls ready() once BG3 has
    -- closed them all (CombatTurnEnd.lua). Name every player that shares the place of another one.
    function scope:EndCombatTurn(actors, ready, timeoutMs)
        requireOpen()
        local turns, list = Mods.BG3InGameHarness.CombatTurnEnd, {}
        for index, actor in ipairs(type(actors) == "table" and actors or { actors }) do list[index] = requireActor(actor) end
        if #list == 0 or #list > 16 or type(ready) ~= "function" then
            error("Fixture turn end requires 1 to 16 UUIDs and a callback")
        end
        for _, actor in ipairs(list) do
            if not turns.Open(actor) then error("Fixture actor has no open combat turn: " .. actor) end
        end
        timeoutMs = timeoutMs or turns.LIMIT_MS
        local request = turns.Request(list, timeoutMs)
        -- The request ends the wait first, because its error names what holds the turn.
        scope:WaitUntil("Combat turn ended", function() return request:Poll() end, ready, timeoutMs + 1000)
    end

    function scope:EndForceTurnBasedTurn(actor)
        requireOpen()
        actor = requireActor(actor)
        if Osi.IsInForceTurnBasedMode(actor) ~= 1 then
            error("Fixture actor is outside Force Turn Based")
        end
        local entity = Ext.Entity.Get(actor)
        if entity == nil then error("Fixture actor no longer exists") end
        local requests = Ext.System.ServerFTBZone.SetTurnActionsCompleted
        requests[#requests + 1] = { Entity = entity, ActionsCompleted = true }
    end

    function scope:OnForceTurnBasedRound(callback)
        requireOpen()
        if type(callback) ~= "function" then error("Fixture round requires a callback") end
        local subscription = Ext.Entity.OnCreateDeferred("FTBPlayersTurnStartedEvent", function()
            if closed then return end
            local ok, callbackError = pcall(callback)
            if not ok then context:Error("fixture-round-error", tostring(callbackError)) end
        end)
        remember("unsubscribe Force Turn Based round", function()
            Ext.Entity.Unsubscribe(subscription)
        end)
    end

    -- The loan of the host (HostLoans.lua): what it had before this fixture lent it anything.
    -- LendHost opens it, once, and a scenario calls it before an Osi call of its own that gives the
    -- host a boost, a passive, a status or hit points. A reading that fails does not stop the
    -- scenario here: only a combat clock compares the host, and HostLoan tells it.
    local hostLoan, hostLoanError
    function scope:LendHost(what, state)
        requireOpen()
        if hostLoan == nil and hostLoanError == nil then
            local ok, result = pcall(function()
                return Mods.BG3InGameHarness.HostLoans.Open(EntityIdentity.Canonical(Osi.GetHostCharacter()), state)
            end)
            if ok then hostLoan = result else hostLoanError = tostring(result) end
        end
        if hostLoan ~= nil and what ~= nil then hostLoan:Lent(what) end
    end

    -- The loan, or nil while the host was lent nothing.
    function scope:HostLoan()
        if hostLoanError ~= nil then error("Runtime fixture could not read the host before its loan: " .. hostLoanError) end
        return hostLoan
    end

    local function lend(actor, what)
        local ok, host = pcall(function() return EntityIdentity.Canonical(Osi.GetHostCharacter()) end)
        if ok and host ~= nil and EntityIdentity.Canonical(actor) == host then scope:LendHost(what) end
    end

    function scope:PrepareActor(actor, requirements, ready)
        requireOpen()
        actor = requireActor(actor)
        if type(requirements) ~= "table" then
            error("Runtime fixture actor requirements must be a table")
        end
        if type(ready) ~= "function" then
            error("Runtime fixture actor preparation requires a readiness callback")
        end
        local passives = identifiers(requirements.Passives, "Passives")
        local spells = identifiers(requirements.Spells, "Spells")
        local inheritedSpells, inheritedSources = inheritedSpellRequirements(
            requirements.InheritedSpells, passives, spells
        )
        local readiness = requirements.Readiness
        if readiness ~= nil and type(readiness) ~= "function" then
            error("Runtime fixture actor readiness must be a predicate")
        end
        local function prepareRequirements()
            local evidence = {
                AddedPassives = {}, ExistingPassives = {},
                AddedSpells = {}, ExistingSpells = {}, InheritedSpells = inheritedSpells
            }
            local removedPassives, removedSpells = {}, {}
            local newInheritedSpells = {}
            for _, passive in ipairs(passives) do
                local destination = has(Osi.HasPassive, actor, passive)
                    and evidence.ExistingPassives or evidence.AddedPassives
                table.insert(destination, passive)
            end
            for _, spell in ipairs(spells) do
                local destination = has(Osi.HasSpell, actor, spell)
                    and evidence.ExistingSpells or evidence.AddedSpells
                table.insert(destination, spell)
            end
            local ownedPassives = {}
            for _, passive in ipairs(evidence.AddedPassives) do ownedPassives[passive] = true end
            for _, spell in ipairs(inheritedSpells) do
                if ownedPassives[inheritedSources[spell]] and not has(Osi.HasSpell, actor, spell) then
                    table.insert(newInheritedSpells, spell)
                end
            end
            context:DeferCheck("actor requirements removed from " .. actor, function()
                if createdActors[actor] and Osi.Exists(actor) == 0 then return true end
                for _, passive in ipairs(removedPassives) do
                    if has(Osi.HasPassive, actor, passive) then return false, passive end
                end
                for _, spell in ipairs(removedSpells) do
                    if has(Osi.HasSpell, actor, spell) then return false, spell end
                end
                for _, spell in ipairs(newInheritedSpells) do
                    if has(Osi.HasSpell, actor, spell) then return false, spell end
                end
                return true
            end)

            if #evidence.AddedPassives > 0 or #evidence.AddedSpells > 0 then
                lend(actor, { Passives = #evidence.AddedPassives > 0 })
            end
            for _, passive in ipairs(evidence.AddedPassives) do
                remember("remove passive " .. passive, function()
                    Osi.RemovePassive(actor, passive)
                end)
                table.insert(removedPassives, passive)
                Osi.AddPassive(actor, passive)
            end
            local settled = #evidence.AddedPassives > 0 and createdActors[actor] and PASSIVE_SETTLE_POLLS or 1
            local held = 0
            local granted = {}
            local function grant(spell)
                if granted[spell] or has(Osi.HasSpell, actor, spell) then return end
                granted[spell] = true
                remember("remove spell " .. spell, function()
                    Osi.RemoveSpell(actor, spell, 0)
                end)
                table.insert(removedSpells, spell)
                Osi.AddSpell(actor, spell, 0, 0)
            end
            for _, spell in ipairs(evidence.AddedSpells) do grant(spell) end
            local polls = 0
            local function reportMissing()
                local missing = {}
                for _, passive in ipairs(passives) do
                    if not has(Osi.HasPassive, actor, passive) then table.insert(missing, "passive " .. passive) end
                end
                for _, list in ipairs({ spells, inheritedSpells }) do
                    for _, spell in ipairs(list) do
                        if not has(Osi.HasSpell, actor, spell) then
                            table.insert(missing, "spell " .. spell .. (granted[spell] and " (granted)" or ""))
                        end
                    end
                end
                Ext.Utils.Print("[BG3 In-Game Harness fixture requirements] " .. actor .. " misses after "
                    .. polls * POLL_MS .. " ms: " .. table.concat(missing, "; "))
            end
            local label = "Actor " .. actor .. " requires " .. table.concat(passives, ",")
                .. "; spells " .. table.concat(spells, ",") .. "; inherited " .. table.concat(inheritedSpells, ",")
            self:WaitUntil(label:sub(1, 1000), function()
                local complete = true
                for _, passive in ipairs(passives) do
                    if not has(Osi.HasPassive, actor, passive) then complete = false end
                end
                for _, spell in ipairs(spells) do
                    if not has(Osi.HasSpell, actor, spell) then complete = false end
                end
                for _, spell in ipairs(inheritedSpells) do
                    if not has(Osi.HasSpell, actor, spell) then complete = false end
                end
                for _, spell in ipairs(newInheritedSpells) do
                    local key = actor .. "|" .. spell
                    if arrivedAt[key] == nil and has(Osi.HasSpell, actor, spell) then arrivedAt[key] = Ext.Timer.MonotonicTime() end
                end
                polls = polls + 1
                if not complete then
                    -- A spell that the actor had at first can leave when BG3 rebuilds its book,
                    -- for example after MakePlayer. Then the fixture grants it, once.
                    for _, spell in ipairs(evidence.ExistingSpells) do grant(spell) end
                    if polls == MISSING_REPORT_POLLS then pcall(reportMissing) end
                end
                held = complete and held + 1 or 0
                return held >= settled
            end, function()
                for _, passive in ipairs(evidence.AddedPassives) do
                    local instances = passiveInstances(actor, passive)
                    if instances ~= nil and instances > 1 then
                        pcall(Ext.Utils.Print, "[BG3 In-Game Harness fixture passive] " .. passive .. " has " .. instances
                            .. " instances on " .. actor .. "; every boost counts more than once")
                    end
                end
                ready(evidence)
            end)
        end
        if readiness == nil and #passives > 0 and createdActors[actor] == "Character" then
            -- AddPassive before the stats of a CreateAt character initialize leaves
            -- two Passive entities and every boost twice.
            local polls = 0
            readiness = function()
                polls = polls + 1
                if polls == 1 or Osi.Exists(actor) ~= 1 then return false end
                return (tonumber(Osi.GetLevel(actor)) or 0) >= 1 and (tonumber(Osi.GetAbility(actor, "Constitution")) or 0) > 0
                    or (polls - 1) * POLL_MS >= STATS_WAIT_MS
            end
        end
        if readiness ~= nil then
            -- A caller must supply a read-only predicate appropriate to this actor.
            -- Exists and StatsApplied do not guarantee initialized character stats.
            self:WaitUntil("Actor " .. actor .. " initialization before requirements", readiness, prepareRequirements)
        else
            prepareRequirements()
        end
    end

    function scope:OwnsActor(actor)
        local canonical = EntityIdentity.Canonical(actor)
        return not closed and canonical ~= nil and createdActors[canonical] ~= nil
    end
    function scope:OwnedCharacters()
        local actors = {}
        for created, kind in pairs(closed and {} or createdActors) do
            if kind == "Character" then actors[#actors + 1] = created end
        end
        return actors
    end

    -- Whether BG3 has finished to build every character of this scope. Deleting one before closes the
    -- game (Server/CreatureBuild.lua), and a scenario that fails right after a spawn cannot know, so
    -- the harness asks here before any cleanup starts.
    local births = {}
    function scope:Built()
        local now = Ext.Timer.MonotonicTime()
        for created, born in pairs(births) do
            if not Mods.BG3InGameHarness.CreatureBuild.Settled(created, now - born) then return false end
        end
        return true
    end

    function scope:SpawnNear(actor, options)
        requireOpen()
        actor = requireActor(actor)
        if type(options) ~= "table" then
            error("Runtime fixture spawn options must be a table")
        end
        local entityKind = options.EntityKind
        if entityKind == nil then entityKind = "Character" end
        if entityKind ~= "Character" and entityKind ~= "Item" then
            error("Runtime fixture entity kind must be Character or Item")
        end
        local template = requireActor(options.Template)
        local boundedSearch = options.CandidateOffsets ~= nil
        if boundedSearch and (options.Offset ~= nil or type(options.CandidateOffsets) ~= "table"
            or type(context.GetDeadlineEpochMs) ~= "function") then
            error("Runtime fixture candidate search requires offsets, an active deadline and no single Offset")
        end
        local place = placement(options, 1)
        local function requireSearchActive()
            requireOpen()
            if boundedSearch then
                local deadline = context:GetDeadlineEpochMs()
                if not isFinite(deadline) or deadline <= 0 then error("Runtime fixture candidate search has no active deadline") end
            end
        end
        requireSearchActive()
        local x, y, z = Osi.GetPosition(actor)
        if not isFinite(x) or not isFinite(y) or not isFinite(z) then
            error("Runtime fixture cannot read the anchor position")
        end
        local target, rejected, index = findPlace(place, { x, y, z }, {}, actor, requireSearchActive)
        if target == nil then error("Runtime fixture could not find a valid spawn position within radius "
            .. place.Radius .. " after " .. #place.Offsets .. " candidates: " .. table.concat(rejected, "; ")) end
        if #rejected > 0 then
            pcall(Ext.Utils.Print, string.format("[BG3 In-Game Harness fixture spawn] candidate %d used at %.2f, %.2f, %.2f; rejected %s",
                index, target[1], target[2], target[3], table.concat(rejected, "; ")))
        end
        local targetX, targetY, targetZ = target[1], target[2], target[3]
        requireSearchActive()
        local spawned = Osi.CreateAt(template, targetX, targetY, targetZ, 1, 0, "")
        local created = EntityIdentity.Canonical(spawned)
        if created == nil or created == NULL_UUID or created == actor
            or createdActors[created] then
            error("Runtime fixture did not receive a new temporary actor UUID")
        end
        createdActors[created] = entityKind
        remember("delete temporary actor " .. created, function()
            if entityKind == "Item" then
                local exists = Osi.Exists(created)
                if exists == 0 then return end
                if exists ~= 1 or Osi.IsItem(created) ~= 1 or Osi.IsCharacter(created) ~= 0 then
                    error("Runtime fixture cannot confirm its created item before deletion")
                end
                Osi.RequestDelete(created)
            else
                -- Built by now: the cleanup waited for scope:Built().
                Osi.RequestDeleteTemporary(created)
            end
        end)
        if entityKind == "Character" then births[created] = Ext.Timer.MonotonicTime() end
        return created
    end

    function scope:Boost(actor, boosts, source, owner)
        requireOpen()
        actor = requireActor(actor)
        owner = requireActor(owner)
        if type(boosts) ~= "string" or #boosts > 4096 or not boosts:match("%S")
            or type(source) ~= "string" or #source > 256
            or not source:match("^[%w_]+$") then
            error("Runtime fixture boosts require a nonempty definition and source identifier")
        end
        lend(actor, { Boosts = boosts })
        remember("remove boosts from " .. actor, function()
            Osi.RemoveBoosts(actor, boosts, 0, source, owner)
        end)
        Osi.AddBoosts(actor, boosts, source, owner)
        changedAt[actor] = Ext.Timer.MonotonicTime()
    end

    return scope
end

return RuntimeFixture
