local Identity = Mods.BG3InGameHarness.EntityIdentity
local Clock = {}
local TEMPLATE = 'fd7f2707-8f86-4836-bda8-e0db99c389cc'
local NEUTRAL = 'cfb709b3-220f-9682-bcfb-6f0d8837462e'
local TEMP = 'TEMPORARILY_HOSTILE'
-- BG3 itself puts this vanilla status on both creatures of a fight that stand in melee reach of each
-- other, as soon as they are enemies, and takes it away when they part. It is no change of a
-- scenario: one that needed a target within reach was refused for it.
local MELEE = 'FLANKED'
local NULL = '00000000-0000-0000-0000-000000000000'
-- Below the harness's 5000 ms cleanup barrier budget, leaving room to drain.
local CAST_TERMINAL_MS = 3000
local RETURN_MS = 4000
-- How long the cleanup of a failed run waits for a cast that nobody asked for, such as one that
-- BG3's own AI gives the NPC in its turn.
local STRAY_CAST_MS = 4000
-- HostLoans.WoundedStatus follows from the hit points, which a validator compares by themselves, and a
-- rules mod adds and takes it some ticks after them. No validator sees it on any actor while the run
-- lasts, nor the marks of HostLoans.MarkPattern.
-- How long the NPC has to stay unchanged before its preparation goes on.
local NPC_STEADY_MS = 600
local SUMMON_CAST_MS = 6000
local BOUNDARY_MS, NPC_BOUNDARY_MS = 600, 200
-- FindValidPosition and the floor differed by 0.34 m, so a height is looser than a place.
local GROUND_TOLERANCE, GROUND_HEIGHT = 0.25, 1
local UNBUDGETED = { ['terminal-error'] = true, ['cast-terminal-wait'] = true, ['cast-terminal-settled'] = true,
    ['concentration-rejected'] = true, ['host-baseline-difference'] = true, ['npc-baseline-difference'] = true,
    ['owned-summon-enrolled'] = true, ['owned-summon-built'] = true }
local active
local installed, registered = false, false
local function renewedIds() return Mods.BG3InGameHarness.CombatHostStatuses.Renewed end
local function need(v, message) if not v then error('Combat clock: ' .. message) end return v end
local function finite(v) return type(v) == 'number' and v == v and math.abs(v) < math.huge end
local function uuid(v) local id = Identity.Canonical(v); return id ~= NULL and id or nil end
local function flag(v, label) need(v == 0 or v == 1, label .. ' unavailable'); return v end
local function boolean(v, label) need(type(v) == 'boolean', label .. ' unavailable'); return v end
local function same(a, b)
    if type(a) ~= 'table' then return a == b end
    if type(b) ~= 'table' then return false end
    for k, v in pairs(a) do if not same(v, b[k]) then return false end end
    for k in pairs(b) do if a[k] == nil then return false end end
    return true
