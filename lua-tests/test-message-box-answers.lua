-- Who was asked when a box closes (Server/MessageBoxAnswers.lua), over boxes that
-- answer as BG3 does: with the character that the player controls.
local Double = dofile('lua-tests/fixtures/player-boxes.lua')
local PATH = 'mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/Server/MessageBoxAnswers.lua'
-- BG3 gives a character with the name of its template before the GUID, which names it alone.
local ID, NAME = {}, {}
for index, name in ipairs({ 'host', 'friend', 'other', 'guest' }) do
    local guid = ('%08d-1111-4111-8111-111111111111'):format(index)
    ID[name], NAME[guid] = guid, name
end
local cases = 0
local function world()
    local w = Double.New({ [ID.host] = 1, [ID.friend] = 1, [ID.other] = 1, [ID.guest] = 2 }, { 'Elves_Player_' .. ID.host, 'Elves_Player_' .. ID.guest })
    w.Heard, w.Warnings = {}, {}
    local env = setmetatable({ Osi = w.Osi, Ext = { Osiris = { RegisterListener = w.Listen },
        Utils = { PrintWarning = function(text) w.Warnings[#w.Warnings + 1] = text end } } }, { __index = _G })
    local module = assert(loadfile(PATH, 't', env))()
    assert(next(w.Listeners) == nil, 'loading registers nothing')
    w.Boxes = module.Shared()
    assert(module.Shared() == w.Boxes)
    for _, kind in ipairs({ 'YesNo', 'Choice', 'Ok' }) do
        w.Boxes:On(kind, function(actor, message, value) w.Heard[#w.Heard + 1] = table.concat({ kind, tostring(NAME[actor]), message, tostring(value) }, ' ') end)
    end
    return w
end
local function case(name, fn)
    cases = cases + 1
    local w = world()
    local ok, err = xpcall(function() fn(w, function(expected) assert(table.concat(w.Heard, ',') == expected, table.concat(w.Heard, ',')) end) end, debug.traceback)
    if not ok then error(name .. ': ' .. err, 0) end
end

case('the answer goes to the companion that was asked, not to the selected hero', function(w, heard)
    w.Boxes:Ask('YesNo', ID.friend, 'proceed?'); w.Press(1, 'yes')
    w.Boxes:Ask('YesNo', ID.friend, 'proceed?'); w.Press(1, 'no')
    heard('YesNo friend proceed? 1,YesNo friend proceed? 0')
    assert(#w.Boxes:Rows() == 0)
end)
case('a choice and a box with one button too', function(w, heard)
    w.Boxes:Ask('Choice', ID.friend, 'which?', 'Left', 'Right'); w.Press(1, 'no')
    w.Boxes:Ask('Ok', ID.friend, 'report'); w.Press(1)
    heard('Choice friend which? Right,Ok friend report nil')
end)
case('two of one player with the same question are asked one after the other', function(w, heard)
    w.Boxes:Ask('YesNo', ID.friend, 'proceed?'); w.Boxes:Ask('YesNo', ID.other, 'proceed?')
    assert(#w.Open == 1 and w.Dropped == 1, 'BG3 drops the second one')
    w.Press(1, 'no'); assert(#w.Open == 1); w.Press(1, 'yes')
    heard('YesNo friend proceed? 0,YesNo other proceed? 1')
end)
case('two players with the same question answer for their own', function(w, heard)
    w.Boxes:Ask('YesNo', ID.friend, 'proceed?'); w.Boxes:Ask('YesNo', ID.guest, 'proceed?')
    assert(#w.Open == 2); w.Press(2, 'yes'); w.Press(1, 'no')
    heard('YesNo guest proceed? 1,YesNo friend proceed? 0')
end)
case('another text is another box', function(w, heard)
    w.Boxes:Ask('YesNo', ID.friend, 'one?'); w.Boxes:Ask('YesNo', ID.other, 'two?')
    w.Press(1, 'yes', 'two?'); w.Press(1, 'no', 'one?')
    heard('YesNo other two? 1,YesNo friend one? 0')
end)
case('asked twice, one box and one answer', function(w, heard)
    w.Boxes:Ask('YesNo', ID.friend, 'proceed?'); w.Boxes:Ask('YesNo', ID.friend, 'proceed?')
    w.Press(1, 'yes'); assert(#w.Open == 0 and #w.Boxes:Rows() == 0); heard('YesNo friend proceed? 1')
end)
case('a new question from its own answer opens', function(w, heard)
    local again = true
    w.Boxes:On('YesNo', function(actor) if again then again = false; w.Boxes:Ask('YesNo', actor, 'proceed?') end end)
    w.Boxes:Ask('YesNo', ID.friend, 'proceed?'); w.Press(1, 'no'); assert(#w.Open == 1); w.Press(1, 'yes')
    heard('YesNo friend proceed? 0,YesNo friend proceed? 1')
end)
case('a box that nobody opened here keeps the character of its event', function(w, heard)
    w.Boxes:Ask('YesNo', ID.friend, 'proceed?')
    w.Osi.OpenMessageBoxYesNo(ID.friend, 'of another mod'); w.Press(1, 'yes', 'of another mod')
    heard('YesNo host of another mod 1'); assert(#w.Boxes:Rows() == 1)
end)
case('a player that BG3 does not name is found by the text', function(w, heard)
    w.Boxes:Ask('YesNo', ID.friend, 'proceed?'); w.Users[ID.host] = -1; w.Press(1, 'yes'); heard('YesNo friend proceed? 1')
end)
case('a box that its level took away is shown again', function(w, heard)
    w.Boxes:Ask('YesNo', ID.friend, 'proceed?'); w.Boxes:Ask('YesNo', ID.other, 'proceed?'); w.Open[1] = nil
    w.Listeners.LevelGameplayStarted[1]('EX_Level', 0); w.Listeners.LevelGameplayStarted[1]('EX_Level', 0)
    assert(#w.Open == 1); w.Press(1, 'yes'); w.Press(1, 'no'); heard('YesNo friend proceed? 1,YesNo other proceed? 0')
end)
case('a box that was lost does not silence the next question with its text', function(w, heard)
    w.Boxes:Ask('YesNo', ID.friend, 'proceed?'); w.Open[1] = nil
    w.Boxes:Ask('YesNo', ID.other, 'proceed?'); assert(#w.Open == 1)
    w.Press(1, 'no'); w.Press(1, 'yes'); heard('YesNo friend proceed? 0,YesNo other proceed? 1')
end)
case('one consumer that fails does not silence the rest', function(w)
    local reached = false
    w.Boxes:On('YesNo', function() error('broken') end); w.Boxes:On('YesNo', function() reached = true end)
    w.Boxes:Ask('YesNo', ID.friend, 'proceed?'); w.Press(1, 'yes')
    assert(reached and #w.Warnings == 1 and #w.Listeners.MessageBoxYesNoClosed == 1)
end)
print('Message box answers: ' .. cases .. ' cases passed')
