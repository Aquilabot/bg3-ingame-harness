-- The boxes of BG3 as its executable opens and answers them: a box goes to the player of its character, a
-- second one with the text of one that stands is dropped, and the answer comes with the character
-- that the player controls then, never with the one of the box.
-- listen(name, fn) receives what the product registers; users is actor -> player.
local Boxes = { EVENTS = { YesNo = 'MessageBoxYesNoClosed', Choice = 'MessageBoxChoiceClosed', Ok = 'MessageBoxClosed' } }
function Boxes.New(users, controlled)
    local w = { Users = users, Controlled = controlled, Open = {}, Dropped = 0, Listeners = {} }
    local function open(kind) return function(actor, message, a, b)
        local user = assert(users[actor], 'a box needs a player')
        for _, box in ipairs(w.Open) do if box.User == user and box.Message == message then w.Dropped = w.Dropped + 1; return end end
        w.Open[#w.Open + 1] = { Kind = kind, User = user, Message = message, Values = kind == 'Choice' and { yes = a, no = b } or { yes = 1, no = 0 } }
    end end
    w.Osi = { OpenMessageBoxYesNo = open('YesNo'), OpenMessageBoxChoice = open('Choice'), OpenMessageBox = open('Ok'), GetReservedUserID = function(actor) return users[actor] end }
    function w.Listen(name, arity, _, fn) w.Listeners[name] = w.Listeners[name] or {}; table.insert(w.Listeners[name], fn) end
    -- The player answers the first box with that text, or its first one.
    function w.Press(user, answer, message)
        for index, box in ipairs(w.Open) do
            if box.User == user and (message == nil or box.Message == message) then
                -- The reply leaves before the box closes: what the product opens for it arrives later.
                table.remove(w.Open, index)
                local name = Boxes.EVENTS[box.Kind]
                for _, fn in ipairs(w.Listeners[name] or {}) do
                    if box.Kind == 'Ok' then fn(controlled[user], box.Message) else fn(controlled[user], box.Message, box.Values[answer]) end
                end
                return true
            end
        end
        return false
    end
    return w
end
return Boxes
