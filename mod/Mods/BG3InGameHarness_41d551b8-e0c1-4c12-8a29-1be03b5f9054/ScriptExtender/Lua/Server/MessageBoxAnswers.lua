-- The native boxes of BG3 that a rule opens for one character, and who was asked when one closes.
-- * BG3 sends a box to the player of the character and keeps no character with it. The client
--   answers with the character that its player CONTROLS at that moment, and the server raises
--   MessageBoxYesNoClosed, MessageBoxChoiceClosed or MessageBoxClosed with that one. So the answer
--   about a fallen companion comes with the name of the hero who is selected, and a rule that looks
--   for the asked character loses it.
-- * The text is the name of the box: while one stands, BG3 drops a second one with the same text for
--   the same player. A question with the same text for another character waits for its turn here.
-- * MessageBoxClosed belongs to the box with only an OK button. A Yes or No box and a choice raise
--   only their own event, also when the player closes them with Escape.
local Boxes = { EVENTS = { YesNo = "MessageBoxYesNoClosed", Choice = "MessageBoxChoiceClosed", Ok = "MessageBoxClosed" } }
local ARITY = { YesNo = 3, Choice = 3, Ok = 2 }

-- Osiris gives a character with the name of its template before the GUID.
local function canonical(value)
    local id = type(value) == "string" and value:match("(%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x)$")
    return id and id:lower() or nil
end

-- api: Canonical(value); User(actor), the player that receives its boxes or nil; Open(kind, actor,
-- message, a, b), the native box; Listen(kind, fn) with fn(actor, message, value); Warn(text).
function Boxes.Create(api)
    local engine, rows, heard = {}, {}, {}
    local function open(row) api.Open(row.Kind, row.Actor, row.Message, row.A, row.B) end
    local function show(row) row.Shown = true; open(row) end
    local function same(row, kind, message) return row.Kind == kind and row.Message == message end
    -- Asks `actor`. Asked twice, it keeps one row: BG3 shows one box as well.
    function engine:Ask(kind, actor, message, a, b)
        local asked, user, waits = api.Canonical(actor), api.User(actor), false
        for _, row in ipairs(rows) do
            if same(row, kind, message) then
                if row.Actor == asked then
                    row.User, row.A, row.B = user, a, b
                    open(row)
                    return
                end
                waits = waits or row.User == user
            end
        end
        local row = { Kind = kind, Actor = asked, User = user, Message = message, A = a, B = b }
        rows[#rows + 1] = row
        -- One that waits is opened as well: BG3 drops it while the other stands, and shows it when the
        -- other was lost, so a lost box never silences the next question.
        if waits then open(row) else show(row) end
    end
    -- The character whose box this event closes. A box that nobody opened here keeps the one of the event.
    function engine:Closed(kind, actor, message)
        local by = api.Canonical(actor)
        local user, found = by and api.User(by) or nil, nil
        for index, row in ipairs(rows) do
            if row.Shown and same(row, kind, message) and (user == nil or row.User == nil or row.User == user) then found = index; break end
        end
        if found == nil then return by end
        local row = table.remove(rows, found)
        for _, other in ipairs(rows) do
            if not other.Shown and same(other, kind, message) and other.User == row.User then show(other); break end
        end
        return row.Actor
    end
    -- A box does not outlive its level for sure. BG3 drops this one if it did.
    function engine:LevelStarted()
        for _, row in ipairs(rows) do if row.Shown then show(row) end end
    end
    -- fn(asked, message, value): value is 1 or 0 for YesNo, the text of the button for Choice.
    function engine:On(kind, fn)
        if heard[kind] == nil then
            heard[kind] = {}
            api.Listen(kind, function(actor, message, value)
                local asked = engine:Closed(kind, actor, message)
                for _, listener in ipairs(heard[kind]) do
                    local ok, raised = xpcall(listener, debug.traceback, asked, message, value)
                    if not ok then api.Warn(raised) end
                end
            end)
        end
        heard[kind][#heard[kind] + 1] = fn
    end
    -- What stands or waits, for a scenario.
    function engine:Rows() return rows end
    return engine
end

-- One instance for the whole mod, made by the first rule that needs it: loading this file registers nothing.
function Boxes.Shared()
    if Boxes.Instance then return Boxes.Instance end
    local engine = Boxes.Create({
        Canonical = canonical,
        User = function(actor)
            local ok, user = pcall(function() return Osi.GetReservedUserID(actor) end)
            user = ok and tonumber(user) or nil
            return user and user > 0 and user or nil
        end,
        Open = function(kind, actor, message, a, b)
            if kind == "YesNo" then Osi.OpenMessageBoxYesNo(actor, message)
            elseif kind == "Choice" then Osi.OpenMessageBoxChoice(actor, message, a, b)
            else Osi.OpenMessageBox(actor, message) end
        end,
        Listen = function(kind, fn) Ext.Osiris.RegisterListener(Boxes.EVENTS[kind], ARITY[kind], "after", fn) end,
        Warn = function(text) Ext.Utils.PrintWarning("[BG3 In-Game Harness message box answers] " .. tostring(text)) end,
    })
    Ext.Osiris.RegisterListener("LevelGameplayStarted", 2, "after", function() engine:LevelStarted() end)
    Boxes.Instance = engine
    return engine
end

return Boxes
