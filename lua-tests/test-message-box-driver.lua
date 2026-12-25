-- Client/MessageBoxDriver.lua: it answers the box of the request, touches no other, and leaves none of
-- its own behind. The box is as BG3 gives the ones of OpenMessageBoxYesNo: its text is a handle of the
-- running game, ResStr_<number>, that only Ext.Loca resolves.
local World = dofile('lua-tests/fixtures/client-window-world.lua')
local test = World.Suite()
local TEXT = 'Second Wind: regain half your maximum Hit Points?'
local DRAWN = 'Second Wind:<br>regain  half your maximum Hit Points?'
local HANDLE = 'ResStr_1839274655'
-- Late: no box ever. Stuck: no command closes it.
-- Broken: its command refuses the parameter. Keeps: only No closes it. Untranslated: Loca knows no text.
local function setup(options)
    options = options or {}
    local w = World.New('HarnessMessageBox', 'Client/MessageBoxDriver.lua',
        { Texts = not options.Untranslated and { [HANDLE] = options.Text or DRAWN } or nil })
    w.Open = not options.Late
    local function close(event) if not options.Keeps or event == 'UICancel' then w.Open = false end end
    local function action(event)
        return w.Object('ls::VMAction', { BoundEvent = event, Name = event, ActionCommandParameter = 'parameter-' .. event,
            ActionCommand = w.Command(event, function() if not options.Stuck then close(event) end end,
                options.Broken and function() error('no Noesis object') end or nil) })
    end
    local box = w.Object('ls.DCMessageBox', { TitleProperty = '', TextProperty = options.Plain and DRAWN or HANDLE,
        Actions = options.Buttons or { action('UICancel'), action('UIAccept') } })
    local overhead = w.Visual('ls.UIWidget', { Name = 'Overhead', IsVisible = true, DataContext = w.Object('gui::DCOverhead', {}) })
    local page = w.Visual('ls.UIWidget', { Name = 'MessageBox', IsVisible = true, DataContext = box },
        { w.Visual('TextBlock', { Name = 'Message', Text = options.Text or DRAWN, IsVisible = true }) })
    w.Pages = { overhead }
    w.OnTick = function() w.Pages = w.Open and { overhead, page } or { overhead } end
    w.Ui.FindContext = function(kind) assert(kind == 'ls.DCMessageBox'); return w.Open and box or nil end
    function w.Start(fields)
        local request = { text = TEXT, answer = 'yes' }
        for name, value in pairs(fields or {}) do request[name] = value end
        w.Request(request)
    end
    return w