end
-- These inputs are already copied mechanical snapshots, never native proxies.
-- Diagnostic truncation or serialization must not change the baseline guard.
local function baselineDiagnostic(before, current)
    local function bounded(value)
        local report = { State = value == nil and 'absent' or 'present', Complete = true, Visited = 0, Truncated = {} }
        local function copy(v, path, depth)
            report.Visited = report.Visited + 1
            if report.Visited > 256 or depth > 8 then
                report.Complete = false
                if #report.Truncated < 8 then report.Truncated[#report.Truncated + 1] = path:sub(1,192) end
                return nil
            end
            if type(v) == 'string' then
                if #v > 96 then report.Complete = false end
                return v:sub(1,96)
            elseif type(v) ~= 'table' then return v end
            local result = {}
            for key, item in pairs(v) do
                result[key] = copy(item, path .. '.' .. tostring(key), depth + 1)
                if report.Visited > 256 then break end
            end
            return result
        end
        report.Value = copy(value, '', 0); return report
    end
    local differences = { Complete = true, Visited = 0, Entries = {} }
    local function describe(v)
        local row = { State = v == nil and 'absent' or 'present', Type = type(v) }
        if type(v) == 'table' then
            row.Fields = 0; for _ in pairs(v) do row.Fields = row.Fields + 1; if row.Fields >= 256 then row.Bounded = true; break end end
        elseif type(v) == 'string' then row.Value = v:sub(1,96); row.Truncated = #v > 96
        else row.Value = v end
        return row
    end
    local function visit(a, b, path, depth)
        differences.Visited = differences.Visited + 1
        if differences.Visited > 1024 or depth > 8 then differences.Complete = false; return end
        if type(a) == 'table' and type(b) == 'table' then
            local keys, seen = {}, {}
            for key in pairs(a) do keys[#keys + 1] = key; seen[key] = true end
            for key in pairs(b) do if not seen[key] then keys[#keys + 1] = key end end
            table.sort(keys, function(x,y) return tostring(x) < tostring(y) end)
            for _, key in ipairs(keys) do
                visit(a[key], b[key], path == '' and tostring(key) or path .. '.' .. tostring(key), depth + 1)
                if differences.Visited > 1024 then break end
            end
        elseif a ~= b then
            if #differences.Entries >= 16 then differences.Complete = false; return end
            differences.Entries[#differences.Entries + 1] = { Path = path:sub(1,192), Before = describe(a), Current = describe(b) }
        end
    end
    visit(before, current, '', 0)
    return { Before = bounded(before), Current = bounded(current), Differences = differences }
end
-- The statuses of a snapshot without the MELEE mark, unless its baseline already had it.
local function unmarked(current, before)
    if not current or not before then return current, false end
    for _, row in ipairs(before.Statuses) do if row.Id == MELEE then return current, false end end
    local result, marked = {}, false
    for key, value in pairs(current) do result[key] = value end
    result.Statuses = {}
    for _, row in ipairs(current.Statuses) do
        if row.Id == MELEE then marked = true else result.Statuses[#result.Statuses + 1] = row end
    end
    return result, marked
end
-- The snapshot without the wounded status and the marks of the author's own passives.
local function unwounded(snapshot)
    if not snapshot then return snapshot end
    local result = {}
    for key, value in pairs(snapshot) do result[key] = value end
    result.Statuses = {}
    for _, row in ipairs(snapshot.Statuses) do
        if row.Id ~= Mods.BG3InGameHarness.HostLoans.WoundedStatus and not Mods.BG3InGameHarness.HostLoans.IsMark(row.Id) then result.Statuses[#result.Statuses + 1] = row end
    end
    return result
end
-- The snapshot with its renewed statuses under the handle they had before, or nil if none changed.
-- One that is gone, new or doubled keeps the difference.
local function renewed(current, before)
    local function handles(rows)
        local result = {}
        for _, row in ipairs(rows) do
            if renewedIds()[row.Id] then result[row.Id] = result[row.Id] and 'several' or row.Handle end
        end
        return result
    end
    local now, base, result, changed = handles(current.Statuses), handles(before.Statuses), {}, false
    for key, value in pairs(current) do result[key] = value end
    result.Statuses = {}
    for index, row in ipairs(current.Statuses) do
        local old, new = base[row.Id], now[row.Id]
        if old and old ~= 'several' and new ~= 'several' and old ~= new then
            changed = true
            local copied = {}; for key, value in pairs(row) do copied[key] = value end
            copied.Handle = old; row = copied
        end
        result.Statuses[index] = row
    end
    table.sort(result.Statuses, function(a, b) return a.Handle < b.Handle end)
    return changed and result or nil
end
-- The rows of one list of statuses that the other lacks. One new row shifts every later one, so
-- they are compared by instance.
local function missing(rows, other)
    local known, result = {}, {}
    for _, row in ipairs(other) do known[row.Id .. '|' .. tostring(row.Handle)] = true end
    for _, row in ipairs(rows) do
        if not known[row.Id .. '|' .. tostring(row.Handle)] and #result < 16 then result[#result + 1] = row.Id end
    end
    return result
end
-- What changed in an actor, in one short line for the error that ends the run.
local function changes(who, before, current)
    local parts = {}
    local function visit(a, b, path)
        if #parts >= 8 or same(a, b) then return end
        if path == '.Statuses' and type(a) == 'table' and type(b) == 'table' then
            for _, id in ipairs(missing(b, a)) do parts[#parts + 1] = '+' .. id end
            for _, id in ipairs(missing(a, b)) do parts[#parts + 1] = '-' .. id end
        elseif type(a) == 'table' and type(b) == 'table' then
            local keys = {}
            for key in pairs(a) do keys[#keys + 1] = key end
            for key in pairs(b) do if a[key] == nil then keys[#keys + 1] = key end end
            table.sort(keys, function(x, y) return tostring(x) < tostring(y) end)
            for _, key in ipairs(keys) do visit(a[key], b[key], path .. '.' .. tostring(key)) end
        else parts[#parts + 1] = path:sub(2) .. ' ' .. (type(a) == 'table' and 'table' or tostring(a)) .. ' to ' .. (type(b) == 'table' and 'table' or tostring(b)) end
    end
    visit(before, current, '')
    return #parts > 0 and '; ' .. who .. ' changed: ' .. table.concat(parts, ', '):sub(1, 400) or ''
end
-- Prepare(ready) returns a copied host/NPC snapshot after neutral preparation.
-- It waits first until what the fixture lent to the host is published, so a scenario lends and calls it.
-- After the cleanup it settles that loan (HostLoans.lua): the validator then sees, in the phase
-- 'after-cleanup', a HostBefore without anything lent.
-- Enter(ready) and Advance(token, ready) return a private token and copied turn
-- information only after native calls return and complete captures validate.
-- Withdraw(token, ready) returns the copied ledger after the owned combat drains;
-- the caller retains responsibility for its assertions and context:Finish().
-- Each token authorizes one operation. RoundEvidence is diagnostic only.
-- ValidateActors receives Host/NPC and HostBefore/NPCBefore plus a phase string;
-- NPC excludes the clock's tracked TEMP instance, and no actor shows the MELEE mark that the fight
-- put on it. The host keeps the handles of its baseline for the rows of CombatHostStatuses.Renewed
-- that BG3 only renews (HostStatuses.Renewal): one that comes, goes or stays double is shown. HostRenewals = true
-- shows every renewal, for a consumer that judges and records them with its own Reapplied tracker.
-- ValidateActivity receives a copied actor/event and current turn information when a token is available.
-- Both validators receive plain copies and must return true exactly. They
-- cannot override identity, ownership, membership, turn or cleanup guards.
-- MaxHandoffs defaults to one and may be eight. A status that lasts until the end of
-- the next turn needs up to three, and one of four source turns needs eight: the
-- four host ends that spend it and the NPC end after each. Round item callbacks are admitted only within
-- those extra consumers' owned advance requests.
-- Casting needs the current host token and explicit activity validation; its
-- targets may only be the owned NPC, the host or a consumer's CastTarget.
-- NPCCasts = true also admits the owned NPC's cast on its own current turn
-- token, and its preparation cast after Prepare and before Enter, which has
-- no token. Both still need explicit activity validation. BG3 closes the turn of
-- an NPC about 470 ms after its start, also when a cast asked for in it has just
-- begun: with NPCTurnEnd that one cast goes on under
-- the token of its turn, in the next actor's, until the consumer calls Advance.
-- Any other cast of the NPC after its turn is still refused.
-- If a failure closes the run while that authorized cast still runs, cleanup
-- waits, bounded, for the same cast's terminal before draining.
-- Concentration is optional too: without it any actor concentration other
-- than the idle sentinel fails, as before. With it, each read of a
-- concentrating actor passes a copied { Actor, Caster, SpellId, Targets }
-- that the consumer must accept with true exactly.
-- Each target row keeps its Target and, when the row has one, its Status
-- handle as a string; a target held without a status (a summoned anchor)
-- reaches the consumer with Status nil.
-- SceneItemTarget is optional too: without it any action or turn of a scene
-- item outside a handoff fails, as before. With it, a scene item that is
-- only the defender of an AttackedBy whose owner and attacker are owned
-- actors, classified at that moment as an item with CanFight 0 in the owned
-- combat before withdrawal, reaches the consumer as a copied { Actor,
-- Combat, Detail } plus the current turn information, and must be accepted
-- with true exactly. A summoned zone anchor receives its aura from the cast
-- this way. The item never acts: any other role
-- of an item, and its turns outside a handoff, still fail. Accepted rows are
-- reported as ItemTargets.
-- Actors sets how many owned actors share the combat: 2 by default, or 3 when
-- a consumer adds one owned actor of its own. That actor
-- registers with Join(actor, ready) after Prepare and before Enter: it exists,
-- is no player, fights, may join, stands in the host's faction, so the clock's
-- single relation makes it the NPC's enemy, and is nobody's enemy yet. The
-- clock never mutates it. Its turns are delivered and handed off like the
-- others'; until every actor has started once the next turn may be any other
-- owned actor, then the observed initiative cycle binds. It may fall to 0 HP;
-- dead, it may leave the combat before withdrawal and later turns skip it.
-- ValidateActors also receives Extras and ExtrasBefore keyed by actor.
-- NativeTurnEnd (three actors only) admits a turn end of that actor that the
-- consumer did not request, when it returns true exactly; it counts toward
-- MaxHandoffs, Advance on the ended token delivers the next turn without an
-- EndTurn and Withdraw refuses it. The host's and the NPC's unrequested ends
-- still fail. NPCTurnEnd = true admits the same for the clock's own NPC, whose AI
-- ends a held turn by itself: after about 700 ms in one run and before 400 ms in
-- another. The scene item that acts next may announce that end too. A consumer
-- holds the turn as long as it needs, reads only while it lasts and calls Advance
-- on its token either way: TurnLasts(token) answers false once the engine ended it.
-- SettledTurns = 'host' delivers each host turn BOUNDARY_MS late. BG3 counts the end of the
-- last turn and the start of this one after their events, so a status of one turn that is
-- applied while they are delivered is already gone (nine of twelve in one run).
-- 'all' also delivers the NPC's NPC_BOUNDARY_MS late, for a status that lands on it in its
-- own turn, and implies NPCTurnEnd: native start ticks trail TurnStarted by up to 150 ms and
-- an idle NPC may be gone before 400. Party lists owned actors the consumer made party members: the
-- host's roster may list them, they never enter its structure, and after
-- cleanup each must be gone or no longer a player.
-- OwnedSummon opts a two-actor clock into one host summon cast. ExpectSummon
-- binds a current host token, prototype, template and ground point after both
-- initial turns. Only a new character whose IsSummon.Summoner is that host may
-- become the third actor. UsingSpell must precede its publication; the same action
-- must finish with CastedSpell in six seconds. The evidence waits until BG3 has
-- built the creature (CreatureBuild.lua). BG3 puts it in the group of its summoner
-- with one point less of initiative and opens its turn at once, beside the host's
-- and before its EnteredCombat, and the user goes on to control it. That one start
-- is admitted; its end belongs to the withdrawal, the only operation left after a
-- summon.
-- ExpectGroundCast(token, { Actor, Spell, Position, Tolerance }) admits one cast at a point
-- of the ground by the actor of the current turn, Tolerance metres around it on the ground
-- plane. Any other cast without an entity target still fails, and the consumer's activity
-- validator still authorizes this one.
-- NPCReady(npc) is optional: it receives a copied snapshot of the NPC while it is prepared and returns
-- true once what a rules mod adds to a new creature is there, such as a pool. Without it the NPC only
-- has to stay unchanged for NPC_STEADY_MS.
function Clock.Create(context, fixture, validators)
    need(registered, 'call CombatTurnClock.Install() from the bootstrap of your mod')
    need(not active, 'another combat clock is active')
    need(type(validators) == 'table' and type(validators.ValidateActors) == 'function'
        and type(validators.ValidateActivity) == 'function', 'two validators required')
    local validateActors, validateActivity = validators.ValidateActors, validators.ValidateActivity
    local validatePosition = validators.ValidatePosition
    need(validatePosition == nil or type(validatePosition) == 'function', 'invalid position validator')
    local maxHandoffs = validators.MaxHandoffs or 1
    -- Optional: a consumer may admit one more owned cast target outside combat.
    -- The cast itself still needs ValidateActivity.
    local castTarget = validators.CastTarget
    need(castTarget == nil or type(castTarget) == 'function', 'invalid cast target validator')
    local npcCasts = validators.NPCCasts
    need(npcCasts == nil or npcCasts == true, 'invalid NPC cast option')
    local validateConcentration = validators.Concentration
    need(validateConcentration == nil or type(validateConcentration) == 'function', 'invalid concentration validator')
    local sceneItemTarget = validators.SceneItemTarget
    need(sceneItemTarget == nil or type(sceneItemTarget) == 'function', 'invalid scene item target validator')
    local count = validators.Actors == nil and 2 or validators.Actors
    need(count == 2 or count == 3, 'invalid actor count')
    local ownedSummon = validators.OwnedSummon
    need(ownedSummon == nil or ownedSummon == true and count == 2, 'invalid owned summon option')
    local nativeTurnEnd = validators.NativeTurnEnd
    need(nativeTurnEnd == nil or type(nativeTurnEnd) == 'function' and count > 2, 'invalid native turn end validator')
    local npcTurnEnd = validators.NPCTurnEnd
    need(npcTurnEnd == nil or npcTurnEnd == true, 'invalid NPC turn end option')
    local hostRenewals = validators.HostRenewals
    need(hostRenewals == nil or hostRenewals == true, 'invalid host renewals option')
    local npcReady = validators.NPCReady
    need(npcReady == nil or type(npcReady) == 'function', 'invalid NPC readiness check')
    local settledTurns = validators.SettledTurns
    need(settledTurns == nil or settledTurns == 'host' or settledTurns == 'all', 'invalid settled turns option')
    npcTurnEnd = npcTurnEnd or settledTurns == 'all'
    need(validators.Party == nil or type(validators.Party) == 'table', 'invalid party allies')
    -- A cast with three handoffs spent 25 owned events: TEMP, the entry and exit of
    -- a shell, the cast and its notices. One handoff keeps its 24. A
    -- third actor adds its entry, exit and two turn events per round.
    local eventBudget = (count > 2 or ownedSummon) and 64 or maxHandoffs > 1 and 48 or 24
    -- Five preparation calls, relation, entry, at most one EndTurn per handoff, the
    -- withdrawal and the relation cleanup: 9 + MaxHandoffs. Up to three
    -- handoffs keep the original twelve; six use fifteen and eight seventeen.
    local callBudget = math.max(12, 9 + maxHandoffs)
    local timeoutMs = validators.TimeoutMs or 12000
    need(type(maxHandoffs) == 'number' and maxHandoffs % 1 == 0 and maxHandoffs >= 1 and maxHandoffs <= 8, 'invalid handoff budget')
    need(type(timeoutMs) == 'number' and timeoutMs % 1 == 0 and timeoutMs >= 12000 and timeoutMs <= 30000, 'invalid timeout budget')
    local clock, currentToken, tokens = {}, nil, {}
    local s = { Host = need(uuid(Osi.GetHostCharacter()), 'host UUID unavailable'), Entered = {}, Left = {},
        Starts = {}, Ends = {}, Calls = {}, Events = {}, Errors = {}, Logs = 0, SceneItems = {}, SceneItemCount = 0, TemporaryHostile = {}, WithdrawalEvents = {},
        CastTerminals = {}, Extras = {}, Extra = {}, ExtrasBefore = {}, Departed = {}, Cycle = {}, NativeEnds = 0, ItemTargets = {}, OpenTurns = {} }
    local allies = {}
    for _, value in pairs(validators.Party or {}) do
        local id = need(uuid(value), 'party ally UUID unavailable')
        need(id ~= s.Host, 'the host cannot be a party ally'); allies[id] = true
    end
    active = s
    local drive, withdraw, temporaryRowDiagnostic, publishTemporaryDiagnostic, turnInfo
    -- Owned actors: the host, the NPC and any joined extra, in that order.
    local function owned(id) return id ~= nil and (id == s.Host or id == s.NPC or s.Extra[id] == true) end
    local function actorList()
        local list = { s.Host }
        if s.NPC then list[#list + 1] = s.NPC end
        for _, id in ipairs(s.Extras) do list[#list + 1] = id end
        return list
    end
    local function dead(id) local ok, value = pcall(Osi.IsDead, id); return ok and value == 1 end
    -- Requested EndTurn calls plus native ends: every handoff the clock opened.
    local function handoffs() return (s.EndRequested or 0) + s.NativeEnds end
    local function endsSettled() return (s.EndCount or 0) == handoffs() end
    -- The next actor once the first round fixed the cycle, skipping an extra
    -- that left or died; nil while the order is still unknown.
    local function expectedNext(actor)
        if #s.Cycle < count then return nil end
        local index
        for position, id in ipairs(s.Cycle) do if id == actor then index = position end end
        if not index then return nil end
        for step = 1, count - 1 do
            local id = s.Cycle[(index + step - 1) % count + 1]
            if not s.Departed[id] and not (s.Extra[id] and dead(id)) then return id end
        end
        return nil
    end
    local function copy(value)
        if type(value) ~= 'table' then return value end
        local result = {}; for key, item in pairs(value) do result[key] = copy(item) end; return result
    end
    local function invalid(message)
        s.Invalid = true
        if #s.Errors < 12 then s.Errors[#s.Errors + 1] = tostring(message):sub(1, 300) end
    end
    local function healthy() need(not s.Invalid, table.concat(s.Errors, '; ')) end
    -- The cleanup of a failed run. It proves nothing more, so it judges nothing more: it only waits
    -- until the world is still and leaves it.
    local function leaving() return s.Closing == true and not s.SuccessRequested end
    local function open() return not s.Closing and context:GetDeadlineEpochMs() ~= nil end
    local function emit(phase, snapshot)
        -- The single terminal diagnostic carries the event ledger that explains
        -- the failure, so the routine budget never suppresses it. Neither does
        -- it suppress the two single cast wait diagnostics of a failed run, nor
        -- the few that name what a validator refused.
        if s.Logs >= 32 and not UNBUDGETED[phase] then return end
        s.Logs = s.Logs + 1
        pcall(function()
            local text = Ext.Json.Stringify({ Module = 'CombatTurnClock', Phase = phase, Sequence = s.Logs, Snapshot = snapshot,
                Calls = s.Calls, Events = s.Events, WithdrawalEvents = s.WithdrawalEvents, Errors = s.Errors, TemporaryHostile = s.TemporaryHostile, Closing = s.Closing == true })
            if type(text) == 'string' and #text <= 65536 then Ext.Utils.Print('[BG3 In-Game Harness combat clock] ' .. text) end
        end)
    end
    local function mutation(name, actor, fn, cleanup)
        need(cleanup or open(), 'mutation after cancellation/deadline')
        need(not s.CallError, 'previous call outcome is ambiguous')
        need(#s.Calls < callBudget, 'call budget exceeded')
        local call = { Name = name, Actor = actor, State = 'requested' }; s.Calls[#s.Calls + 1] = call
        emit('before-call')
        if not cleanup and not open() then call.State = 'not-issued'; error('Combat clock: cancelled before call') end
        s.InCalls = (s.InCalls or 0) + 1
        local ok, err = pcall(fn)
        s.InCalls = s.InCalls - 1
        if not ok then call.State = 'error'; call.Error = tostring(err):sub(1, 300); s.CallError = true; invalid(call.Error)
        else call.State = 'returned' end
        emit('after-call')
        need(ok, call.Error or 'call failed')
    end
    -- Diagnostic only: the rejected read itself, with each target's live
    -- status rows and the status event whose capture read it (nil for a
    -- drive or cleanup capture). terminal-error only carries the last good
    -- capture, which cannot show why concentration was refused.
    local function concentrationRejected(value, accepted, result)
        if (s.ConcentrationRejections or 0) >= 2 then return end
        s.ConcentrationRejections = (s.ConcentrationRejections or 0) + 1
        local live = {}
        for index, target in ipairs(value.Targets) do
            local row = { Target = target.Target, Status = target.Status, Rows = {}, Complete = true }
            local ok, err = pcall(function()
                local e = Ext.Entity.Get(target.Target)
                local statuses = e and e.ServerCharacter and e.ServerCharacter.StatusManager.Statuses
                row.State = statuses == nil and 'absent' or 'present'
                for _, status in pairs(statuses or {}) do
                    if #row.Rows >= 32 then row.Complete = false; break end
                    row.Rows[#row.Rows + 1] = { Id = tostring(status.StatusId), Handle = tostring(status.StatusHandle),
                        RequestDelete = status.RequestDelete == true }
                end
            end)
            if not ok then row.State = 'error'; row.Complete = false; row.Error = tostring(err):sub(1, 200) end
            live[index] = row
        end
        emit('concentration-rejected', { Concentration = copy(value), Accepted = accepted,
            Result = accepted and tostring(result) or tostring(result):sub(1, 300), Live = live,
            StatusEvent = copy(s.CaptureEvent), ClockPhase = s.Phase, Closing = s.Closing == true })
    end
    local function castTargetValue(row, caster, spell)
        local target = uuid(row.Target)
        local expected = s.Summon
        local groundSummon = expected and caster == s.Host and spell == expected.Spell
        local ground = s.Ground
        if ground and (caster ~= ground.Actor or spell ~= ground.Spell) then ground = nil end
        need(not groundSummon or target == nil, 'registered summon cast acquired an entity target')
        need(not ground or target == nil, 'registered ground cast acquired an entity target')
        if target then
            need(owned(target) or castTarget ~= nil and castTarget(target) == true,
                'cast target is not an owned actor')
            return target
        end
        need((groundSummon or ground) and row.Position ~= nil,
            'cast ground target not registered')
        local position = {}
        if ground then
            for index = 1, 3 do position[index] = need(finite(row.Position[index]) and row.Position[index], 'ground cast point unreadable') end
            local dx, dz = position[1] - ground.Position[1], position[3] - ground.Position[3]
            need(math.sqrt(dx * dx + dz * dz) <= ground.Tolerance and math.abs(position[2] - ground.Position[2]) <= GROUND_HEIGHT,
                ('ground cast point %.2f %.2f %.2f differs from the registered %.2f %.2f %.2f'):format(position[1], position[2], position[3],
                    table.unpack(ground.Position)))
            return { Position = position }
        end
        for index = 1, 3 do
            local value = row.Position[index]
            need(finite(value) and math.abs(value - expected.Position[index]) <= 0.05, 'summon cast ground point changed')
            position[index] = value
        end
        return { Position = position }
    end
    -- The story lists the summon in the party in its first tick, and whether its IsSummon is there by
    -- then is not measured. SummonEvidence still demands the link in time.
    local function arriving(id)
        local expected = s.Summon
        return expected ~= nil and expected.Action ~= nil and expected.Actor == nil and uuid(Osi.GetTemplate(id)) == expected.Template
    end
    local function actor(id, host, extra)
        need(Osi.Exists(id) == 1, 'actor disappeared')
        local e = need(Ext.Entity.Get(id), 'actor entity unavailable')
        local h, c = need(e.Health, 'Health unavailable'), need(e.ServerCharacter, 'ServerCharacter unavailable')
        local v = { Actor = id, Player = flag(Osi.IsPlayer(id), 'Player'), Controlled = flag(Osi.IsControlled(id), 'Controlled'),
            Faction = need(uuid(Osi.GetFaction(id)), 'Faction unavailable'),
            Dead = boolean(c.Dead, 'Dead'), InDialog = boolean(c.InDialog, 'InDialog'), ReservedForDialog = boolean(c.ReservedForDialog, 'ReservedForDialog'),
            Casting = e.SpellCastIsCasting ~= nil,
            Health = { h.Hp, h.MaxHp, h.TemporaryHp, h.MaxTemporaryHp }, Resources = {}, Statuses = {} }
        if v.Casting and not leaving() then
            local record = currentToken and tokens[currentToken]
            -- A joined extra casts only on its own current turn, as the host does.
            local turnCast = record and not record.Used and not record.NativeEnded
                and (id == s.Host or npcCasts and id == s.NPC or s.Extra[id] == true) and record.Actor == id
                and not s.Operation and not s.Closing and record.Sequence == s.StartSequence
            local preparationCast = npcCasts and id == s.NPC and s.Prepared and not s.EntryWindow and not s.Operation and not s.Closing
            local reference = need(e.SpellCastIsCasting.Cast, 'cast reference unavailable')
            -- The one cast of a turn that BG3 closed under it: the cast seen in that turn, or the first one after it.
            local closed = record and not record.Used and record.NativeEnded and npcCasts and id == s.NPC and record.Actor == id
                and not s.Operation and not s.Closing
            turnCast = turnCast or closed and (s.CastToken ~= currentToken or s.Cast.Reference == tostring(reference))
            need(turnCast or preparationCast, ('actor already casting outside current host turn: %s%s'):format(id,
                closed and ', a second cast after BG3 closed its turn' or ''))
            local native = need(Ext.Entity.Get(reference), 'cast entity unavailable')
            local cast = need(native.SpellCastState, 'cast state unavailable')
            local value = { Reference = tostring(reference), Caster = need(uuid(cast.Caster), 'cast caster unavailable'), SpellId = {}, Targets = {} }
            need(value.Caster == id, 'cast caster differs from current host')
            for _, key in ipairs({ 'Prototype', 'OriginatorPrototype', 'SourceType', 'Source', 'ProgressionSource' }) do
                value.SpellId[key] = tostring(need(cast.SpellId and cast.SpellId[key], 'cast SpellId field unavailable'))
            end
            value.Action = need(native.ServerSpellCastState, 'server cast state unavailable').StoryActionId
            need(finite(value.Action) and value.Action >= 0 and value.Action % 1 == 0, 'cast action unavailable')
            for _, row in pairs(need(cast.Targets, 'cast targets unavailable')) do
                need(#value.Targets < 8, 'cast targets exceed budget')
                -- A host Shout targets the host itself, and a consumer
                -- may own extra targets through CastTarget; the consumer's activity
                -- validator still authorizes every cast.
                value.Targets[#value.Targets + 1] = castTargetValue(row, id, value.SpellId.Prototype)
            end
            if s.Summon and id == s.Host and value.SpellId.Prototype == s.Summon.Spell then
                need(#value.Targets == 1, 'registered summon requires exactly one ground target')
            end
            local ground = s.Ground
            if ground and id == ground.Actor and value.SpellId.Prototype == ground.Spell then
                need(#value.Targets == 1 and (ground.Reference or value.Reference) == value.Reference,
                    'registered ground cast admits one cast at one point')
                ground.Reference = value.Reference
            end
            local accepted, result = pcall(validateActivity, copy({ Actor = id, Combat = s.Combat,
                Detail = { NativeEvent = 'SpellCastIsCasting', Cast = value } }), turnCast and turnInfo(record) or nil)
            need(accepted and result == true, accepted and ('cast not authorized by consumer: %s of %s, turn %s of %s'):format(
                value.SpellId.Prototype, id, turnCast and record.ActorOrdinal or 'none', turnCast and record.Actor or 'nobody') or tostring(result))
            -- Bookkeeping for the failure-path cast wait only; it authorizes nothing.
            local known = s.Cast
            if not known or s.CastToken ~= currentToken or known.Reference ~= value.Reference then
                s.Cast, s.CastToken = copy(value), currentToken
            elseif known.Action == 0 then known.Action = value.Action end
        end
        if e.Concentration then
            local spell = need(e.Concentration.SpellId, 'concentration SpellId unavailable')
            local idle = tostring(spell.Prototype) == '' and tostring(spell.OriginatorPrototype) == '' and tostring(spell.SourceType) == 'Sentinel'
            local targets = {}
            for _, row in pairs(need(e.Concentration.Targets, 'concentration targets unavailable')) do
                need(validateConcentration ~= nil, 'actor already concentrating')
                need(#targets < 8, 'concentration targets exceed budget')
                -- A target held without a status, such as a summoned anchor, has a null
                -- ComponentHandle, which SE reads as nil.
                local status = row.Status
                targets[#targets + 1] = { Target = need(uuid(row.Target), 'concentration target unavailable'),
                    Status = status ~= nil and tostring(status) or nil }
            end
            if not idle or #targets > 0 then
                need(validateConcentration ~= nil, 'actor already concentrating')
                local value = { Actor = id, Caster = need(uuid(e.Concentration.Caster), 'concentration caster unavailable'), SpellId = {}, Targets = targets }
                for _, key in ipairs({ 'Prototype', 'OriginatorPrototype', 'SourceType', 'Source', 'ProgressionSource' }) do
                    value.SpellId[key] = tostring(need(spell[key], 'concentration SpellId field unavailable'))
                end
                local accepted, result = pcall(validateConcentration, copy(value))
                if not accepted or result ~= true then pcall(concentrationRejected, value, accepted, result) end
                need(accepted and result == true, accepted and 'concentration not authorized by consumer' or tostring(result))
            end
        end
        for index = 1, 4 do
            local n = v.Health[index]; need(finite(n) and n >= 0, 'invalid health field ' .. index)
        end
        -- Only a joined extra may stand at 0 HP: downed, or dead after its save. A run whose own NPC
        -- fell is over, but its cleanup still has to read it to take it away. The NPC has 1 hit point:
        -- a consumer that hurts it raises its maximum first.
        need(#v.Health == 4 and v.Health[2] >= v.Health[1], 'invalid health shape')
        need(v.Health[1] > 0 or extra == true or id == s.NPC and leaving(),
            ('invalid health shape: the %s is at 0 of %s hit points'):format(host and 'host' or 'NPC', v.Health[2]))
        local x, y, z = Osi.GetPosition(id); need(finite(x) and finite(y) and finite(z), 'position unavailable'); v.Position = { x, y, z }
        local count = 0
        for resource, rows in pairs(need(need(e.ActionResources, 'resources unavailable').Resources, 'resource map unavailable')) do
            count = count + 1; need(count <= 128, 'resource budget exceeded')
            local key = need(uuid(resource), 'resource key unreadable'); local values, levels, n = {}, {}, 0
            for _, row in pairs(rows) do
                n = n + 1; need(n <= 16, 'resource row budget exceeded')
                need(uuid(row.ResourceUUID) == key and finite(row.Level) and row.Level >= 0 and row.Level % 1 == 0 and not levels[row.Level], 'resource identity invalid')
                need(finite(row.Amount) and finite(row.MaxAmount) and row.Amount >= 0 and row.MaxAmount >= row.Amount, 'resource value invalid')
                levels[row.Level] = true; values[#values + 1] = { Level = row.Level, Amount = row.Amount, MaxAmount = row.MaxAmount }
            end
            table.sort(values, function(a,b) return a.Level < b.Level end); v.Resources[key] = values
        end
        local n, temporary, temporaryCount = 0, {}, 0
        for _, status in pairs(need(need(c.StatusManager, 'status manager unavailable').Statuses, 'statuses unavailable')) do
            n = n + 1; need(n <= 256, 'status budget exceeded')
            if id == s.NPC and status.StatusId == TEMP then
                temporaryCount = temporaryCount + 1
                if #temporary < 2 then temporary[#temporary + 1] = temporaryRowDiagnostic(status) end
            end
            local entry = { Id = status.StatusId, Handle = tostring(status.StatusHandle), Owner = uuid(status.Owner) }
            need(type(entry.Id) == 'string' and #entry.Id > 0 and status.StatusHandle ~= nil and entry.Owner == id, 'status identity unavailable')
            if entry.Id == TEMP and id == s.NPC then
                need(finite(status.StatusHandle) and math.type(status.StatusHandle) == 'integer' and status.StatusHandle ~= 0, 'temporary hostility handle invalid')
            end
            v.Statuses[#v.Statuses + 1] = entry
        end
        if id == s.NPC then pcall(publishTemporaryDiagnostic, temporary, n, temporaryCount) end
        table.sort(v.Statuses, function(a,b) return a.Handle < b.Handle end)
        if host then
            v.CanFight = flag(Osi.CanFight(id), 'host CanFight')
            v.CanJoin = flag(Osi.CanJoinCombat(id), 'host CanJoinCombat')
            v.Host = need(uuid(Osi.GetHostCharacter()), 'host identity unavailable'); v.User = Osi.GetReservedUserID(id)
            need(finite(v.User) and v.User > 0, 'host user unavailable')
            v.Party = flag(Osi.IsPartyMember(id, 1), 'host party'); v.Roster = {}
            local seen, players, rows = {}, 0, 0
            for _, row in pairs(need(Osi.DB_PartyMembers:Get(nil), 'roster unavailable')) do
                rows = rows + 1; need(rows <= 32, 'roster budget exceeded')
                local member = need(uuid(row[1]), 'roster UUID unavailable'); need(not seen[member], 'duplicate roster member'); seen[member] = true
                -- A declared owned ally never enters the host's structure.
                if not allies[member] and not arriving(member) then
                    local player = flag(Osi.IsPlayer(member), 'roster player'); players = players + player
                    v.Roster[#v.Roster + 1] = { Actor = member, Player = player, Party = flag(Osi.IsPartyMember(member, 1), 'roster party'), WithHost = flag(Osi.IsInPartyWith(member, id), 'party relation') }
                end
            end
            need(seen[id] and players == 1, 'host must be sole Player in roster')
            table.sort(v.Roster, function(a,b) return a.Actor < b.Actor end)
            local xp = need(e.Experience, 'Experience unavailable'); v.XP = {}
            for _, key in ipairs({ 'CurrentLevelExperience', 'NextLevelExperience', 'TotalExperience' }) do
                local value = xp[key]; need(finite(value) and value >= 0 and value % 1 == 0, 'XP unavailable'); v.XP[key] = value
            end
        end
        return v
    end
    -- BG3 and a rules mod go on adding pools and statuses to a new creature for some ticks. Its
    -- baseline is claimed only once nothing of it has changed for a while and the author agrees.
    local function npcSteady(snapshot)
        local now = Ext.Timer.MonotonicTime()
        if not s.Steady or not same(s.Steady.Snapshot, snapshot) then s.Steady = { Snapshot = snapshot, Since = now } end
        return now - s.Steady.Since >= NPC_STEADY_MS
    end
    local function npcAccepted(snapshot) return npcReady == nil or npcReady(copy(snapshot)) == true end
    local function classifyParticipant(id)
        local function query(fn, convert)
            local ok, raw = pcall(fn, id)
            local row = { State = not ok and 'error' or raw == nil and 'absent' or 'present', Type = type(raw) }
            if not ok then row.Error = tostring(raw):sub(1,200)
            elseif raw ~= nil then
                local converted, value = pcall(convert, raw)
                if not converted then row.State = 'error'; row.Error = tostring(value):sub(1,200)
                elseif value == nil then row.State = 'invalid'
                else row.Value = value end
            end
            return row
        end
        local function bit(v) if v == 0 or v == 1 then return v end end
        return { Actor = id, IsCharacter = query(Osi.IsCharacter, bit), IsItem = query(Osi.IsItem, bit),
            CanFight = query(Osi.CanFight, bit), CombatGuid = query(Osi.CombatGetGuidFor, uuid) }
    end
    local function diagnosticValue(fn, identity)
        local ok, value = pcall(fn)
        local result = { State = not ok and 'error' or value == nil and 'absent' or 'present', Type = type(value) }
        local function text(raw)
            local good, rendered = pcall(tostring, raw)
            return good and rendered:sub(1,256) or '<unreadable>'
        end
        if not ok then result.Error = text(value)
        elseif value ~= nil then
            if identity then
                local good, id = pcall(Identity.Canonical, value)
                if not good then result.State = 'error'; result.Error = text(id)
                elseif id then result.Value = id else result.State = 'invalid'; result.Text = text(value) end
            elseif type(value) == 'string' then result.Value = value:sub(1,256); result.Truncated = #value > 256
            elseif type(value) == 'boolean' or finite(value) then result.Value = value
            else result.Text = text(value) end
        end
        return result
    end
    local function diagnosticRows(fn, limit, convert)
        local result = { State = 'absent', Complete = false, Rows = {} }
        local ok, err = pcall(function()
            local values = fn(); if values == nil then return end
            result.State = 'present'; result.Complete = true
            for key, value in pairs(values) do
                if #result.Rows == limit then result.Complete = false; result.Truncated = true; break end
                local good, row = pcall(convert, value, key)
                if not good then result.Complete = false; row = { Error = diagnosticValue(function() error(row) end) } end
                result.Rows[#result.Rows + 1] = row
            end
        end)
        if not ok then result.State = 'error'; result.Complete = false; result.Error = diagnosticValue(function() error(err) end) end
        return result
    end
    temporaryRowDiagnostic = function(status)
        local row = {}
        for _, key in ipairs({ 'StatusId', 'StatusHandle', 'Started', 'RequestDelete', 'RequestDeleteAtTurnEnd', 'ForceFailStatus' }) do
            row[key] = diagnosticValue(function() return status[key] end)
        end
        row.Owner = diagnosticValue(function() return status.Owner end, true)
        return row
    end
    publishTemporaryDiagnostic = function(rows, scanned, count)
        local row = { Actor = s.NPC, Rows = rows, Scanned = scanned, Count = count, Complete = count <= 2, Truncated = count > 2,
            HasActiveStatus = diagnosticValue(function() return Osi.HasActiveStatus(s.NPC, TEMP) end),
            HasAppliedStatus = diagnosticValue(function() return Osi.HasAppliedStatus(s.NPC, TEMP) end) }
        if same(s.LastTemporaryDiagnostic, row) then return end
        s.LastTemporaryDiagnostic = row
        if (s.TemporaryDiagnosticCount or 0) >= 8 then return end
        s.TemporaryDiagnosticCount = (s.TemporaryDiagnosticCount or 0) + 1
        local ok = pcall(function()
            local text = Ext.Json.Stringify({ Module = 'CombatTurnClock', Phase = 'temporary-hostility-before-comparison', Snapshot = row })
            need(type(text) == 'string' and #text <= 8192, 'temporary hostility diagnostic exceeds budget')
            Ext.Utils.Print('[BG3 In-Game Harness combat clock] ' .. text)
        end)
        if not ok then pcall(Ext.Utils.Print, '[BG3 In-Game Harness combat clock] temporary-hostility actor=' .. s.NPC .. ' rows=' .. #rows .. ' detail-unavailable') end
    end
    -- Script Extender v33 renamed Groups to CurrentGroups, and a name it lacks raises.
    local function places(order)
        local ok, groups = pcall(function() return order.CurrentGroups end)
        if ok and groups ~= nil then return groups end
        return order.Groups
    end
    local function orderDiagnostic()
        return diagnosticRows(function() return Ext.Entity.GetAllEntitiesWithComponent('CombatState') end, 8, function(entity)
            local row = { Guid = diagnosticValue(function() return entity.CombatState.MyGuid end, true) }
            row.Initiatives = diagnosticRows(function() return entity.CombatState.Initiatives end, 16, function(initiative, handle)
                return { Actor = diagnosticValue(function() return handle end, true), Initiative = diagnosticValue(function() return initiative end) }
            end)
            row.Groups = diagnosticRows(function() return entity.TurnOrder and places(entity.TurnOrder) end, 8, function(group)
                local plain = {}
                for _, key in ipairs({ 'Team', 'Participant', 'Initiative', 'Round', 'IsPlayer' }) do
                    plain[key] = diagnosticValue(function() return group[key] end)
                end
                plain.Members = diagnosticRows(function() return group.Members end, 16, function(member)
                    return { Actor = diagnosticValue(function() return member.Entity end, true), Initiative = diagnosticValue(function() return member.Initiative end) }
                end)
                return plain
            end)
            return row
        end)
    end
    s.RecordNativeEvent = function(name, who, guid, detail)
        if (s.EventDiagnosticCount or 0) >= 8 then return end
        s.EventDiagnosticCount = (s.EventDiagnosticCount or 0) + 1
        local row = { NativeEvent = name, Actor = diagnosticValue(function() return who end, true),
            CombatArgument = diagnosticValue(function() return guid end, true), ExpectedCombat = s.Combat,
            EntryWindow = s.EntryWindow == true, WithdrawRequested = s.WithdrawRequested == true,
            Closing = s.Closing == true, Fields = {} }
        for _, key in ipairs({ 'Role', 'Spell', 'SpellType', 'SpellElement', 'Action', 'Defender', 'Owner', 'Attacker', 'DamageType', 'Amount', 'Cause', 'Status', 'Causee' }) do
            row.Fields[key] = diagnosticValue(function() return detail and detail[key] end)
        end
        row.Classification = classifyParticipant(who)
        row.Order = orderDiagnostic()
        row.Capabilities = {}
        for _, id in ipairs(actorList()) do
            local actorRow = { Actor = id, CanFight = diagnosticValue(function() return Osi.CanFight(id) end),
                CanJoin = diagnosticValue(function() return Osi.CanJoinCombat(id) end), Flags = {} }
            for _, key in ipairs({ 'IsActiveCombatTurn', 'IsInCombat_M', 'CanActInCombat', 'TurnActionsCompleted', 'RequestedEndTurn', 'Removed' }) do
                actorRow.Flags[key] = diagnosticValue(function() local e = Ext.Entity.Get(id); return e and e.TurnBased and e.TurnBased[key] end)
            end
            row.Capabilities[#row.Capabilities + 1] = actorRow
        end
        s.LastNativeEvent = row
        local function publish(snapshot)
            local text = Ext.Json.Stringify({ Module = 'CombatTurnClock', Phase = 'native-event-before-validation', Snapshot = snapshot })
            if type(text) ~= 'string' or #text > 32768 then return false end
            Ext.Utils.Print('[BG3 In-Game Harness combat clock] ' .. text); return true
        end
        local ok, published = pcall(publish, row)
        if not ok or not published then
            local reduced = { DetailOmitted = true, NativeEvent = row.NativeEvent, Actor = row.Actor,
                CombatArgument = row.CombatArgument, ExpectedCombat = row.ExpectedCombat, Fields = row.Fields,
                Classification = row.Classification, WithdrawRequested = row.WithdrawRequested, Closing = row.Closing }
            local compactOK, compactPublished = pcall(publish, reduced)
            if not compactOK or not compactPublished then
                pcall(function()
                    local fields = row.Classification
                    Ext.Utils.Print('[BG3 In-Game Harness combat clock] native-event=' .. name .. ' actor=' .. (row.Actor.Value or row.Actor.State)
                        .. ' role=' .. (row.Fields.Role.Value or row.Fields.Role.State) .. ' combat=' .. (s.Combat or 'absent')
                        .. ' character=' .. tostring(fields.IsCharacter.Value or fields.IsCharacter.State)
                        .. ' item=' .. tostring(fields.IsItem.Value or fields.IsItem.State)
                        .. ' fight=' .. tostring(fields.CanFight.Value or fields.CanFight.State) .. ' detail=unavailable')
                end)
            end
        end
    end
    local function pool()
        local result, count = {}, 0
        for _, e in pairs(need(Ext.Entity.GetAllEntitiesWithComponent('CombatState'), 'combat enumeration unavailable')) do
            count = count + 1; need(count <= 8, 'combat enumeration overflow')
            local combat = need(e.CombatState, 'combat state unavailable')
            local row = { Guid = need(uuid(combat.MyGuid), 'combat UUID unavailable'), Narrative = boolean(combat.IsInNarrativeCombat, 'narrative combat'), Participants = {}, Classifications = {}, Actors = {} }
            local seen, n = {}, 0
            for _, handle in pairs(need(combat.Participants, 'combat participants unavailable')) do
                n = n + 1; need(n <= 16, 'participant budget exceeded')
                local id = need(uuid(handle), 'participant identity unavailable'); need(not seen[id], 'duplicate participant'); seen[id] = true
                row.Participants[#row.Participants + 1] = id; row.Classifications[id] = classifyParticipant(id)
            end
            table.sort(row.Participants); result[#result + 1] = row
        end
        need(#result <= 1, 'more than one combat present')
        return result
    end
    local function membership(id)
        local e = need(Ext.Entity.Get(id), 'membership entity unavailable')
        local raw = Osi.CombatGetGuidFor(id)
        local guid = raw ~= nil and need(uuid(raw), 'combat query UUID unreadable') or nil
        local v = { Combat = flag(Osi.IsInCombat(id), 'combat query'), QueryState = raw == nil and 'absent' or 'present', Guid = guid,
            IsInFTB = e.IsInFTB ~= nil, CanFight = flag(Osi.CanFight(id), 'CanFight'), CanJoin = flag(Osi.CanJoinCombat(id), 'CanJoinCombat') }
        -- The Osiris turn event is authoritative here. Publication order of these
        -- corroborating ECS fields relative to that callback is not guaranteed.
        v.TurnBased = {}
        for _, key in ipairs({ 'IsActiveCombatTurn', 'IsInCombat_M', 'RequestedEndTurn' }) do
            local ok, value = pcall(function() return e.TurnBased and e.TurnBased[key] end)
            local row = { State = not ok and 'error' or value == nil and 'absent' or 'present', Type = type(value) }
            if ok and type(value) == 'boolean' then row.Value = value
            elseif not ok then row.Error = tostring(value):sub(1, 200)
            elseif value ~= nil then row.State = 'invalid' end
            v.TurnBased[key] = row
        end
        return v
    end
    local function activity()
        if not s.Combat then return { State = 'not-requested' } end
        local ok, value = pcall(Osi.CombatIsActive, s.Combat)
        local result = { State = not ok and 'error' or value == nil and 'absent' or 'present', Type = type(value) }
        if ok and (value == 0 or value == 1) then result.Value = value
        elseif not ok then result.Error = tostring(value):sub(1, 200)
        elseif value ~= nil then result.State = 'invalid' end
        return result
    end
    local function foreignParticipantDiagnostic(snapshot, combat, id)
        local report = { Guid = combat.Guid, ResolvedUUID = id,
            Reader = 'EntityIdentity.Canonical(CombatState.Participants)', Combats = {}, Independent = {}, Classification = combat.Classifications[id] }
        for _, row in ipairs(snapshot.Combats) do
            local entry = { Guid = row.Guid, Narrative = row.Narrative, Participants = {} }
            for _, member in ipairs(row.Participants) do entry.Participants[#entry.Participants + 1] = member end
            report.Combats[#report.Combats + 1] = entry
        end
        local function read(fn, convert)
            local ok, raw = pcall(fn)
            local value = { State = not ok and 'error' or raw == nil and 'absent' or 'present', Type = type(raw) }
            if not ok then value.Error = tostring(raw):sub(1,200)
            elseif raw ~= nil then
                local converted, plain = pcall(convert, raw)
                if not converted then value.State = 'error'; value.Error = tostring(plain):sub(1,200)
                elseif plain == nil then value.State = 'invalid'
                else value.Value = plain end
            end
            return value
        end
        local fields = report.Independent
        local ok, entity = pcall(Ext.Entity.Get, id)
        fields.Entity = { State = not ok and 'error' or entity == nil and 'absent' or 'present', Type = type(entity) }
        if not ok then fields.Entity.Error = tostring(entity):sub(1,200) end
        fields.UuidComponent = read(function()
            if not ok or not entity then return nil end
            local component = entity.Uuid; return component and component.EntityUuid
        end, uuid)
        local function bit(v) if v == 0 or v == 1 then return v end end
        fields.IsCharacter = read(function() return Osi.IsCharacter(id) end, bit)
        fields.IsPlayer = read(function() return Osi.IsPlayer(id) end, bit)
        fields.Template = read(function() return Osi.GetTemplate(id) end, uuid)
        fields.Position = read(function() local x,y,z = Osi.GetPosition(id); return { x,y,z } end, function(v)
            if finite(v[1]) and finite(v[2]) and finite(v[3]) then return v end
        end)
        fields.CombatGuid = read(function()
            if not ok or not entity then return nil end
            local participant = entity.CombatParticipant
            local member = participant and participant.CombatHandle and Ext.Entity.Get(participant.CombatHandle)
            local state = member and member.CombatState; return state and state.MyGuid
        end, uuid)
        return report
    end
    local function preservedNPC(v)
        local current, count = {}, 0
        for key, value in pairs(v.NPC) do current[key] = value end
        current.Statuses = {}
        for _, row in ipairs(v.NPC.Statuses) do
            if row.Id == TEMP then
                count = count + 1
                need(count == 1 and s.EntryWindow and s.Combat and row.Owner == s.NPC, 'unexpected temporary hostility instance')
                local tracked = s.TemporaryHostile
                need(not tracked.AbsentAfterSeen, 'temporary hostility reappeared')
                if tracked.Handle then need(tracked.Handle == row.Handle, 'temporary hostility instance replaced')
                else
                    need(not s.WithdrawRequested and not tracked.Removed and v.NPCCombat.Combat == 1
                        and v.NPCCombat.Guid == s.Combat, 'temporary hostility outside first turn window')
                    tracked.Handle = row.Handle; tracked.Owner = row.Owner
                end
            else current.Statuses[#current.Statuses + 1] = row end
        end
        s.TemporaryHostile.Present = count == 1
        if count == 0 and s.TemporaryHostile.Handle then
            s.TemporaryHostile.AbsentAfterSeen = true
        end
        return current
    end
    local STRUCTURE = { 'Actor', 'Player', 'Controlled', 'Faction', 'Dead', 'InDialog',
        'ReservedForDialog', 'Position', 'CanFight', 'CanJoin', 'Host', 'User', 'Party', 'Roster', 'XP' }
    -- A joined extra may fall, die and shift as it falls; its consumer judges that.
    local EXTRA_STRUCTURE = { 'Actor', 'Player', 'Controlled', 'Faction', 'InDialog', 'ReservedForDialog' }
    local function structure(current, baseline, label, fields)
        if not baseline then return end
        for _, key in ipairs(fields or STRUCTURE) do
            local equal = same(current[key], baseline[key])
            if not equal and key == 'Position' and validatePosition ~= nil then
                equal = validatePosition(current.Actor, copy(current.Position), copy(baseline.Position), s.Phase) == true
            end
            need(equal, label .. ' structural field changed: ' .. key)
        end
    end
    -- Names what changed in an actor that a validator refused. Two per actor and run.
    local function difference(who, before, current)
        s.BaselineDifferenceLogs = s.BaselineDifferenceLogs or {}
        local count = s.BaselineDifferenceLogs[who] or 0
        if count >= 2 then return end
        s.BaselineDifferenceLogs[who] = count + 1
        local ok, diagnostic = pcall(function()
            local report = baselineDiagnostic(before, current)
            report.Statuses = { Appeared = missing(current.Statuses, before.Statuses), Gone = missing(before.Statuses, current.Statuses) }
            return report
        end)
        if not ok then diagnostic = { State = 'error', Complete = false, Message = tostring(diagnostic):sub(1,256) } end
        emit(who .. '-baseline-difference', diagnostic)
    end
    -- The link is on the summon. In three runs the SummonContainer of the host never listed the creature,
    -- although it was in the party and in the fight.
    local function characterSummons()
        local result = {}
        for _, entity in pairs(need(Ext.Entity.GetAllEntitiesWithComponent('IsSummon'), 'summon enumeration unavailable')) do
            local link, id = entity.IsSummon, uuid(entity)
            if link and id and uuid(link.Summoner) == s.Host and Osi.IsCharacter(id) == 1 then
                need(#result < 16, 'character summon budget exceeded'); result[#result + 1] = id
            end
        end
        return result
    end
    local function enrollSummon()
        local expected = s.Summon
        if not expected then return end
        local candidates = characterSummons()
        need(#candidates <= 1, 'more than one character from registered summon cast')
        if #candidates == 0 then
            need(expected.Actor == nil, 'owned summon disappeared before cleanup'); return
        end
        local id = candidates[1]
        need(expected.Action ~= nil and (expected.Actor ~= nil or not expected.Expired), 'summon published outside registered cast window')
        need(uuid(Osi.GetTemplate(id)) == expected.Template, 'summon template differs')
        need(Osi.IsCharacter(id) == 1 and Osi.IsItem(id) == 0, 'summon is not a character')
        if expected.Actor then need(expected.Actor == id, 'owned summon identity changed'); return end
        need(open() and not s.WithdrawRequested and not owned(id) and not allies[id], 'summon cannot enroll now')
        expected.Actor = id
        s.Extras[#s.Extras + 1] = id; s.Extra[id] = true
        allies[id] = true; count = 3
        emit('owned-summon-enrolled', { Actor=id, Caster=s.Host, Template=expected.Template, Spell=expected.Spell, Action=expected.Action })
    end
    -- True while BG3 still builds the summon: it is owned from its first tick, but its hit points read
    -- -1 of -1 until its stats arrive 76 to 99 ms later, and its statuses
    -- follow. Its state is read, judged and kept as its baseline once that has settled.
    local function building(id)
        local expected = s.Summon
        if not expected or expected.Actor ~= id or expected.Steady then return false end
        local Build, now = Mods.BG3InGameHarness.CreatureBuild, Ext.Timer.MonotonicTime()
        expected.Built = Build.Built(id) and (expected.Built or now) or nil
        if not expected.Built or now - expected.Built < Build.SETTLE_MS then return true end
        local snapshot, member = actor(id, false, true), membership(id)
        need(snapshot.Faction == s.HostBefore.Faction and not snapshot.Dead and not snapshot.InDialog
            and not snapshot.ReservedForDialog, 'summon character not ready')
        need(member.CanFight == 1 and member.CanJoin == 1 and not member.IsInFTB
            and (member.Combat == 0 and member.Guid == nil or member.Combat == 1 and member.Guid == s.Combat),
            'summon combat identity or capability differs')
        s.ExtrasBefore[id], expected.Steady = snapshot, true
        emit('owned-summon-built', { Snapshot = snapshot, Membership = member, HostControlled = Osi.IsControlled(s.Host) })
        return false
    end
    -- From its first turn on the user may control the summon or the host, whichever BG3 selects.
    -- Both are the user's own, so neither reading is a change of the actors.
    local function shareControl(v)
        local id = s.Summon and s.Summon.Actor
        if not id then return end
        v.Host.Controlled = s.HostBefore.Controlled
        if s.ExtrasBefore[id] and v.Extras[id] then v.Extras[id].Controlled = s.ExtrasBefore[id].Controlled end
    end
    local function capture(nativeStatusEvent)
        s.CaptureEvent = nativeStatusEvent
        enrollSummon()
        local v = { Host = actor(s.Host, true), HostCombat = membership(s.Host), Combats = pool(), Activity = activity() }
        if s.HostBefore and not hostRenewals then v.Host.Statuses = s.Renewal:Steady(v.Host.Statuses, s.HostBefore.Statuses, s.Phase) end
        need(Osi.IsInForceTurnBasedMode(s.Host) == 0 and not v.HostCombat.IsInFTB, 'unexpected host FTB')
        for _ in pairs(need(Ext.Entity.GetAllEntitiesWithComponent('FTBZone'), 'FTB enumeration unavailable')) do
            error('Combat clock: unexpected FTB zone')
        end
        if s.NPC then v.NPC = actor(s.NPC, false); v.NPCCombat = membership(s.NPC); need(not v.NPCCombat.IsInFTB, 'unexpected NPC FTB') end
        if #s.Extras > 0 then
            v.Extras, v.ExtraCombat = {}, {}
            for _, id in ipairs(s.Extras) do
                if not building(id) then v.Extras[id] = actor(id, false, true) end
                v.ExtraCombat[id] = membership(id)
                need(not v.ExtraCombat[id].IsInFTB, 'unexpected extra FTB')
            end
        end
        shareControl(v)
        -- Only in the cleanup of a failed run: actor() refuses it before.
        local slain = s.NPCBefore and v.NPC.Health[1] == 0
        if s.NPCBefore and not slain then
            need(v.NPCCombat.CanJoin == 1 and (v.NPCCombat.CanFight == 1 or s.WithdrawRequested and v.NPCCombat.CanFight == 0), 'NPC combat capability changed')
        end
        if s.NPC and not s.NPCBefore then
            for _, row in ipairs(v.NPC.Statuses) do need(row.Id ~= TEMP, 'temporary hostility present before baseline') end
        end
        local preserved = s.NPCBefore and preservedNPC(v)
        -- What fell is no longer compared: the validator gets the NPC as it was.
        local seen = { Host = v.Host, NPC = slain and s.NPCBefore or preserved or v.NPC, Extras = v.Extras }
        if s.RelationRequested then
            seen.Host, seen.NPC = unmarked(seen.Host, s.HostBefore), unmarked(seen.NPC, s.NPCBefore)
            if v.Extras then
                seen.Extras = {}
                for id, extra in pairs(v.Extras) do seen.Extras[id] = unmarked(extra, s.ExtrasBefore[id]) end
            end
        end
        local accepted, result = pcall(function()
            structure(v.Host, s.HostBefore, 'host')
            if s.NPCBefore and not slain then structure(v.NPC, s.NPCBefore, 'NPC') end
            for id, before in pairs(s.ExtrasBefore) do structure(v.Extras[id], before, 'extra', EXTRA_STRUCTURE) end
            local input = { Host = unwounded(seen.Host), NPC = unwounded(seen.NPC),
                HostBefore = unwounded(s.HostBefore), NPCBefore = unwounded(s.NPCBefore), NativeStatusEvent = nativeStatusEvent }
            if v.Extras then
                input.Extras, input.ExtrasBefore = {}, {}
                for id, extra in pairs(seen.Extras) do input.Extras[id] = unwounded(extra) end
                for id, extra in pairs(s.ExtrasBefore) do input.ExtrasBefore[id] = unwounded(extra) end
            end
            return validateActors(copy(input), s.Phase or 'baseline')
        end)
        if not accepted or result ~= true then
            if s.HostBefore and not same(v.Host, s.HostBefore) then difference('host', s.HostBefore, v.Host) end
            if s.NPCBefore and not same(preserved, s.NPCBefore) then difference('npc', s.NPCBefore, v.NPC) end
            local named = (s.HostBefore and changes('host', s.HostBefore, seen.Host) or '') .. (s.NPCBefore and changes('NPC', s.NPCBefore, seen.NPC) or '')
            for _, id in ipairs(s.Extras) do
                if s.ExtrasBefore[id] then named = named .. changes(s.Summon and 'summon' or 'extra', s.ExtrasBefore[id], seen.Extras[id]) end
            end
            need(false, (accepted and 'actor validator did not return true' or tostring(result)) .. named)
        end
        for _, row in ipairs(v.Combats) do
            need(not row.Narrative, 'narrative combat forbidden')
            for _, id in ipairs(row.Participants) do
                local fields = row.Classifications[id]
                local readable = true
                for _, value in pairs(fields) do if type(value) == 'table' and value.State ~= 'present' then readable = false end end
                local own = owned(id)
                -- A fallen actor (0 HP) may read CanFight 0 while it still participates.
                local fallen = s.Extra[id] and v.Extras and v.Extras[id] and v.Extras[id].Health[1] == 0 or id == s.NPC and slain
                local character = fields.IsCharacter.Value == 1 and fields.IsItem.Value == 0
                    and (fields.CanFight.Value == 1 or id == s.NPC and s.WithdrawRequested and fields.CanFight.Value == 0
                        or fallen and fields.CanFight.Value == 0)
                local item = fields.IsCharacter.Value == 0 and fields.IsItem.Value == 1 and fields.CanFight.Value == 0
                local valid = readable and fields.CombatGuid.Value == row.Guid and (own and character or not own and item)
                -- The classification of a summon is judged with its baseline.
                local settling = s.Summon and s.Summon.Actor == id and not s.Summon.Steady
                if not valid and not settling then
                    if (s.ForeignParticipantLogs or 0) < 2 then
                        s.ForeignParticipantLogs = (s.ForeignParticipantLogs or 0) + 1
                        local ok, diagnostic = pcall(foreignParticipantDiagnostic, v, row, id)
                        if not ok then diagnostic = { State = 'error', Message = tostring(diagnostic):sub(1,256), ResolvedUUID = id, Guid = row.Guid } end
                        emit('foreign-combat-participant', diagnostic)
                    end
                    need(false, 'foreign combat participant or classification unavailable')
                end
                if own then row.Actors[#row.Actors + 1] = id
                elseif not s.SceneItems[id] then
                    need(s.SceneItemCount < 16, 'scene item budget exceeded')
                    s.SceneItemCount = s.SceneItemCount + 1; s.SceneItems[id] = row.Guid
                else need(s.SceneItems[id] == row.Guid, 'scene item combat changed') end
            end
            if s.Combat then need(row.Guid == s.Combat, 'combat identity changed') end
        end
        s.Last = v; s.CaptureEvent = nil; return v
    end
    local function outside(v)
        if not (#v.Combats == 0 and v.HostCombat.Combat == 0 and v.HostCombat.Guid == nil
            and (not v.NPCCombat or v.NPCCombat.Combat == 0 and v.NPCCombat.Guid == nil)) then return false end
        for _, id in ipairs(s.Extras) do
            local member = v.ExtraCombat and v.ExtraCombat[id]
            if not member or member.Combat ~= 0 or member.Guid ~= nil then return false end
        end
        return true
    end
    -- Owned actors expected among the participants: all, less a departed extra.
    local function present()
        local n = count
        for _ in pairs(s.Departed) do n = n - 1 end
        return n
    end
    local function inside(v)
        if #v.Combats ~= 1 or #v.Combats[1].Actors ~= present() then return false end
        local guid = v.Combats[1].Guid
        if s.Combat then need(s.Combat == guid, 'combat replaced') else s.Combat = guid end
        need(v.Activity.State == 'present' and v.Activity.Value == 1, 'combat not active or query unavailable')
        for _, member in ipairs({ v.HostCombat, v.NPCCombat }) do
            if not member or member.Combat ~= 1 or member.Guid ~= guid then return false end
            need(member.CanFight == 1 and member.CanJoin == 1, 'combat capability changed')
        end
        for _, id in ipairs(s.Extras) do
            if not s.Departed[id] then
                local member = v.ExtraCombat and v.ExtraCombat[id]
                if not member or member.Combat ~= 1 or member.Guid ~= guid or s.Entered[id] ~= guid then return false end
                if v.Extras[id] and v.Extras[id].Health[1] > 0 then need(member.CanFight == 1 and member.CanJoin == 1, 'combat capability changed') end
            end
        end
        return s.Entered[s.Host] == guid and s.Entered[s.NPC] == guid
    end
    -- The owned actors that the fight left out, for the message of a first turn without them. BG3
    -- opens the fight by itself once the relation is hostile and takes in only whom it sees: a host
    -- inside a cloud of magical darkness stayed out.
    local function absentees()
        local names = {}
        for _, id in ipairs(actorList()) do
            if id and not s.Departed[id] and s.Entered[id] == nil then
                local read, state = pcall(function() return Osi.GetObscuredState(id) end)
                names[#names + 1] = (id == s.Host and 'host' or id == s.NPC and 'NPC' or 'extra ' .. id) .. (read and state and ' ' .. tostring(state) or '')
            end
        end
        return #names > 0 and ', not entered: ' .. table.concat(names, ', ') or ''
    end
    -- In a fight that never was complete, whoever did not enter has nothing to leave.
    local function gone(id) return s.Left[id] == s.Combat or s.PartialTurn ~= nil and s.Entered[id] == nil end
    -- Each extra left with the withdrawal, departed dead earlier, or lies dead
    -- outside the combat.
    local function extrasLeft(v)
        for _, id in ipairs(s.Extras) do
            if not gone(id) and not (dead(id) and v.ExtraCombat[id].Combat == 0) then return false end
        end
        return true
    end
    local function extrasCasting(v)
        for _, id in ipairs(s.Extras) do if v.Extras and v.Extras[id] and v.Extras[id].Casting then return true end end
        return false
    end
    local function drained(v)
        if not s.EntryWindow then return outside(v) end
        if not s.EntryRequested and not s.Combat then return outside(v) end
        -- BG3 ended the fight by itself, as it does when the NPC dies. Nobody has to withdraw, and
        -- the turn that was being handed over never comes.
        if leaving() and not s.WithdrawRequested and s.Combat and s.CombatEnded == s.Combat then
            return not s.CallError and gone(s.Host) and gone(s.NPC) and extrasLeft(v)
                and s.TemporaryHostile.Present == false and outside(v)
                and v.Activity.State == 'present' and v.Activity.Value == 0
        end
        if s.CallError or s.Pending then return false end
        if s.EntryFailed then return outside(v) end
        if not s.Combat then return false end
        return s.WithdrawRequested == true and gone(s.Host) and gone(s.NPC) and extrasLeft(v)
            and s.TemporaryHostile.Present == false
            and s.CombatEnded == s.Combat and outside(v) and v.NPCCombat.CanFight == 0 and v.NPCCombat.CanJoin == 1 and v.Activity.State == 'present' and v.Activity.Value == 0
    end
    -- A refused reading stops the handler of a turn event before it notes the event, so a run that
    -- fails while a turn is handed over would wait for that start for ever. The next turn
    -- being open, and the last one and those of the scene items closed, is all that its cleanup needs.
    local function abandonHandoff()
        if not leaving() or not s.Pending or s.OpenTurns[s.Pending] then return end
        for id in pairs(s.SceneItems) do if s.OpenTurns[id] then return end end
        for _, id in ipairs(actorList()) do
            if s.OpenTurns[id] then s.Pending, s.Handoff, s.CurrentActor = nil, nil, id; return end
        end
    end
    -- Clock:Withdraw demands both turns and a settled handoff, as evidence of a whole round. A failed
    -- run proves nothing and only has to leave: any started turn will do, also that
    -- of a fight without one of its actors. Left inside it, the NPC attacks in its turn and its cast
    -- closes the cleanup.
    withdraw = function(v)
        local partial = s.PartialTurn
        if s.WithdrawRequested or s.CombatEnded or v.NPC.Health[1] == 0 then return end
        abandonHandoff()
        if s.CallError or s.Pending or not s.First and not partial or v.Host.Casting or v.NPC.Casting or extrasCasting(v) then return end
        if not partial and not inside(v) then return end
        s.WithdrawalSceneItems = {}
        for id, guid in pairs(s.SceneItems) do s.WithdrawalSceneItems[id] = guid end
        local temporary = s.TemporaryHostile
        if temporary.Handle and temporary.Owner == s.NPC and temporary.AbsentAfterSeen and temporary.Present == false then
            s.WithdrawalAbsentTemporary = { Handle = temporary.Handle, Owner = temporary.Owner }
        end
        s.WithdrawalActor = s.CurrentActor or partial; s.WithdrawalOrdinal = s.Starts[s.WithdrawalActor]
        s.WithdrawRequested = true
        mutation('SetCanFightOffWithdrawal', s.NPC, function() Osi.SetCanFight(s.NPC, 0) end, true)
    end
    turnInfo = function(record)
        return { Combat = s.Combat, Actor = record.Actor, ActorOrdinal = record.ActorOrdinal,
            Sequence = record.Sequence, RoundEvidence = copy(record.RoundEvidence) }
    end
    local function deliverTurn(operation, who)
        local token = {}
        local record = { Actor = who, ActorOrdinal = s.Starts[who], Sequence = s.StartSequence, RoundEvidence = copy(s.CurrentRoundEvidence) }
        tokens[token] = record; currentToken = token; s.Operation = nil
        local settle = who == s.Host and settledTurns and BOUNDARY_MS or who == s.NPC and settledTurns == 'all' and NPC_BOUNDARY_MS
        if not settle then operation.Ready(token, turnInfo(record)); return end
        local started = Ext.Timer.MonotonicTime()
        fixture:WaitUntil('turn boundary counted', function() return Ext.Timer.MonotonicTime() - started >= settle end,
            function() if open() and currentToken == token then operation.Ready(token, turnInfo(record)) end end, settle + 2000)
    end
    local function report(v)
        local value = { Host = s.Host, NPC = s.NPC, Combat = s.Combat, EntryObserved = s.EntryObserved,
            Entered = s.Entered, Starts = s.Starts, Ends = s.Ends, First = s.First, Pending = s.Pending,
            EndCount = s.EndCount, EndRequested = s.EndRequested, Invalid = s.Invalid == true,
            Left = s.Left, CombatEnded = s.CombatEnded, Outside = outside(v), Snapshot = v,
            HostBefore = s.HostBefore, NPCBefore = s.NPCBefore, WithdrawalEvents = s.WithdrawalEvents,
            Handoffs = s.Handoffs, RoundItems = s.RoundItems, ItemTargets = s.ItemTargets }
        if npcTurnEnd then value.NativeEnds = s.NativeEnds end
        if count > 2 then
            value.Extras, value.ExtrasBefore, value.Departed = s.Extras, s.ExtrasBefore, s.Departed
            value.NativeEnds, value.Cycle = s.NativeEnds, s.Cycle
        end
        return copy(value)
    end
    local function handoffSettled()
        local request = s.Handoff
        if not request then return false end
        s.Pending = request.Actor
        if not request.Ended or not request.Started then return false end
        for _, row in pairs(request.Items) do if not row.Started or not row.Ended then return false end end
        s.Pending = nil
        return true
    end
    -- An end of a joined extra's turn that the consumer did not request,
    -- admitted only when NativeTurnEnd returns true exactly, or of the NPC's with
    -- NPCTurnEnd: by its TurnEnded, or by the next start that preceded it, which for
    -- the NPC may be the one of a scene item. The request it opens counts toward
    -- MaxHandoffs and marks the consumer's token ended.
    local function nativeHandoff(actor, by)
        local npc = npcTurnEnd and actor ~= nil and actor == s.NPC
        if not npc and (not nativeTurnEnd or not s.Extra[actor]) or s.Departed[actor] or s.CurrentActor ~= actor or not s.First then return end
        if (s.Ends[actor] or 0) >= (s.Starts[actor] or 0) or not owned(by) and not (npc and s.SceneItems[by]) then return end
        local record = currentToken and tokens[currentToken]
        local current = record and record.Actor == actor and record.Sequence == s.StartSequence and not record.Used and record or nil
        if not npc then
            local accepted, result = pcall(nativeTurnEnd, copy({ Actor = actor, Combat = s.Combat, By = by }), current and turnInfo(current) or nil)
            need(accepted, tostring(result))
            if result ~= true then return end
        end
        need(handoffs() < maxHandoffs, 'handoff budget exhausted')
        local items = {}
        for _, row in ipairs((s.Last or {}).Combats or {}) do
            for _, id in ipairs(row.Participants) do if not owned(id) then items[id] = row.Guid end end
        end
        local nextActor = expectedNext(actor)
        if npc and count == 2 then nextActor = s.Host end
        s.Handoff = { Actor = actor, ActorOrdinal = s.Starts[actor], Sequence = s.StartSequence, NextActor = nextActor,
            NextOrdinal = nextActor and (s.Starts[nextActor] or 0) + 1, Items = {}, AllowedItems = items, Native = true }
        s.Pending = actor; s.NativeEnds = s.NativeEnds + 1
        if current then current.NativeEnded = true end
        emit('native-turn-end', { Actor = actor, By = by, Handoffs = handoffs() })
    end
    drive = function()
        if s.Driving or (s.InCalls or 0) > 0 then return end
        s.Driving = true
        local ok, err = pcall(function()
            local v = capture(); healthy()
            if not s.EntryWindow or not s.EntrySettled or not open() then return end
            local operation = s.Operation
            if not operation then return end
            if operation.Kind == 'enter' and s.First then
                need(inside(v), 'first turn without complete owned combat')
                s.Phase = 'turn'; deliverTurn(operation, s.First)
            elseif operation.Kind == 'advance' then
                local request = need(s.Handoff, 'advance request unavailable')
                if not handoffSettled() then return end
                need(inside(v) and endsSettled(), 'handoff without complete owned combat')
                s.Pending = nil; s.Handoff = nil
                s.Handoffs = s.Handoffs or {}; s.Handoffs[#s.Handoffs + 1] = copy(request)
                s.Phase = 'turn'; deliverTurn(operation, request.NextActor)
            elseif operation.Kind == 'withdraw' and drained(v) then
                s.Operation = nil; s.Phase = 'drained'; s.SuccessRequested = true
                emit('completed', v); operation.Ready(report(v))
            end
        end)
        s.Driving = false
        if not ok then invalid(err); emit('terminal-error', s.Last); context:Error('combat-clock-error', err) end
    end
    local function beginOperation(kind, ready, token)
        need(type(ready) == 'function', 'operation callback required')
        need(open() and (s.InCalls or 0) == 0, 'operation during mutation or closing')
        healthy(); need(not s.Operation, 'another clock operation is pending')
        if token ~= nil then
            local record = tokens[token]
            need(record and currentToken == token and not record.Used, 'turn token is not current')
            need(record.Actor == s.CurrentActor and record.Sequence == s.StartSequence, 'turn token no longer describes current turn')
        end
        return { Kind = kind, Ready = ready }
    end
    local function advance(token, ready, natural)
        need(s.Summon == nil, 'registered summon cast permits withdrawal only')
        need(token ~= nil, 'turn token required')
        local ended = tokens[token]
        if ended and ended.NativeEnded then
            -- The engine already ended this turn (NativeTurnEnd, NPCTurnEnd): no EndTurn.
            need(not natural or ended.Actor == s.NPC, 'natural advance requires the owned NPC')
            need(type(ready) == 'function', 'operation callback required')
            need(open() and (s.InCalls or 0) == 0, 'operation during mutation or closing')
            healthy(); need(not s.Operation, 'another clock operation is pending')
            need(currentToken == token and not ended.Used, 'turn token is not current')
            local request = need(s.Handoff, 'native turn end unavailable')
            need(request.Native and request.Actor == ended.Actor and request.Sequence == ended.Sequence, 'native turn end differs from token')
            s.Operation = { Kind = 'advance', Ready = ready }; ended.Used = true; currentToken = nil; s.Phase = 'advancing'
            drive(); return
        end
        local operation = beginOperation('advance', ready, token)
        need(handoffs() < maxHandoffs and s.First ~= nil, 'handoff budget exhausted')
        local v = capture(); healthy(); need(inside(v), 'advance without complete owned combat')
        need(not v.Host.Casting and not v.NPC.Casting and not extrasCasting(v), 'advance while casting')
        local record = tokens[token]
        need(not natural or record.Actor == s.NPC, 'natural advance requires the owned NPC')
        -- Two actors alternate; with three the next one is known once the
        -- first round has fixed the cycle, and nil until then.
        local nextActor
        if count == 2 then nextActor = record.Actor == s.Host and s.NPC or s.Host else nextActor = expectedNext(record.Actor) end
        local items = {}
        for _, row in ipairs(v.Combats) do
            for _, id in ipairs(row.Participants) do if not owned(id) then items[id] = row.Guid end end
        end
        local request = { Actor = record.Actor, ActorOrdinal = record.ActorOrdinal, Sequence = record.Sequence,
            NextActor = nextActor, NextOrdinal = nextActor and (s.Starts[nextActor] or 0) + 1, Items = {}, AllowedItems = items,
            Natural = natural or nil }
        s.Operation = operation; tokens[token].Used = true; currentToken = nil; s.Phase = 'advancing'
        s.Handoff = request; s.Pending = record.Actor; s.EndRequested = (s.EndRequested or 0) + 1
        if not natural then mutation('EndTurn', record.Actor, function() Osi.EndTurn(record.Actor) end) end
        drive()
    end
    function clock:Advance(token, ready) advance(token, ready, false) end
    -- Whether the turn of this token goes on: the AI of an idle NPC may end it at any time.
    function clock:TurnLasts(token)
        local record = need(token ~= nil and tokens[token], 'turn token required')
        return currentToken == token and not record.Used and not record.NativeEnded
    end
    -- Arm the exact expected handoff before a status override completes the
    -- NPC turn itself. No additional actor or unrequested cast is admitted.
    function clock:AdvanceNatural(token, ready) advance(token, ready, true) end
    function clock:ExpectSummon(token, specification)
        need(ownedSummon == true and not s.Summon and count == 2, 'owned summon registration unavailable')
        beginOperation('summon registration', function() end, need(token, 'turn token required'))
        local record = tokens[token]
        need(record.Actor == s.Host and not record.NativeEnded and s.Starts[s.NPC] and s.Starts[s.Host]
            and endsSettled() and not s.Pending and not s.WithdrawRequested, 'summon requires settled host turn after both actors')
        local v = capture(); healthy(); need(inside(v) and not v.Host.Casting and not v.NPC.Casting, 'summon registration while not idle in combat')
        need(type(specification) == 'table' and type(specification.Spell) == 'string'
            and specification.Spell:match(Mods.BG3InGameHarness.RuntimeFixture.GroundTargetSpellPattern), 'owned summon spell required')
        local template = need(uuid(specification.Template), 'summon template required')
        need(type(specification.Position) == 'table' and #specification.Position == 3, 'summon point required')
        for index = 1, 3 do need(finite(specification.Position[index]), 'invalid summon point') end
        need(#characterSummons() == 0, 'host already has character summons')
        s.Summon = { Spell=specification.Spell, Template=template, Position=copy(specification.Position), Token=token }
        Ext.Timer.WaitForRealtime(SUMMON_CAST_MS, function()
            if not open() or s.Summon.Complete then return end
            s.Summon.Expired = true; invalid('registered summon cast did not settle within '..SUMMON_CAST_MS..' ms')
            context:Error('combat-summon-timeout', 'Native ownership, entry and matching cast terminal were not all observed')
        end)
    end
    function clock:ExpectGroundCast(token, specification)
        beginOperation('ground cast registration', function() end, need(token, 'turn token required'))
        local record = tokens[token]
        need(not s.Summon and not record.NativeEnded, 'ground cast registration outside a turn of its caster')
        need(type(specification) == 'table' and uuid(specification.Actor) == record.Actor, 'ground cast belongs to the actor of the current turn')
        need(type(specification.Spell) == 'string' and specification.Spell ~= '', 'ground cast spell required')
        need(type(specification.Position) == 'table' and #specification.Position == 3, 'ground cast point required')
        for index = 1, 3 do need(finite(specification.Position[index]), 'invalid ground cast point') end
        local tolerance = specification.Tolerance or GROUND_TOLERANCE
        need(finite(tolerance) and tolerance >= 0 and tolerance <= 1, 'invalid ground cast tolerance')
        need(Ext.Entity.Get(record.Actor).SpellCastIsCasting == nil, 'ground cast registration while casting')
        s.Ground = { Actor = record.Actor, Spell = specification.Spell, Position = copy(specification.Position), Tolerance = tolerance }
    end
    function clock:SummonEvidence()
        need(s.Summon ~= nil, 'no summon cast registered')
        local v = capture(); healthy()
        local expected = s.Summon
        if not expected.Steady or s.Entered[expected.Actor] ~= s.Combat or expected.Terminal ~= 'CastedSpell' then return nil end
        need(inside(v), 'summon evidence outside owned combat')
        expected.Complete = true
        return { Actor=expected.Actor, Caster=s.Host, Template=expected.Template, Spell=expected.Spell,
            Action=expected.Action, Combat=s.Combat, Entered=true, Terminal=expected.Terminal, Position=copy(expected.Position) }
    end
    -- Cleanup ownership only, never evidence that the cast or mechanic passed.
    function clock:SummonActor() return s.Summon and s.Summon.Actor or nil end
    -- True once the host and the NPC have both had a turn, which Withdraw demands. BG3 orders three
    -- actors as it likes: with the joined one first, the host may act before the NPC, and a
    -- consumer that is done by then hands one more round over.
    function clock:BothActed() return s.Starts[s.Host] ~= nil and s.Starts[s.NPC] ~= nil and (s.EndCount or 0) >= 1 end
    function clock:Withdraw(token, ready)
        need(s.Summon == nil or s.Summon.Complete == true, 'summon ownership, entry and terminal evidence required before withdrawal')
        need(token ~= nil, 'turn token required')
        need(not (tokens[token] and tokens[token].NativeEnded), 'turn token is not current')
        local operation = beginOperation('withdraw', ready, token)
        need(clock:BothActed() and endsSettled() and s.Pending == nil,
            'withdrawal requires both turns and a settled handoff')
        local v = capture(); healthy(); need(inside(v), 'withdrawal without complete owned combat')
        need(not v.Host.Casting and not v.NPC.Casting and not extrasCasting(v), 'withdrawal while casting')
        s.Operation = operation; tokens[token].Used = true; currentToken = nil; s.Phase = 'withdrawing'
        withdraw(v); drive()
    end
    local function withdrawalEvent(name, who, item)
        need(s.WithdrawRequested and not s.CombatEnded and s.Pending == nil and endsSettled(), 'turn event outside withdrawal window')
        local fields = classifyParticipant(who)
        local current = capture()
        local sameCombat = fields.CombatGuid.State == 'present' and fields.CombatGuid.Value == s.Combat
        if not sameCombat and not item and fields.CombatGuid.State == 'absent' then
            -- Ended can arrive after this known actor has left the live inventory.
            -- Absence is corroborated here, never substituted for a combat GUID.
            local member = who == s.Host and current.HostCombat or who == s.NPC and current.NPCCombat or current.ExtraCombat[who]
            need(s.Entered[who] == s.Combat and member.Combat == 0 and member.QueryState == 'absent'
                and member.Guid == nil, 'withdrawal actor absence not corroborated')
            for _, combat in ipairs(current.Combats) do
                for _, id in ipairs(combat.Participants) do need(id ~= who, 'withdrawal actor still participates') end
                for _, id in ipairs(combat.Actors) do need(id ~= who, 'withdrawal actor still listed') end
            end
        else need(sameCombat, 'withdrawal event combat changed') end
        if item then
            need(s.WithdrawalSceneItems[who] == s.Combat and fields.IsCharacter.State == 'present' and fields.IsCharacter.Value == 0
                and fields.IsItem.State == 'present' and fields.IsItem.Value == 1
                and fields.CanFight.State == 'present' and fields.CanFight.Value == 0, 'withdrawal item classification changed')
        elseif (who == s.NPC or s.Extra[who]) and who ~= s.WithdrawalActor then
            -- The withdrawn NPC's own turn opened by the engine, or a joined
            -- extra's: Start, then an optional End. It is never a requested
            -- turn and cannot act. The turn of a summon is open since it was called.
            local started = s.Summon ~= nil and who == s.Summon.Actor and s.Summon.Turn == true
            for _, event in ipairs(s.WithdrawalEvents) do
                if event.Name == 'TurnStarted' and event.Actor == who and not event.SceneItem then started = true end
            end
            need(name == 'TurnStarted' or started, 'withdrawn NPC turn ended before it started')
        else need(name == 'TurnEnded' and who == s.WithdrawalActor and s.Starts[who] == s.WithdrawalOrdinal, 'unexpected actor withdrawal end') end
        need(current.NPCCombat.CanFight == 0 and current.NPCCombat.CanJoin == 1, 'withdrawal capability not observed')
        for _, event in ipairs(s.WithdrawalEvents) do
            need(event.Name ~= name or event.Actor ~= who, 'duplicate withdrawal turn event')
        end
        need(#s.WithdrawalEvents < 24, 'withdrawal event budget exceeded')
        s.WithdrawalEvents[#s.WithdrawalEvents + 1] = { Name = name, Actor = who, Combat = s.Combat, SceneItem = item }
        emit('withdrawal-turn-event', current)
    end
    -- A scene item that is only the defender of an owned actor's AttackedBy, admitted
    -- when the consumer's SceneItemTarget accepts it (see Clock.Create). The owned
    -- roles of the same event still pass ValidateActivity on their own.
    local function passiveItemTarget(who, detail)
        if sceneItemTarget == nil or type(detail) ~= 'table' or detail.NativeEvent ~= 'AttackedBy' or detail.Role ~= 'defender' then return false end
        if uuid(detail.Defender) ~= who or not owned(uuid(detail.Owner)) or not owned(uuid(detail.Attacker)) then return false end
        if not s.EntryWindow or not s.Combat or s.WithdrawRequested then return false end
        local fields = classifyParticipant(who)
        if not (fields.IsCharacter.State == 'present' and fields.IsCharacter.Value == 0 and fields.IsItem.State == 'present' and fields.IsItem.Value == 1
            and fields.CanFight.State == 'present' and fields.CanFight.Value == 0
            and fields.CombatGuid.State == 'present' and fields.CombatGuid.Value == s.Combat) then return false end
        local record = currentToken and tokens[currentToken]
        local accepted, result = pcall(sceneItemTarget, copy({ Actor = who, Combat = s.Combat, Detail = detail }), record and turnInfo(record) or nil)
        if not accepted or result ~= true then return false end
        need(#s.ItemTargets < 8, 'scene item target budget exceeded')
        s.ItemTargets[#s.ItemTargets + 1] = { Actor = who, Combat = s.Combat, Action = detail.Action, Sequence = s.StartSequence }
        emit('scene-item-target', { Actor = who, Classification = fields, ItemTargets = s.ItemTargets })
        return true
    end
    s.Observe = function(name, who, guid, detail)
        if (name == 'EnteredCombat' or name == 'TurnStarted') and s.Summon then enrollSummon() end
        local isActor = owned(who)
        -- Facts, noted before anything below may refuse the event: the cleanup of a failed run reads them.
        if isActor or who and s.SceneItems[who] then
            if name == 'TurnStarted' then s.OpenTurns[who] = true elseif name == 'TurnEnded' then s.OpenTurns[who] = nil end
        end
        if isActor or name == 'CombatStarted' or name == 'CombatEnded' then
            need(#s.Events < eventBudget, 'event budget exceeded')
            s.Events[#s.Events + 1] = { Name = name, Actor = who, Combat = guid }
        end
        local sceneItem = s.SceneItems[who] ~= nil
        if name == 'UnexpectedAction' or name == 'TurnStarted' or name == 'TurnEnded' or name == 'CombatTurnTimedOut' then
            local relevant = isActor or sceneItem
            if not relevant and who and s.Combat then
                local ok, combat = pcall(Osi.CombatGetGuidFor, who); relevant = ok and uuid(combat) == s.Combat
            end
            if relevant then pcall(s.RecordNativeEvent, detail and detail.NativeEvent or name, who, guid, detail) end
        end
        if name == 'UnexpectedAction' or name == 'TurnStarted' or name == 'TurnEnded' or name == 'CombatTurnTimedOut' then
            if not isActor and who and s.Combat then
                local current = Osi.CombatGetGuidFor(who)
                if sceneItem or uuid(current) == s.Combat then
                    if s.WithdrawRequested and (name == 'TurnStarted' or name == 'TurnEnded') then
                        withdrawalEvent(name, who, true); return
                    end
                    if maxHandoffs > 1 and (name == 'TurnStarted' or name == 'TurnEnded') then
                        if npcTurnEnd and name == 'TurnStarted' and s.First and not s.Handoff then nativeHandoff(s.NPC, who) end
                        local request = need(s.Handoff, 'item turn outside requested handoff')
                        need(request.AllowedItems[who] == s.Combat, 'item not classified before handoff')
                        local fields = classifyParticipant(who)
                        need(fields.IsCharacter.State == 'present' and fields.IsCharacter.Value == 0
                            and fields.IsItem.State == 'present' and fields.IsItem.Value == 1
                            and fields.CanFight.State == 'present' and fields.CanFight.Value == 0
                            and fields.CombatGuid.State == 'present' and fields.CombatGuid.Value == s.Combat,
                            'round item classification changed')
                        local current = capture(); need(inside(current), 'round item outside owned combat')
                        local present = false
                        for _, combat in ipairs(current.Combats) do
                            for _, id in ipairs(combat.Participants) do if id == who then present = true end end
                        end
                        need(present, 'round item absent from owned participants')
                        local row = request.Items[who] or { Actor = who, Combat = s.Combat, Sequence = request.Sequence }
                        request.Items[who] = row
                        local key = name == 'TurnStarted' and 'Started' or 'Ended'
                        need(not row[key], 'duplicate round item callback'); row[key] = true
                        s.RoundItems = s.RoundItems or {}; need(#s.RoundItems < 96, 'round item event budget exceeded')
                        s.RoundItems[#s.RoundItems + 1] = { Actor = who, Combat = s.Combat, Sequence = request.Sequence, Name = name }
                        handoffSettled(); emit('round-item-event', current); if not s.Closing then drive() end; return
                    end
                    if name == 'UnexpectedAction' and passiveItemTarget(who, detail) then return end
                    invalid('unexpected turn/action by additional participant ' .. who); return
                end
            end
        end
        if name == 'UnexpectedAction' then
            if isActor then
                if s.Summon and who == s.Host and detail and detail.NativeEvent == 'UsingSpell' then
                    local expected = s.Summon
                    need(not expected.Action and not expected.Expired and currentToken == expected.Token
                        and detail.Spell == expected.Spell and finite(detail.Action) and detail.Action > 0
                        and detail.Action % 1 == 0, 'registered summon UsingSpell differs or repeats')
                    expected.Action = detail.Action
                end
                local record = currentToken and tokens[currentToken]
                local accepted, result = pcall(validateActivity,
                    copy({ Actor = who, Combat = s.Combat, Detail = detail }), record and turnInfo(record) or nil)
                if not accepted or result ~= true then
                    invalid(not accepted and tostring(result) or ('unexpected action by %s: %s %s'):format(who,
                        tostring(detail and detail.NativeEvent), tostring(detail and (detail.Spell or detail.Status))))
                end
            end
            return
        end
        if name == 'EnterCombatFailed' then
            if isActor then need(s.EntryWindow and not s.Combat, 'unexpected failed entry'); s.EntryFailed = true; invalid('native combat entry failed') end
            return
        end
        if name == 'CombatStarted' or name == 'CombatEnded' then
            if not s.Combat or who ~= s.Combat then
                if s.EntryWindow and not s.Combat then s.Combat = who else return end
            end
            need(uuid(who) ~= nil, 'combat event identity unavailable')
            if name == 'CombatEnded' then
                -- A fact, also when nobody asked for it: the cleanup reads it.
                s.CombatEnded = who; need(s.WithdrawRequested, 'combat ended without withdrawal')
            end
        else
            if not isActor then
                if sceneItem or s.Combat and guid == s.Combat then
                    need((name == 'EnteredCombat' or name == 'LeftCombat') and guid == s.Combat,
                        'unexpected additional participant event')
                    local current = capture()
                    need(s.SceneItems[who] == guid, 'unclassified additional participant event')
                    need(#s.Events < eventBudget, 'event budget exceeded')
                    s.Events[#s.Events + 1] = { Name = name, Actor = who, Combat = guid, SceneItem = true }
                    emit('scene-item-event', current)
                end
                return
            end
            need(s.EntryWindow, 'combat event before authorized entry window')
            if name == 'EnteredCombat' then
                need(uuid(guid) ~= nil and not s.Entered[who] and (not s.Combat or guid == s.Combat), 'unexpected or duplicate combat entry')
                s.Combat = guid; s.Entered[who] = guid
            elseif name == 'LeftCombat' then
                if not s.WithdrawRequested and s.Extra[who] and s.Combat and guid == s.Combat and not s.Left[who] and dead(who) then
                    -- A dead extra leaves before withdrawal; later turns skip it.
                    s.Departed[who] = guid; s.Left[who] = guid
                else
                    local again = s.Left[who]
                    if guid == s.Combat then s.Left[who] = guid end
                    need(s.WithdrawRequested and guid == s.Combat and not again, 'unexpected or duplicate combat exit')
                end
            elseif name == 'SwitchedCombat' or name == 'CombatTurnTimedOut' then invalid('unexpected ' .. name)
            elseif name == 'TurnStarted' and s.WithdrawRequested then
                -- After SetCanFight 0 BG3 may open the withdrawn NPC's next turn,
                -- as it does for CanFight0 scene items. Any other start is late.
                need((who == s.NPC or s.Extra[who]) and who ~= s.WithdrawalActor, 'late turn start')
                withdrawalEvent(name, who, false)
            elseif name == 'TurnStarted' and s.Summon and who == s.Summon.Actor then
                need(not s.Summon.Turn and s.CurrentActor == s.Host and not s.Pending and uuid(Osi.CombatGetGuidFor(who)) == s.Combat,
                    'summon turn repeated or outside the turn of its summoner')
                s.Summon.Turn = true
            elseif name == 'TurnStarted' then
                -- The next start may precede an extra's native end.
                if s.First and not s.Handoff then nativeHandoff(s.CurrentActor, who) end
                local v = capture()
                if not inside(v) then
                    if not s.First and s.Entered[s.NPC] ~= nil and s.Entered[s.NPC] == s.Combat then s.PartialTurn = s.PartialTurn or who end
                    need(false, 'turn start without complete owned combat' .. absentees())
                end
                s.EntryObserved = true
                if s.First then
                    local request = need(s.Handoff, 'next turn without requested end')
                    if request.NextActor == nil then
                        need(who ~= request.Actor and not s.Departed[who], 'duplicate or unexpected next turn')
                        request.NextActor, request.NextOrdinal = who, (s.Starts[who] or 0) + 1
                    end
                    need(who == request.NextActor and not request.Started
                        and (s.Starts[who] or 0) + 1 == request.NextOrdinal, 'duplicate or unexpected next turn')
                    request.Started = true
                else need(not s.Starts[who], 'duplicate first turn') end
                if not s.Starts[who] then s.Cycle[#s.Cycle + 1] = who end
                s.Starts[who] = (s.Starts[who] or 0) + 1
                s.StartSequence = (s.StartSequence or 0) + 1; s.CurrentActor = who
                s.CurrentRoundEvidence = orderDiagnostic()
                if not s.First then
                    s.First = who
                end
            elseif name == 'TurnEnded' then
                if s.WithdrawRequested then withdrawalEvent(name, who, false)
                else
                    if not s.Handoff then nativeHandoff(who, who) end
                    local request = need(s.Handoff, 'unrequested TurnEnded')
                    need(s.Pending == who and request.Actor == who and not request.Ended
                        and (s.Ends[who] or 0) + 1 == request.ActorOrdinal, 'unrequested or duplicate TurnEnded')
                    request.Ended = true; s.Ends[who] = request.ActorOrdinal; s.EndCount = (s.EndCount or 0) + 1
                end
            end
        end
        handoffSettled()
        local v = capture(); emit('event', v)
        if not s.Closing then drive() end
    end
    s.ObserveStatus = function(name, who, status, causee, action)
        if who ~= s.NPC then return end
        if status ~= TEMP then
            pcall(s.RecordNativeEvent, name, who, nil, { Status = status, Causee = causee, Action = action })
            -- This event belongs only to this capture. A consumer's listener may
            -- run after ours, before the status inventory finishes draining.
            local current = capture({ Name = name, Actor = who, Status = status }); emit('status-event', current); return
        end
        need(#s.Events < eventBudget, 'event budget exceeded')
        local event = { Name = name, Actor = who, Status = status, Combat = s.Combat,
            Causee = diagnosticValue(function() return causee end, true), Action = diagnosticValue(function() return action end) }
        if event.Causee.Value == NULL then event.Causee.State = 'null' end
        -- Vanilla can remove TEMP during OnApply. These callbacks are optional
        -- evidence; neither event is a prerequisite for ending a combat turn.
        s.Events[#s.Events + 1] = event
        need(s.EntryWindow and s.Combat, 'temporary hostility event before owned combat')
        local tracked, current = s.TemporaryHostile
        if name == 'StatusApplied' then
            need(not tracked.Applied and not tracked.Removed, 'unexpected temporary hostility application')
            if s.WithdrawRequested then
                local history = s.WithdrawalAbsentTemporary
                need(history and history.Owner == s.NPC and history.Handle == tracked.Handle
                    and tracked.Owner == history.Owner, 'temporary hostility has no pre-withdrawal history')
                current = capture()
                need(tracked.AbsentAfterSeen and tracked.Present == false, 'late temporary hostility is not absent')
                -- This callback has no handle. Retain the historical association
                -- separately from the current complete absence reading.
                event.Association = 'pre-withdrawal-history'; event.HistoricalHandle = history.Handle
            end
            tracked.Applied = true
        else
            need(not tracked.Removed, 'unexpected temporary hostility removal')
            tracked.Removed = true
        end
        current = current or capture(); if not event.Association then event.Handle = tracked.Handle end
        emit('temporary-hostility-event', current)
        if not s.Closing then drive() end
    end
    -- Recording only, outside the event budget and the validators. Just the
    -- failure-path cast wait reads this ledger.
    s.ObserveCastTerminal = function(name, who, spell, action)
        if not owned(who) then return end
        if s.Summon and who == s.Host then
            local expected = s.Summon
            if expected.Terminal or expected.Action == nil or expected.Action ~= action or expected.Spell ~= spell
                or name ~= 'CastedSpell' then invalid('registered summon terminal differs or repeats')
            else expected.Terminal = name end
        end
        if #s.CastTerminals >= 8 then s.CastLedgerError = 'cast terminal budget exceeded'; return end
        s.CastTerminals[#s.CastTerminals + 1] = { Name = name, Actor = who, Spell = tostring(spell), Action = action, Closing = s.Closing == true }
    end
    -- A failure can close the run while the authorized cast of the
    -- host, or of an opted-in NPC, still runs, and actor() rejects any cast
    -- once closing. Before the failure-path drain, wait at most
    -- CAST_TERMINAL_MS for that same cast by its own caster:
    -- SpellCastIsCasting cleared and, once its action is known, its own
    -- CastedSpell or CastSpellFailed. Any other cast is left to actor().
    local function castDrained()
        local cast = s.Cast
        if s.SuccessRequested or not cast or cast.Settled or s.CastToken ~= currentToken then return true end
        local live = need(Ext.Entity.Get(cast.Caster), 'actor entity unavailable').SpellCastIsCasting
        if live then
            local reference = need(live.Cast, 'cast reference unavailable')
            -- The same caster is already in another cast, so this one is over. strayCast waits for it.
            if tostring(reference) ~= cast.Reference then cast.Settled = true; return true end
            local native = need(Ext.Entity.Get(reference), 'cast entity unavailable')
            local state = need(native.SpellCastState, 'cast state unavailable')
            local action = need(native.ServerSpellCastState, 'server cast state unavailable').StoryActionId
            local spell, targets = {}, {}
            for key in pairs(cast.SpellId) do spell[key] = tostring(state.SpellId and state.SpellId[key]) end
            for _, row in pairs(need(state.Targets, 'cast targets unavailable')) do
                need(#targets < 8, 'cast targets exceed budget')
                targets[#targets + 1] = castTargetValue(row, cast.Caster, cast.SpellId.Prototype)
            end
            need(uuid(state.Caster) == cast.Caster and same(spell, cast.SpellId) and same(targets, cast.Targets)
                and finite(action) and action % 1 == 0 and (action == cast.Action or cast.Action == 0 and action > 0), 'draining cast changed')
            cast.Action = action
        end
        need(not s.CastLedgerError, s.CastLedgerError)
        local own
        for _, row in ipairs(s.CastTerminals) do
            if row.Actor == cast.Caster and row.Spell == cast.SpellId.Prototype and (cast.Action == 0 or row.Action == cast.Action) then
                need(not own, 'repeated cast terminal'); own = row
            else need(not row.Closing, 'foreign cast terminal during drain') end
        end
        if not live and (own or cast.Action == 0) then
            -- Errors counts the clock's recorded rejections; this wait does not act
            -- on them, so a rise since cast-terminal-wait shows new ones.
            cast.Settled = true; emit('cast-terminal-settled', { Cast = cast, Terminal = own, Terminals = s.CastTerminals, Errors = #s.Errors })
            return true
        end
        if not s.CastWait then
            s.CastWait = true; emit('cast-terminal-wait', { Cast = cast, Casting = live ~= nil, Terminals = s.CastTerminals, Errors = #s.Errors })
            local scheduled, failure = pcall(Ext.Timer.WaitForRealtime, CAST_TERMINAL_MS, function() s.CastWaitExpired = true end)
            need(scheduled, 'cast terminal wait unavailable: ' .. tostring(failure))
        end
        need(not s.CastWaitExpired, 'cast terminal not observed within ' .. CAST_TERMINAL_MS .. ' ms')
        return false
    end
    -- Whether an owned actor still casts in the cleanup of a failed run. In its own turn BG3's AI may
    -- give the NPC a spell that no consumer asked for: it ends by
    -- itself, and only then may the NPC be withdrawn and removed. The limit is per cast.
    local function strayCast(v)
        if not leaving() then return false end
        local casting = {}
        for _, id in ipairs(actorList()) do
            local reading = id == s.Host and v.Host or id == s.NPC and v.NPC or v.Extras and v.Extras[id]
            local live = id and reading and reading.Casting and Ext.Entity.Get(id).SpellCastIsCasting
            if live then casting[#casting + 1] = id .. ' ' .. tostring(live.Cast) end
        end
        if #casting == 0 then s.Stray = nil; return false end
        local now, name = Ext.Timer.MonotonicTime(), table.concat(casting, ', ')
        if not s.Stray or s.Stray.Name ~= name then s.Stray = { Name = name, Since = now }; emit('stray-cast-wait', { Casting = casting }) end
        need(now - s.Stray.Since < STRAY_CAST_MS, 'actor already casting outside current host turn: ' .. name)
        return true
    end
    context:BeforeCleanup('combat clock operations drained', function()
        s.Closing = true
        if s.SuccessRequested then healthy() end
        if (s.InCalls or 0) > 0 or s.CallError then return false end
        if not castDrained() then return false end
        local v = capture(); emit('before-cleanup', v)
        if strayCast(v) then return false end
        if not s.EntryWindow then return outside(v) end
        -- A cast, a handoff in flight or an entry without its first turn delays the withdrawal: the
        -- harness polls, and withholds the cleanup if that never settles.
        if not s.WithdrawRequested then withdraw(v); v = capture() end
        return drained(v)
    end)
    context:Defer(function()
        need(active == s, 'scenario ownership lost')
        if s.RelationRequested then
            local v = capture(); need(drained(v), 'relation cleanup before combat drained')
            mutation('ClearIndividualRelation', s.NPC, function() Osi.ClearIndividualRelation(s.NPC, s.HostBefore.Faction) end, true)
        end
        active = nil
        if s.SuccessRequested then healthy() end
    end)
    -- BG3 takes back what a fixture lent, and gives back what the last turn spent, some ticks after
    -- the cleanup asked for it. A host that differs is read again, and one that still differs when
    -- the time is over ends the run with what the validator said and what changed. What was lent to
    -- the host is settled first (HostLoans.lua), and the validator gets a baseline without it.
    local function returned(host)
        local before, owed = s.HostBefore, nil
        if s.Loan then host, before, owed = s.Loan:Return(host, before) end
        local function ask(value)
            local ok, result = pcall(validateActors, copy({ Host = value, HostBefore = before }), 'after-cleanup')
            return ok and result == true, ok and 'actor validator did not return true' or tostring(result)
        end
        local accepted, reason = false, owed
        if not owed then
            accepted, reason = ask(host)
            if accepted then return true end
            local again = renewed(host, before)
            if again then
                accepted, reason = ask(again)
                if accepted then return true end
            end
        end
        s.ReturnAsked = s.ReturnAsked or Ext.Timer.MonotonicTime()
        if Ext.Timer.MonotonicTime() - s.ReturnAsked < RETURN_MS then return false end
        difference('host', before, host)
        error('Combat clock: ' .. reason .. changes('host', before, host))
    end
    context:DeferCheck('combat clock own NPC removed and host preserved', function()
        local host, marked = actor(s.Host, true), false
        -- The control comes back to the host some ticks after the summon that had it has left.
        if s.Summon and s.Summon.Actor and host.Controlled ~= s.HostBefore.Controlled then
            s.ControlAsked = s.ControlAsked or Ext.Timer.MonotonicTime()
            need(Ext.Timer.MonotonicTime() - s.ControlAsked < RETURN_MS, 'the control did not come back to the host after its summon left')
            return false
        end
        structure(host, s.HostBefore, 'host')
        -- The mark of the finished fight leaves the host some ticks later: the harness asks again.
        host, marked = unmarked(host, s.HostBefore)
        if marked then return false end
        for id in pairs(allies) do
            -- A declared ally is gone or no longer a player once cleanup ran.
            if Osi.Exists(id) == 1 and Osi.IsPlayer(id) ~= 0 then return false end
        end
        if s.Summon and s.Summon.Actor and Osi.Exists(s.Summon.Actor) ~= 0 then return false end
        return (not s.SuccessRequested or not s.Invalid) and (not s.NPC or Osi.Exists(s.NPC) == 0) and (not s.HostBefore or returned(host))
            and Osi.IsInCombat(s.Host) == 0 and Ext.Entity.Get(s.Host).IsInFTB == nil and #pool() == 0
            and (not s.Combat or activity().Value == 0)
    end)
    local function begin(ready)
        local baseline = capture(); need(outside(baseline), 'baseline already in combat')
        need(baseline.Host.Player == 1 and baseline.Host.Controlled == 1 and baseline.Host.Party == 1
            and not baseline.Host.Dead and not baseline.Host.InDialog and not baseline.Host.ReservedForDialog
            and baseline.HostCombat.CanFight == 1 and baseline.HostCombat.CanJoin == 1, 'host not ready')
        s.HostBefore, s.Renewal = baseline.Host, Mods.BG3InGameHarness.CombatHostStatuses.Renewal(renewedIds()); s.Phase = 'preparing'; emit('baseline', baseline)
        if fixture.HostLoan then
            if not fixture:HostLoan() then fixture:LendHost(nil, baseline.Host) end
            s.Loan = fixture:HostLoan()
        end
        s.NPC = fixture:SpawnNear(s.Host, { Template = TEMPLATE, Radius = 2,
            CandidateOffsets = { { 3,0,0 }, { -3,0,0 }, { 0,0,3 }, { 0,0,-3 } }, MinHorizontalDistance = 1 })
        fixture:WaitUntil('combat clock NPC initialized', function()
            if not open() then return false end
            local e = need(Ext.Entity.Get(s.NPC), 'NPC unavailable'); local h = need(e.Health, 'NPC Health unavailable')
            if h.Hp == -1 and h.MaxHp == -1 and h.TemporaryHp == 0 and h.MaxTemporaryHp == 0 then return false end
            actor(s.NPC, false); return true
        end, function()
            if not open() then return end
            local v = capture(); need(outside(v), 'combat appeared during spawn'); need(uuid(Osi.GetTemplate(s.NPC)) == TEMPLATE, 'NPC template changed')
            need(v.NPC.Player == 0 and v.NPC.Controlled == 0 and not v.NPC.Dead
                and not v.NPC.InDialog and not v.NPC.ReservedForDialog and v.NPCCombat.CanFight == 1, 'NPC not ready')
            local function awaitFlags(label, fight, join, nextStep)
                fixture:WaitUntil(label, function()
                    if not open() then return false end
                    healthy(); local current = capture(); need(outside(current), 'combat during neutral preparation')
                    return current.NPCCombat.CanFight == fight and current.NPCCombat.CanJoin == join
                end, function()
                    if not open() then return end
                    healthy(); local current = capture()
                    need(outside(current) and current.NPCCombat.CanFight == fight and current.NPCCombat.CanJoin == join, 'NPC preparation flags changed')
                    nextStep(current)
                end)
            end
            local function enterPrepared(before)
                need(before.NPC.Faction == NEUTRAL and npcAccepted(before.NPC), 'NPC preparation changed')
                s.NPCBefore = before.NPC; s.Prepared = true; s.Phase = 'prepared'
                need((s.InCalls or 0) == 0, 'prepare callback during mutation')
                ready(copy(before))
            end
            mutation('SetCanFightOffPreparation', s.NPC, function() Osi.SetCanFight(s.NPC, 0) end)
            awaitFlags('combat clock preparation cannot fight', 0, 1, function()
                mutation('SetCanJoinCombatOffPreparation', s.NPC, function() Osi.SetCanJoinCombat(s.NPC, 0) end)
                awaitFlags('combat clock preparation cannot join', 0, 0, function()
                    mutation('SetFaction', s.NPC, function() Osi.SetFaction(s.NPC, NEUTRAL) end)
                    fixture:WaitUntil('combat clock neutral NPC preparation', function()
                        if not open() then return false end
                        healthy(); local current = capture(); need(outside(current), 'combat during neutral preparation')
                        need(current.NPCCombat.CanFight == 0 and current.NPCCombat.CanJoin == 0, 'neutral NPC capabilities changed')
                        return npcSteady(current.NPC) and current.NPC.Faction == NEUTRAL and npcAccepted(current.NPC)
                    end, function()
                        if not open() then return end
                        local before = capture()
                        need(outside(before) and before.NPCCombat.CanFight == 0 and before.NPCCombat.CanJoin == 0
                            and before.NPC.Faction == NEUTRAL and npcAccepted(before.NPC), 'NPC preparation changed')
                        mutation('SetCanJoinCombatOnPreparation', s.NPC, function() Osi.SetCanJoinCombat(s.NPC, 1) end)
                        awaitFlags('combat clock preparation can join', 0, 1, function(current)
                            need(current.NPC.Faction == NEUTRAL, 'NPC neutral faction changed')
                            mutation('SetCanFightOnPreparation', s.NPC, function() Osi.SetCanFight(s.NPC, 1) end)
                            awaitFlags('combat clock preparation can fight', 1, 1, enterPrepared)
                        end)
                    end)
                end)
            end)
        end)
    end
    function clock:Prepare(ready)
        need(type(ready) == 'function' and not s.PrepareRequested and open(), 'invalid prepare operation')
        s.PrepareRequested = true; s.Phase = 'baseline'
        -- What the scenario lent to the host is published some ticks later and belongs to the
        -- baseline: it is taken once the loan is still. A host that was lent nothing is read now, and
        -- that reading is what a later loan has to give back.
        local loan = fixture.HostLoan and fixture:HostLoan()
        if loan then
            fixture:WaitUntil('combat clock host loan published', function() return open() and loan:Still() == true end,
                function() if open() then begin(ready) end end)
        else begin(ready) end
    end
    -- A third owned actor of the consumer (Actors = 3), after Prepare and
    -- before Enter. See the contract above Clock.Create.
    function clock:Join(id, ready)
        need(type(ready) == 'function', 'operation callback required')
        need(count > 2 and #s.Extras < count - 2, 'no extra actor slot')
        need(s.Prepared and not s.EntryWindow and open() and (s.InCalls or 0) == 0 and not s.Operation,
            'join requires a prepared clock before entry')
        healthy()
        local actor = need(uuid(id), 'extra actor UUID unavailable')
        need(not owned(actor) and not allies[actor], 'extra actor already owned')
        need(Osi.Exists(actor) == 1, 'extra actor missing')
        s.Extras[#s.Extras + 1] = actor; s.Extra[actor] = true
        local v = capture(); healthy(); need(outside(v), 'extra actor joined in combat')
        local snapshot, member = v.Extras[actor], v.ExtraCombat[actor]
        need(snapshot.Player == 0 and snapshot.Controlled == 0 and not snapshot.Dead and not snapshot.InDialog
            and not snapshot.ReservedForDialog and not snapshot.Casting and snapshot.Health[1] > 0
            and snapshot.Faction == s.HostBefore.Faction and member.CanFight == 1 and member.CanJoin == 1, 'extra actor not ready')
        for _, pair in ipairs({ { actor, s.NPC }, { s.NPC, actor }, { actor, s.Host }, { s.Host, actor } }) do
            need(flag(Osi.IsEnemy(pair[1], pair[2]), 'extra enmity') == 0, 'extra actor hostile before entry')
        end
        s.ExtrasBefore[actor] = snapshot
        emit('extra-joined', v)
        ready(copy(snapshot))
    end
    function clock:Enter(ready)
        need(s.Prepared and not s.EntryWindow, 'entry requires one completed preparation')
        need(#s.Extras == count - 2, 'extra actors not joined')
        local operation = beginOperation('enter', ready)
        local before = capture(); need(outside(before), 'entry baseline already in combat')
        -- An opted-in preparation cast must end before the entry window opens.
        need(not before.Host.Casting and not before.NPC.Casting and not extrasCasting(before), 'entry while casting')
        s.Operation = operation; s.Phase = 'entering'; s.EntryWindow = true; s.RelationRequested = true
        mutation('SetIndividualRelation', s.NPC, function() Osi.SetIndividualRelation(s.NPC, s.HostBefore.Faction, 0) end)
        fixture:WaitUntil('combat clock own hostile relation', function()
            if not open() then return false end
            healthy(); capture()
            -- A joined extra shares the host's faction: the same relation makes
            -- it the NPC's enemy, and it never becomes the host's.
            for _, id in ipairs(s.Extras) do
                need(flag(Osi.IsEnemy(s.Host, id), 'extra enmity') == 0 and flag(Osi.IsEnemy(id, s.Host), 'extra enmity') == 0,
                    'extra actor hostile to the host')
                if flag(Osi.IsEnemy(id, s.NPC), 'extra enmity') ~= 1 or flag(Osi.IsEnemy(s.NPC, id), 'extra enmity') ~= 1 then return false end
            end
            return flag(Osi.IsEnemy(s.Host, s.NPC), 'enemy forward') == 1 and flag(Osi.IsEnemy(s.NPC, s.Host), 'enemy reverse') == 1
        end, function()
            if not open() then return end
            healthy(); local readyState = capture()
            if outside(readyState) then
                s.EntryRequested = true; mutation('EnterCombat', s.NPC, function() Osi.EnterCombat(s.NPC, s.Host) end)
            end
            s.EntrySettled = true
            fixture:WaitUntil('combat clock two native turns and exit', function()
                if not open() then return false end
                drive(); return false
            end, function() end, timeoutMs)
        end)
    end
    return clock
end
-- Native listeners are installed by this call and not by loading the file, so that nobody else pays
-- for them. Call it from the bootstrap of your mod after your own status and turn listeners: the clock
-- then sees an event once your rules have answered it, the order in which it ran inside BG3.
function Clock.Install()
    if installed then return Clock end
    installed = true
    Ext.Events.SessionLoaded:Subscribe(function()
        if registered then return end; registered = true
        local function observe(name, who, guid, detail)
            local s = active; if not s then return end
            local ok, err = pcall(function() s.Observe(name, uuid(who), uuid(guid), detail) end)
            if not ok then s.Invalid = true; if #s.Errors < 12 then s.Errors[#s.Errors + 1] = tostring(err):sub(1,300) end end
        end
        for _, name in ipairs({ 'EnteredCombat', 'LeftCombat' }) do
            Ext.Osiris.RegisterListener(name, 2, 'after', function(who, guid) observe(name, who, guid) end)
        end
        for _, name in ipairs({ 'TurnStarted', 'TurnEnded', 'CombatTurnTimedOut', 'CombatStarted', 'CombatEnded' }) do
            Ext.Osiris.RegisterListener(name, 1, 'after', function(who) observe(name, who) end)
        end
        Ext.Osiris.RegisterListener('SwitchedCombat', 3, 'after', function(who, old) observe('SwitchedCombat', who, old) end)
        Ext.Osiris.RegisterListener('EnterCombatFailed', 2, 'after', function(a,b)
            observe('EnterCombatFailed', a); observe('EnterCombatFailed', b)
        end)
        for _, name in ipairs({ 'StatusApplied', 'StatusRemoved' }) do
            Ext.Osiris.RegisterListener(name, 4, 'after', function(who, status, causee, action)
                local s = active; if not s then return end
                local ok, err = pcall(function() s.ObserveStatus(name, uuid(who), status, causee, action) end)
                if not ok then s.Invalid = true; if #s.Errors < 12 then s.Errors[#s.Errors + 1] = tostring(err):sub(1,300) end end
            end)
        end
        for _, name in ipairs({ 'CastedSpell', 'CastSpellFailed' }) do
            Ext.Osiris.RegisterListener(name, 5, 'after', function(who, spell, _, _, action)
                local s = active; if not s then return end
                local ok, err = pcall(function() s.ObserveCastTerminal(name, uuid(who), spell, action) end)
                if not ok then s.CastLedgerError = s.CastLedgerError or ('cast terminal unreadable: ' .. tostring(err):sub(1,200)) end
            end)
        end
        Ext.Osiris.RegisterListener('UsingSpell', 5, 'after', function(who, spell, spellType, spellElement, action)
            observe('UnexpectedAction', who, nil, { NativeEvent = 'UsingSpell', Role = 'caster', Spell = spell,
                SpellType = spellType, SpellElement = spellElement, Action = action })
        end)
        Ext.Osiris.RegisterListener('AttackedBy', 7, 'after', function(defender, owner, attacker, damageType, amount, cause, action)
            local values = { defender = defender, owner = owner, attacker = attacker }
            for _, role in ipairs({ 'defender', 'owner', 'attacker' }) do
                observe('UnexpectedAction', values[role], nil, { NativeEvent = 'AttackedBy', Role = role,
                    Defender = defender, Owner = owner, Attacker = attacker, DamageType = damageType, Amount = amount, Cause = cause, Action = action })
            end
        end)
    end)
    return Clock
end
return Clock
