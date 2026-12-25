-- Casts of a created avatar: the first request of a spell waits until BG3 takes it, and a refused
-- cast leaves its native reason in the log, in the assertion and in the error that follow it.
local LUA = 'mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/Server/'
local AVATAR, FOE = '11111111-2222-3333-4444-555555555555', 'aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee'
local STAFF = 'cccccccc-0000-4000-8000-000000000001'
local FLY, CONE, GROUP = 'Projectile_Fly_Spell', 'Zone_EX_Cone', 'cccccccc-0000-4000-8000-000000000002'
local BARRIER, CLOUD, PUNCH = 'Shout_EX_Barrier', 'Target_EX_CloudOfDaggers', 'Target_UnarmedAttack'
local count = 0
local function test(name, run)
    local ok, failure = xpcall(run, debug.traceback)
    if not ok then error(name .. ': ' .. tostring(failure), 0) end
    count = count + 1
end

local function world()
    local w = { Now = 1000, Timers = {}, Order = 0, Printed = {}, Asserts = {}, Errors = {}, Deferred = {}, Sent = {}, Casted = {}, Failed = {},
        -- BG3 answers CantCast this long after an unlock or an equipment change.
        Fresh = 500, Changed = { [AVATAR] = -math.huge, [FOE] = -math.huge }, Weapon = {}, Deaf = {} }
    local created = {}
    local function wait(ms, fn)
        w.Order = w.Order + 1
        w.Timers[#w.Timers + 1] = { At = w.Now + ms, Order = w.Order, Run = fn, Id = w.Order }
        return w.Order
    end
    local function entity(id, at)
        local spells = {}
        for _, spell in ipairs({ BARRIER, CLOUD, PUNCH, FLY, CONE }) do
            spells[#spells + 1] = { Id = { Prototype = spell, OriginatorPrototype = spell, SourceType = 'Boost', Source = id, ProgressionSource = id }, PrepareType = 'AlwaysPrepared', PreferredCastingResource = spell == CONE and GROUP or nil }
        end
        return { Uuid = id, SpellBook = { Spells = spells }, Transform = { Transform = { Translate = at } },
            ActionResources = { Resources = { bonus = { { Level = 0, Amount = 1 } }, slot = { { Level = 2, Amount = 3 }, { Level = 1, Amount = 4 } }, rage = { { Level = 0, Amount = 2 } } } } }
    end
    w.Entities = { [AVATAR] = entity(AVATAR, { 10, 1, 20 }), [FOE] = entity(FOE, { 13, 1.5, 24 }) }
    local STATS = { [FLY] = { SpellType = 'Projectile', TargetRadius = '18', SpellFlags = { 'IsJump', 'CannotTargetCharacter' } }, [CONE] = { SpellType = 'Zone', Shape = 'Cone', Range = 9, Angle = 60 },
        [BARRIER] = { SpellType = 'Shout', UseCosts = 'BonusActionPoint:1' }, [PUNCH] = { SpellType = 'Target', UseCosts = 'ActionPoint:1' },
        [CLOUD] = { SpellType = 'Target', TargetRadius = '18', UseCosts = 'ActionPoint:1;SpellSlotsGroup:1:1:2',
            SpellProperties = { { Functors = { { PropertyContext = { GROUND = true } } } } } } }
    Mods = { BG3InGameHarness = {} }
    Osi = { GetHostCharacter = function() return AVATAR end, IsInForceTurnBasedMode = function() return 0 end, Exists = function() return 1 end, IsDead = function() return 0 end, IsCharacter = function() return 1 end, RequestDeleteTemporary = function() end,
        GetEquippedItem = function(id) return w.Weapon[id] end, GetPosition = function(id) return table.unpack(w.Entities[id].Transform.Transform.Translate) end }
    local requests = setmetatable({}, { __newindex = function(_, _, request)
        local spell, caster = request.Spell.Prototype, request.Caster
        w.Sent[#w.Sent + 1] = { Spell = spell, Caster = caster.Uuid, At = w.Now }
        local refused = w.Now - w.Changed[caster.Uuid] < w.Fresh and 'CantCast' or w.Refuse
        local action = refused and 0 or 77
        -- Its own effect takes the spell from the caster.
        if w.Spends == spell and not refused then
            refused = 'CantCast'
            for index, row in ipairs(caster.SpellBook.Spells) do if row.Id.Prototype == spell then table.remove(caster.SpellBook.Spells, index); break end end
        end
        if w.Cut and not refused then refused = w.Cut end
        wait(60, function()
            local handle = { SpellCastState = { Caster = caster, SpellId = request.Spell, Targets = request.Targets }, ServerSpellCastState = { StoryActionId = action } }
            for _, fn in ipairs(created.SpellCastFinishedEvent or {}) do fn(handle, 'SpellCastFinishedEvent', { Result = refused or 'None' }) end
            local list = refused and w.Failed or w.Casted
            list[#list + 1] = spell
        end)
    end, __len = function() return #w.Sent end })
    Ext = {
        Json = { Stringify = function(row) w.Rows = w.Rows or {}; w.Rows[#w.Rows + 1] = row; return '{' .. row.Result .. '}' end },
        Utils = { Print = function(text) w.Printed[#w.Printed + 1] = text end, PrintWarning = function(text) error(text) end, GenerateGuid = function() return 'cast-guid' end },
        Types = { Serialize = function(value) local r = {}; for k, v in pairs(value) do r[k] = v end; return r end },
        StaticData = { Get = function(id) return { Name = ({ bonus = 'BonusActionPoint', slot = 'SpellSlot', rage = 'Rage' })[id] } end },
        Stats = { Get = function(id) return STATS[id] end }, System = { ServerCastRequest = { NetworkStartRequests = requests } },
        Entity = { Get = function(id) return type(id) == 'table' and id or w.Entities[id] end,
            OnCreate = function(name, fn) created[name] = created[name] or {}; table.insert(created[name], fn) end },
        Timer = { MonotonicTime = function() return w.Now end, WaitFor = wait, WaitForRealtime = wait,
            Cancel = function(id) for index, row in ipairs(w.Timers) do if row.Id == id then table.remove(w.Timers, index); return end end end } }
    Mods.BG3InGameHarness.EntityIdentity = { Canonical = function(value) return type(value) == 'table' and value.Uuid or value end }
    w.Fixture = dofile(LUA .. 'RuntimeFixture.lua')
    local Refusals = dofile(LUA .. 'CastRefusals.lua')
    w.Context = { Defer = function(_, fn) w.Deferred[#w.Deferred + 1] = fn end, DeferCheck = function() end, BeforeCleanup = function() end,
        GetDeadlineEpochMs = function() return 600000 end,
        Assert = function(_, id, ok, _, _, actual) w.Asserts[id] = { Ok = ok, Actual = actual } end,
        Error = function(_, code, message) w.Errors[#w.Errors + 1] = code .. ': ' .. message end }
    function w.Run(ms)
        local limit = w.Now + ms
        while #w.Timers > 0 do
            table.sort(w.Timers, function(a, b) if a.At ~= b.At then return a.At < b.At end; return a.Order < b.Order end)
            if w.Timers[1].At > limit then break end
            local row = table.remove(w.Timers, 1); w.Now = row.At; row.Run()
        end
        w.Now = limit
    end
    -- A new campaign that named its avatar and made its first fixture.
    function w.Start(continuation)
        w.Context.CreatedAvatar = AVATAR
        Refusals.Watch(w.Context, 'example.avatar-casts')
        continuation(w.Context, AVATAR)
    end
    w.Refusals = Refusals
    function w.Equip(id, item) w.Weapon[id], w.Changed[id] = item, w.Now end
    return w
end

test('a boost spell asked for in the poll that follows Osi.Equip is cast', function()
    local w = world()
    w.Start(function(context, avatar)
        local fixture = w.Fixture.Create(context)
        w.Equip(avatar, STAFF)
        fixture:CastSpell(avatar, BARRIER, avatar)
    end)
    w.Run(3000)
    assert(#w.Failed == 0 and #w.Casted == 1 and w.Casted[1] == BARRIER, 'the boost spell is cast')
    assert(w.Sent[1].At - 1000 >= w.Fresh and w.Sent[1].At - 1000 <= 1000, 'about 600 ms after the staff')
    assert(#w.Errors == 0, tostring(w.Errors[1]))
end)
test('a paid cast at a point waits for its new unlock too, and still checks its arguments at once', function()
    local w = world()
    w.Start(function(context, avatar)
        local fixture = w.Fixture.Create(context)
        w.Changed[avatar] = w.Now
        assert(not pcall(fixture.CastSpellAtPosition, fixture, avatar, CLOUD, { 100, 1, 20 }, nil, { Paid = true }), 'out of range')
        fixture:CastSpellAtPosition(avatar, CLOUD, { 13, 1, 20 }, nil, { Paid = true })
        assert(#w.Sent == 0, 'the new spell is not asked for yet')
    end)
    w.Run(3000)
    assert(#w.Casted == 1 and #w.Failed == 0 and #w.Sent == 1, 'one request, taken')
end)
test('a flight and a cone wait for their new unlock too', function()
    local w = world()
    w.Start(function(context, avatar)
        local fixture = w.Fixture.Create(context)
        Osi.FindValidPosition = function() return 13, 1.5, 24 end
        Osi.CreateAt = function() return FOE end
        fixture:SpawnNear(avatar, { Template = 'fd7f2707-8f86-4836-bda8-e0db99c389cc', Offset = { 3, 0, 4 }, Radius = 1 })
        w.Changed[avatar] = w.Now
        fixture:CastFlightAtPosition(avatar, FLY, { 13, 1, 20 })
        w.Cone = function() w.Changed[avatar] = w.Now; fixture:CastZoneAtActor(avatar, CONE, FOE, { 13, 1.5, 24 }, GROUP) end
    end)
    assert(#w.Sent == 0, 'the new flight is not asked for yet')
    w.Run(2000); w.Cone(); assert(#w.Sent == 1, 'the new cone is not asked for yet')
    w.Run(2000)
    assert(#w.Casted == 2 and w.Casted[1] == FLY and w.Casted[2] == CONE and #w.Failed == 0, 'both requests, taken')
end)
test('a spell that settled is not delayed again, and nobody else is delayed', function()
    local w = world()
    w.Start(function(context, avatar)
        local fixture = w.Fixture.Create(context)
        fixture:CastSpell(FOE, PUNCH, avatar)
        assert(#w.Sent == 1, 'an NPC keeps its short turn')
        fixture:CastSpell(avatar, BARRIER, avatar)
        w.Later = function() fixture:CastSpell(avatar, BARRIER, avatar) end
        w.Again = function() w.Equip(avatar, STAFF); fixture:CastSpell(avatar, BARRIER, avatar) end
    end)
    w.Run(2000); assert(#w.Sent == 2)
    w.Later(); assert(#w.Sent == 3, 'the second cast leaves at once')
    w.Run(1000); w.Again(); assert(#w.Sent == 3, 'another weapon renews the wait')
    w.Run(2000); assert(#w.Casted == 4 and #w.Failed == 0)
end)
test('a refused cast tells its native reason in the log, the assertion and the error', function()
    local w = world()
    local run
    w.Start(function(context, avatar)
        run = context
        local fixture = w.Fixture.Create(context)
        context:Assert('before', false, 'm', 'x', 'nothing')
        w.Refuse = 'SpellCastFailReason(InvalidTarget)'
        Mods.BG3InGameHarness.CasterQuiet = { LastChange = function(who) return { What = 'StatusRemoved SELECT', Ago = who == AVATAR and 40 or 0 } end }
        fixture:CastSpellAtPosition(avatar, CLOUD, { 13, 1.5, 24 }, nil, { Paid = true })
    end)
    w.Run(3000)
    assert(#w.Failed == 1 and #w.Printed == 1 and w.Printed[1] == '[BG3 In-Game Harness cast refused] {InvalidTarget}', tostring(w.Printed[1]))
    local row = w.Rows[1]
    assert(row.Scenario == 'example.avatar-casts' and row.Spell == CLOUD and row.Caster == AVATAR and row.Action == 0)
    assert(row.Targets[1].Flat == 5 and row.Targets[1].Rise == 0.5 and row.Targets[1].Position[1] == 13)
    assert(row.Changed.What == 'StatusRemoved SELECT' and row.Changed.Ago == 40, 'the last change of the caster is not in the row')
    assert(row.Has.SpellSlot == '1:4 2:3' and row.Has.Rage == nil and row.Book[1] == 'Boost/AlwaysPrepared')
    run:Assert('cast', false, 'm', 'CastedSpell', 'CastSpellFailed')
    run:Assert('fine', true, 'm', 'x', 'y')
    run:Assert('mute', false, 'm')
    run:Error('fixture-readiness-timeout', 'effect')
    assert(w.Asserts.before.Actual == 'nothing', 'nothing was refused yet')
    assert(w.Asserts.cast.Actual:find('^CastSpellFailed %[BG3 ended 1 cast%(s%) with a reason: InvalidTarget ' .. CLOUD .. ' of ' .. AVATAR:gsub('%-', '%%-') .. ' action 0%]$'), w.Asserts.cast.Actual)
    assert(w.Asserts.fine.Actual == 'y' and w.Asserts.mute.Actual:find('InvalidTarget', 1, true))
    assert(w.Errors[1]:find('^fixture%-readiness%-timeout: effect %[BG3 ended 1'), w.Errors[1])
end)
test('a cast that goes through and a cast of another run leave nothing', function()
    local w = world()
    w.Start(function(context, avatar) w.Fixture.Create(context):CastSpell(avatar, BARRIER, avatar) end)
    w.Run(3000)
    assert(#w.Casted == 1 and w.Rows == nil)
    for _, fn in ipairs(w.Deferred) do fn() end
    w.Refuse = 'CantCast'
    w.Fixture.Create({ Defer = function() end, DeferCheck = function() end, Error = function() end }):CastSpell(FOE, PUNCH, AVATAR)
    w.Run(1000)
    assert(#w.Failed == 1 and w.Rows == nil, 'the watch ended with its run')
end)
test('a cast that takes its own spell away is told from a refused one', function()
    local w = world()
    local fixture
    w.Start(function(context) fixture = w.Fixture.Create(context) end)
    assert(not w.Refusals.SpentItself(FOE, PUNCH), 'nothing was cast yet')
    -- Refused before it began, and cut while it ran with the spell still in the book.
    w.Refuse = 'CantCast'; fixture:CastSpell(FOE, PUNCH, AVATAR); w.Run(1000)
    assert(not w.Refusals.SpentItself(FOE, PUNCH), 'a refused cast passed for one that ran')
    w.Refuse, w.Cut = nil, 'CantCast'; fixture:CastSpell(FOE, PUNCH, AVATAR); w.Run(1000)
    assert(not w.Refusals.SpentItself(FOE, PUNCH), 'a cast that BG3 cut passed for one that spent itself')
    -- The spell left the book for another reason: before a refused cast began, or while BG3 cut a running one.
    local spells = w.Entities[FOE].SpellBook.Spells
    local function lost(refuse, cut)
        w.Refuse, w.Cut = refuse, cut
        fixture:CastSpell(FOE, PUNCH, AVATAR)
        w.Entities[FOE].SpellBook.Spells = {}
        w.Run(1000)
        w.Entities[FOE].SpellBook.Spells = spells
        assert(#w.Rows[#w.Rows].Book == 0 and w.Rows[#w.Rows].Spent == nil)
        return w.Refusals.SpentItself(FOE, PUNCH)
    end
    assert(not lost('CantCast', nil) and w.Rows[3].Action == 0, 'a refused cast without its spell passed for one that ran')
    assert(not lost(nil, 'InvalidTarget') and w.Rows[4].Action == 77, 'a cast cut for another reason passed for one that spent itself')
    w.Refuse, w.Cut, w.Spends = nil, nil, PUNCH; fixture:CastSpell(FOE, PUNCH, AVATAR); w.Run(1000)
    assert(w.Refusals.SpentItself(FOE, PUNCH) and not w.Refusals.SpentItself(FOE, FLY) and not w.Refusals.SpentItself(AVATAR, PUNCH))
    assert(#w.Rows == 5 and w.Rows[5].Spent == true and w.Rows[5].Action == 77 and w.Rows[1].Spent == nil and w.Rows[2].Spent == nil)
    w.Context:Assert('effect', false, 'm')
    local _, told = w.Asserts.effect.Actual:gsub('it ran, and its caster no longer had the spell', '')
    assert(told == 1, w.Asserts.effect.Actual)
    -- The next cast of the same spell counts by itself.
    w.Spends = nil
    table.insert(w.Entities[FOE].SpellBook.Spells, { Id = { Prototype = PUNCH, OriginatorPrototype = PUNCH, SourceType = 'Boost', Source = FOE, ProgressionSource = FOE }, PrepareType = 'AlwaysPrepared' })
    fixture:CastSpell(FOE, PUNCH, AVATAR); w.Run(3000)
    assert(#w.Casted == 1 and not w.Refusals.SpentItself(FOE, PUNCH), 'the mark outlived its cast')
    for _, fn in ipairs(w.Deferred) do fn() end
    assert(not w.Refusals.SpentItself(FOE, PUNCH), 'the watch ended with its run')
end)
test('an assertion that passes stays as it was, and a long value keeps the reason', function()
    local w = world()
    w.Start(function(context) w.Refuse = 'InvalidTarget'; w.Fixture.Create(context):CastSpell(FOE, PUNCH, AVATAR) end)
    -- A second request for the same scenario adds no second reason.
    w.Refusals.Watch(w.Context, 'example.avatar-casts')
    w.Run(1000)
    w.Context:Assert('refused-as-expected', true, 'm', 'x', 'y')
    w.Context:Assert('short', false, 'm', 'x', 'y')
    w.Context:Assert('long', false, 'm', 'x', ('e'):rep(5000))
    w.Context:Error('long', ('e'):rep(5000))
    assert(#w.Rows == 1 and w.Asserts['refused-as-expected'].Actual == 'y')
    assert(select(2, w.Asserts.short.Actual:gsub('BG3 ended', '')) == 1, w.Asserts.short.Actual)
    assert(#w.Asserts.long.Actual == 4000 and w.Asserts.long.Actual:find('InvalidTarget', 1, true), 'the reason was cut off')
    assert(#w.Errors[1] == #'long: ' + 4000 and w.Errors[1]:find('InvalidTarget', 1, true), 'the reason of the error was cut off')
end)
test('a scenario that is watched again after a refusal keeps one list', function()
    local w = world()
    local fixture
    w.Start(function(context) fixture = w.Fixture.Create(context) end)
    w.Refuse = 'CantCast'
    fixture:CastSpell(FOE, PUNCH, AVATAR); w.Run(1000)
    w.Refusals.Watch(w.Context, 'example.avatar-casts')
    fixture:CastSpell(FOE, PUNCH, AVATAR); w.Run(1000)
    w.Context:Assert('twice', false, 'm')
    local text, told = w.Asserts.twice.Actual:gsub('BG3 ended', '')
    assert(told == 1 and w.Asserts.twice.Actual:find('^BG3 ended 2 cast'), text)
end)
test('a crowd that casts does not hide the last refusal, and the log stays short', function()
    local w = world()
    local fixture
    w.Start(function(context) fixture = w.Fixture.Create(context) end)
    w.Refuse = 'CantCast'
    for _ = 1, 60 do fixture:CastSpell(FOE, PUNCH, AVATAR); w.Run(200) end
    w.Refuse = 'InvalidTarget'
    fixture:CastSpell(FOE, PUNCH, AVATAR); w.Run(200)
    w.Context:Assert('last', false, 'm')
    assert(#w.Failed == 61 and #w.Printed == 40, #w.Printed .. ' lines')
    assert(w.Asserts.last.Actual:find('^BG3 ended 61 cast') and w.Asserts.last.Actual:find('; InvalidTarget ' .. PUNCH .. ' of ' .. FOE .. ' action 0', 1, true), w.Asserts.last.Actual)
end)
print('Cast refusals: ' .. count .. ' tests passed')