end
local function only(w) assert(#w.Sent == 1, 'replies: ' .. #w.Sent); return w.Sent[1] end

test('presses the button of the answer by its event, once, and sees the box close', function()
    for answer, event in pairs({ yes = 'UIAccept', no = 'UICancel' }) do
        local w = setup(); w.Start({ answer = answer }); w.Tick(30)
        assert(only(w).status == 'answered' and w.Sent[1].report.closed and #w.Calls == 1)
        assert(w.Calls[1].Name == event and w.Calls[1].Parameter == 'parameter-' .. event)
        assert(w.Saved[1].Path:find('message%-box%-step%.json$') and w.Sent[1].report.box.text.text:find('Second Wind'))
        assert(w.Sent[1].report.box.text.handle == HANDLE and not w.Sent[1].report.left)
    end
end)
test('knows its box by a plain text, and by the drawn one when no handle resolves', function()
    for _, options in ipairs({ { Plain = true }, { Untranslated = true } }) do
        local w = setup(options); w.Start(); w.Tick(30)
        assert(only(w).status == 'answered' and w.Calls[1].Name == 'UIAccept')
        assert((w.Sent[1].report.box.text.drawn == true) == (options.Untranslated == true))
    end
end)
test('says why the command of the answer did not run, once', function()
    local w = setup({ Broken = true }); w.Start(); w.Tick(100)
    assert(only(w).error:find('^message%-box%-answer%-can%-execute%-error') and w.Sent[1].report.left == true and #w.Calls == 0)
end)
test('leaves any other box alone, says what it showed and that it stays', function()
    for _, untranslated in ipairs({ false, true }) do
        local w = setup({ Text = 'Delete this save?', Untranslated = untranslated }); w.Start({ deadline = 8000 }); w.Tick(100)
        assert(only(w).error == 'message-box-never-shown' and w.Sent[1].report.other:find('Delete this save') and #w.Calls == 0)
        assert(w.Open and w.Sent[1].report.left == true)
        assert(w.Sent[1].report.last[2] == 'MessageBox <ls.DCMessageBox>' and w.Sent[1].report.standing.fields ~= nil)
        assert(w.Sent[1].report.tree.texts[1].text == 'Delete this save?')
    end
end)
test('says that no box came, and which pages were open', function()
    -- The deadline of a request stands on a whole second: every start inside that second still hears it.
    for offset = 0, 900, 100 do
        local w = setup({ Late = true }); w.Time = w.Time + offset; w.Start({ deadline = 8000 }); w.Tick(100)
        local report = only(w).report
        assert(w.Sent[1].error == 'message-box-never-shown' and report.other == nil and report.left == false)
        assert(#report.last == 1 and report.last[1] == 'Overhead <gui::DCOverhead>')
    end
end)
test('names the buttons of a box without the wanted one, and a box that stays', function()
    local w = setup({ Buttons = {} }); w.Start(); w.Tick(80)
    assert(only(w).error:find('message%-box%-answer%-button%-missing') and w.Sent[1].report.left == true)
    w = setup({ Stuck = true }); w.Start(); w.Tick(150)
    assert(only(w).error == 'message-box-not-closed' and w.Sent[1].report.left == true)
    assert(w.Count('UIAccept') == 1 and w.Count('UICancel') == 1 and w.Sent[1].report.standing.text.handle == HANDLE)
end)
test('closes its own box with No when the answer does not', function()
    local w = setup({ Keeps = true }); w.Start(); w.Tick(100)
    assert(only(w).error == 'message-box-not-closed' and not w.Open and w.Count('UICancel') == 1)
    assert(w.Sent[1].report.left == false and w.Sent[1].report.tidied == 'pressed')
end)
test('a cancel closes its own box and answers once, and a malformed request does nothing', function()
    local w = setup({ Late = true }); w.Start(); w.Tick(3); w.Request({ cancel = true }); w.Tick(10)
    assert(only(w).error == 'cancelled' and w.Sent[1].report.left == false)
    w = setup(); w.Start(); w.Tick(2); w.Request({ cancel = true }); w.Tick(10)
    assert(only(w).error == 'cancelled' and not w.Open and w.Count('UICancel') == 1 and w.Count('UIAccept') == 0)
    for _, bad in ipairs({ { answer = 'maybe' }, { text = '' }, { text = ('x'):rep(601) }, { stepId = '..' }, { sequence = 1.5 } }) do
        w = setup(); w.Start(bad); w.Tick(30); assert(#w.Calls == 0 and #w.Sent == 0)
    end
end)
test('a sweep takes its own box away, waits for none and touches no other', function()
    local w = setup(); w.Start({ sweep = true, answer = 'no', deadline = 7000 }); w.Tick(20)
    assert(only(w).error == 'swept' and not w.Open and w.Count('UICancel') == 1 and w.Count('UIAccept') == 0 and w.Sent[1].report.left == false)
    w = setup({ Late = true }); w.Start({ sweep = true, answer = 'no', deadline = 7000 }); w.Tick(10)
    assert(only(w).error == 'swept' and w.Sent[1].report.left == false)
    w = setup({ Text = 'Delete this save?' }); w.Start({ sweep = true, answer = 'no', deadline = 7000 }); w.Tick(10)
    assert(only(w).error == 'swept' and w.Open and #w.Calls == 0 and w.Sent[1].report.left == true)
end)
test('serves the next run after one whose authority ended in silence', function()
    local w = setup({ Late = true }); w.Start(); w.Tick(2); w.Authorized = false; w.Tick(2); w.Authorized = true
    w.Open = true; w.Start({ runId = 'next' }); w.Tick(30)
    assert(only(w).runId == 'next' and w.Sent[1].status == 'answered')
end)
test()
