-- Client/RollWindowDriver.lua: it leads a dialogue to its roll and the roll to its end, with commands only.
local World = dofile('lua-tests/fixtures/client-window-world.lua')
local test = World.Suite()
local STEP, ROLL = 'h234e3a1fg02bfgfd88gd708g318b1ff70c19', 'h413cd7begded1g05a6g372ega573fde087fd'
local TEXTS = { [STEP] = 'Step back.', [ROLL] = 'Persuade <i>them</i>.' }

-- The roll window as ActiveRoll.xaml describes it: an introduction that ends by itself, a die that
-- waits for the player, two phases that pass by themselves and a result that waits for Continue.
local function setup(options)
    options = options or {}
    local w = World.New('HarnessRollWindow', 'Client/RollWindowDriver.lua', { Texts = TEXTS })
    local roll = { State = 'IntroductionAnimation', Since = 0, Drawn = options.Drawn ~= false }
    w.Roll = roll
    local function enter(state) roll.State, roll.Since = state, 0 end
    local modifier = w.Object('ls::VMBoostModifier', { Name = 'Guidance', AdditionalValue = '+1d4', BoostType = 'Dice',
        SourceVM = w.Object('ls::VMStatus', { Name = 'Guidance' }), DiceTypeSet = w.Object('ls::VMDice', { Amount = 1 }) })
    local context = w.Object('gui::DCActiveRoll', {
        RollState = function() return roll.State end, TargetNumber = 10, SkillOrAbility = 'Persuasion', SelectedDialogueLine = 'Persuade them.',
        FinalResult = function() return roll.State == 'ResultReady' and 17 or 0 end, CanRespondToCommands = true,
        BoostModifierList = { w.Object('ls::VMActiveRollBoost', { BoostModifier = modifier, MinBonusValue = 1, MaxBonusValue = 4 }) }, SelectedBoostModifierList = {},
        UserTriggeredNextPhaseCommand = w.Command('next', function(parameter)
            assert(parameter == w.True, 'the command takes the boxed TrueValue')
            if roll.State == 'WaitForStart' and not options.DeafCommand then enter('StartRoll') end
        end),
        ContinueCommand = w.Command('continue', function() if not options.Stuck then roll.Done = true end end, function() return roll.State == 'ResultReady' end),
    })
    local widget = w.Visual('ls.UIWidget', { Name = 'ActiveRoll', DataContext = context, IsVisible = function() return roll.Drawn end },
        { w.Visual('TextBlock', { Name = 'DifficultyClass', Text = '<b>10</b>', IsVisible = true }) })
    local other = w.Visual('ls.UIWidget', { Name = 'Overhead', IsVisible = true, DataContext = w.Object('gui::DCOverhead', {}) })

    -- The dialogue in front of it: a line, an answer that leads on, a line, the answers with the roll.
    local talk = { Page = 1, Seen = 0 }
    w.Talk = talk
    local function answer(index, text, isRoll, enabled)
        return w.Object('ls::VMAnswer', { BodyText = text, AnswerIdx = index, Enabled = enabled ~= false,
            AnswerTags = { w.Object('ls::VMTag', { IsRoll = isRoll == true }) } })
    end
    local pages = options.Pages or { false, { answer(1, 'Attack.'), answer(2, 'Step back.') }, false,
        { answer(1, 'Lie.', true), answer(2, '[PERSUASION] Persuade them.', true), answer(3, 'Leave.') } }
    w.Answer = answer
    local actor = options.Actor or World.ACTOR
    local dialogue = w.Object('ls::VMDialogue', { ShowAnswers = function() return pages[talk.Page] ~= false end,
        Answers = function() return pages[talk.Page] or {} end, SpeakerName = 'Bandit', BodyText = 'Line' })
    local dialogueWidget = w.Visual('ls.UIWidget', { Name = 'Dialogue', IsVisible = true, DataContext = w.Object('gui::DCDialogue', {
        CurrentPlayer = w.Object('gui::VMPlayer', { SelectedCharacter = w.Object('ls::VMCharacter', { EntityUUID = 'S_Player_' .. actor,
            PlayerCharacterProperties = w.Object('ls::VMPlayerProperties', { ActiveDialogue = dialogue }) }) }),
        SelectorSkipCommand = w.Command('skip', function() if pages[talk.Page] == false then talk.Page = talk.Page + 1 end end),
        SelectAnswerCommand = w.Command('answer', function(chosen)
            if talk.Page == #pages then talk.Roll = true else talk.Page = talk.Page + 1 end
            talk.Last = chosen.BodyText
        end) }) })
    w.OnTick = function()
        w.Pages = { other }
        if options.Dialogue and not talk.Roll then w.Pages[2] = dialogueWidget end
        local open = not options.Dialogue or talk.Roll
        if options.Never then open = false end
        if options.Left and not talk.Roll then roll.State, open = 'ResultReady', true end
        if open and not (roll.Done and not options.Undrawn) then w.Pages[#w.Pages + 1] = widget end
        if roll.Done and options.Undrawn then roll.Drawn = false end
        if options.Left and talk.Roll and not roll.Fresh then roll.Fresh = true; enter('IntroductionAnimation') end
        if open and not (options.Left and not talk.Roll) then
            roll.Since = roll.Since + 1
            if roll.State == 'IntroductionAnimation' and roll.Since > 8 then enter('WaitForStart')
            elseif roll.State == 'StartRoll' and roll.Since > 12 then enter('StopRoll')
            elseif roll.State == 'StopRoll' and roll.Since > 5 then enter('ResultReady') end
        end
    end
    function w.Start(fields)
        local request = { dialogue = options.Dialogue == true, answers = options.Dialogue and { ROLL, STEP } or {} }
        for name, value in pairs(fields or {}) do request[name] = value end
        w.Tick(1); w.Request(request)
    end
    return w
end
local function only(w) assert(#w.Sent == 1, 'replies: ' .. #w.Sent); return w.Sent[1] end

test('presses a scripted roll to its result and continues', function()
    local w = setup(); w.Start(); w.Tick(100)
    local reply = only(w)
    assert(reply.status == 'finished' and reply.error == nil and reply.report.closed)
    assert(w.Count('continue') == 1 and w.Count('next') >= 1 and w.Roll.Done)
    local phases = {}
    for _, row in ipairs(reply.report.states) do phases[#phases + 1] = row.RollState end
    assert(table.concat(phases, ' ') == 'IntroductionAnimation WaitForStart StartRoll StopRoll ResultReady', table.concat(phases, ' '))
    assert(reply.report.result.FinalResult == 17 and reply.report.states[1].Boosts[1].Source == 'Guidance')
    assert(reply.report.tree.texts[1].text == '10', 'the tree of the window is in the report')
    assert(w.Saved[1].Path:find('roll%-window%-step%.json$'))
end)
test('a window that exists without being drawn is driven too', function()
    local w = setup({ Drawn = false }); w.Start(); w.Tick(100)
    local reply = only(w)
    assert(reply.status == 'finished' and reply.report.states[1].Drawn == false)
end)
test('says that a window whose command moves nothing was not finished', function()
    local w = setup({ DeafCommand = true }); w.Start({ deadline = 9000 }); w.Tick(120)
    assert(only(w).error == 'roll-window-not-finished' and w.Sent[1].report.left == true and w.Count('next') >= 3 and w.Count('continue') == 0)
end)
test('leads the dialogue to the wanted roll by the texts of its answers', function()
    local w = setup({ Dialogue = true }); w.Start(); w.Tick(200)
    local reply = only(w)
    assert(reply.status == 'finished', tostring(reply.error))
    assert(#reply.report.chosen == 2 and reply.report.chosen[1].answer == STEP and reply.report.chosen[2].answer == ROLL)
    assert(w.Talk.Last == '[PERSUASION] Persuade them.' and reply.report.lines == 2)
end)
test('takes an offered roll when the wanted answer is not there', function()
    local w = setup({ Dialogue = true }); w.Start({ answers = { STEP } }); w.Tick(200)
    local reply = only(w)
    assert(reply.status == 'finished' and reply.report.chosen[2].answer == 'roll' and w.Talk.Last == 'Lie.')
end)
test('says what was offered when no answer leads to a roll', function()
    local w = setup({ Dialogue = true }); w.Start({ answers = { ROLL } }); w.Tick(60)
    local reply = only(w)
    assert(reply.status == 'error' and reply.error:find('roll%-window%-answer%-not%-offered'))
    assert(reply.report.answers[1].offered[2].text == 'Step back.' and w.Count('answer') == 0)
end)
test('leaves the dialogue of another character alone', function()
    local w = setup({ Dialogue = true, Actor = World.OTHER }); w.Start({ deadline = 9000 }); w.Tick(100)
    local reply = only(w)
    assert(reply.status == 'error' and reply.error == 'roll-window-dialogue-not-answered' and reply.report.foreign == World.OTHER)
    assert(#w.Calls == 0)
end)
test('ignores the undrawn window that an earlier roll left behind', function()
    local w = setup({ Dialogue = true, Left = true, Drawn = false }); w.Start(); w.Tick(200)
    local reply = only(w)
    assert(reply.status == 'finished' and #reply.report.chosen == 2, tostring(reply.error) .. ' ' .. #reply.report.chosen)
    assert(reply.report.states[1].RollState == 'IntroductionAnimation')
end)
test('a window that stays behind its Continue ends the step and says so', function()
    local w = setup({ Stuck = true }); w.Start(); w.Tick(150)
    local reply = only(w)
    assert(reply.status == 'finished' and reply.report.closed == false)
    w = setup({ Undrawn = true }); w.Start(); w.Tick(100)
    assert(only(w).report.closed == true)
end)
test('a window that never opens is reported before the deadline with the pages that were open', function()
    local w = setup({ Never = true }); w.Start({ deadline = 9000 }); w.Tick(100)
    local reply = only(w)
    assert(reply.error == 'roll-window-never-opened' and reply.report.last[1] == 'Overhead <gui::DCOverhead>')
    assert(w.Time > 9000 and #w.Sent == 1 and reply.report.left == false)
    -- One that is still there covers what runs next.
    w = setup(); w.Start({ deadline = 3000 }); w.Tick(40)
    assert(only(w).error == 'roll-window-not-finished' and w.Sent[1].report.left == true)
end)
test('cancel answers once and nothing is pressed after it', function()
    local w = setup(); w.Start(); w.Tick(4)
    w.Request({ cancel = true }); w.Tick(3)
    assert(only(w).error == 'cancelled')
    local calls = #w.Calls; w.Tick(60); assert(#w.Calls == calls and #w.Sent == 1)
end)
test('a withdrawn arm stops the driver without a word', function()
    local w = setup(); w.Start(); w.Tick(2); w.Authorized = false
    local calls = #w.Calls; w.Tick(60); assert(#w.Calls == calls and #w.Sent == 0)
end)
test('refuses a malformed, repeated or foreign request', function()
    for _, bad in ipairs({ { runId = '../x' }, { stepId = 'a b' }, { sequence = 0 }, { actorUuid = 'x' }, { answers = { 'text' } }, { answers = 'x' }, { dialogue = 'yes' } }) do
        local w = setup(); w.Start(bad); w.Tick(40); assert(#w.Calls == 0 and #w.Sent == 0)
    end
    local w = setup(); w.Start(); w.Tick(100); w.Roll.Done, w.Roll.State = false, 'WaitForStart'; w.Start(); w.Tick(40); assert(#w.Sent == 1)
end)
test()
