-- Client/ExamineReader.lua: it reads the view model of one creature and touches nothing.
local World = dofile('lua-tests/fixtures/client-window-world.lua')
local test = World.Suite()
local HUMAN, BANE = 'h950d45dfg7268g186fg06e6gdc389ff26a28', 'hf9d81192g2a00g67f8g0850g74f775d06cc7'

-- Late: the creature reaches the list after that many ticks, false for never.
local function setup(options)
    options = options or {}
    local w = World.New('HarnessExamine', 'Client/ExamineReader.lua', { Texts = { [HUMAN] = 'Human', [BANE] = 'Bane' } })
    local function creature(id, name)
        local function resistance(kind, answer) return w.Object('ls::VMResistance', { DamageType = kind, Full = answer, NonMagical = answer, Magical = answer }) end
        return w.Object('ls::VMCharacter', { EntityUUID = 'Name_' .. id, Name = name, Title = 'ls::TranslatedStringRepository::s_HandleUnknown',
            StatusEffects = { w.Object('ls::VMStatus', { Name = BANE, StatusId = 'BANE', Duration = 2 }) }, Tags = {},
            Stats = w.Object('ls::VMStats', { Race = w.Object('ls.VMRace', { DisplayName = HUMAN, Type = 'ls.VMRace',
                    GetProperty = function(_, property) if property == 'Type' then return options.NoType and 'ls.VMRace' or 'Humanoid' end end }), NumActiveResistances = 2,
                Health = w.Object('ls::VMHealth', { Value = 7, Max = 9 }), Resistances = { resistance('Fire', 'Resistant'), resistance('Acid', 'None'), resistance('Cold', 255) },
                Passives = { w.Object('ls::VMPassive', { Name = 'Darkvision', PassiveName = 'Darkvision' }) } }) })
    end
    local stranger, wanted, ticks = creature(World.OTHER, 'Stranger'), creature(World.TARGET, 'Bandit'), 0
    local player = w.Object('gui::VMPlayer', { SelectedCharacter = w.Object('ls::VMCharacter', { EntityUUID = options.Foreign and World.OTHER or World.ACTOR }) })
    local context = w.Object('gui::DCCursorText', { CurrentPlayer = player, Data = w.Object('ls::VMData', { PartyCharacters = {},
        Characters = function() return options.Late ~= false and ticks > (options.Late or 0) and { stranger, wanted } or { stranger } end }) })
    local page = w.Visual('ls.UIWidget', { Name = 'CursorText', IsVisible = true, DataContext = context })
    w.OnTick = function() ticks = ticks + 1; w.Pages = options.NoPage and {} or { page } end
    function w.Start(fields)
        local request = { targetUuid = World.TARGET }
        for name, value in pairs(fields or {}) do request[name] = value end
        w.Tick(1); w.Request(request)
    end
    return w
end
local function only(w) assert(#w.Sent == 1, 'replies: ' .. #w.Sent); return w.Sent[1] end

test('reads the model of the creature with texts for handles', function()
    local w = setup(); w.Start(); w.Tick(5)
    local reply = only(w)
    assert(reply.status == 'read' and reply.error == nil and reply.report.source == 'data-Characters')
    local model = reply.report.model
    assert(model.uuid == World.TARGET and model.Name == 'Bandit' and model.health.Value == 7 and model.health.Max == 9 and model.Title == nil)
    assert(model.race.DisplayName == 'Human' and model.race.Type == 'Humanoid' and model.passives[1].Name == 'Darkvision')
    assert(model.statuses[1].Name == 'Bane' and model.statuses[1].StatusId == 'BANE' and #w.Calls == 0)
    assert(w.Saved[1].Path:find('examine%-step%.json$') and w.Saved[1].Value.declared ~= nil)
end)
test('lists the damage types with an answer and names the one below None', function()
    local w = setup(); w.Start(); w.Tick(5)
    local resistances = only(w).report.model.resistances
    assert(#resistances == 2 and resistances[1].DamageType == 'Fire' and resistances[1].Full == 'Resistant')
    assert(resistances[2].DamageType == 'Cold' and resistances[2].Full == 'Vulnerable' and resistances[2].Magical == 'Vulnerable')
end)
test('leaves the type of the race out when only its class can be read', function()
    local w = setup({ NoType = true }); w.Start(); w.Tick(5); assert(only(w).report.model.race.Type == nil)
end)
test('waits for a creature that the client does not know yet', function()
    local w = setup({ Late = 20 }); w.Start(); w.Tick(10); assert(#w.Sent == 0)
    w.Tick(20); assert(only(w).status == 'read' and w.Sent[1].report.polls > 15)
end)
test('says that the creature was never listed, also without a page or for another player', function()
    for listed, options in pairs({ [1] = { Late = false }, [0] = { NoPage = true } }) do
        local w = setup(options); w.Start(); w.Tick(120)
        assert(only(w).error == 'examine-target-not-listed' and w.Sent[1].report.listed == listed)
    end
    local w = setup({ Foreign = true }); w.Start(); w.Tick(120); assert(only(w).error == 'examine-target-not-listed')
    w = setup({ Late = false }); w.Start({ deadline = 6000 }); w.Tick(80); assert(only(w).error == 'examine-target-not-listed')
end)
test('a cancel answers once and the next request is served', function()
    local w = setup({ Late = 15 }); w.Start(); w.Tick(2); w.Request({ cancel = true }); w.Tick(5)
    assert(only(w).error == 'cancelled')
    w.Start({ stepId = 'next' }); w.Tick(20); assert(#w.Sent == 2 and w.Sent[2].stepId == 'next' and w.Sent[2].status == 'read')
end)
test('refuses a malformed or repeated request', function()
    for _, bad in ipairs({ { targetUuid = 'x' }, { actorUuid = 'x' }, { stepId = '..' }, { sequence = 1.5 } }) do
        local w = setup(); w.Start(bad); w.Tick(40); assert(#w.Sent == 0)
    end
    local w = setup(); w.Start(); w.Tick(5); w.Start(); w.Tick(5); assert(#w.Sent == 1)
end)
test()
