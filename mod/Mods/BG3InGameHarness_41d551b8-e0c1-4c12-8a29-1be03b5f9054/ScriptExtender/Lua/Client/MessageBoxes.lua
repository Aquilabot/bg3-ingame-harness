-- Reads the native message box that BG3 shows and knows which ones the harness may close. An unknown box is only
-- described: nobody presses its buttons, because one of them could load, save, overwrite or delete a game.
local MessageBoxes = {
    Context = "ls.DCMessageBox",
    -- A box is listed by the texts and the name that its page gives it, with the reason why answering it is safe. The confirmation that
    -- leaves a campaign is not here: Client/MenuReturn.lua opens that one itself.
    Known = {
        {
            Id = "tutorials",
            -- MessageBoxTutorialsCheck of CharacterCreation.xaml, opened by OpenShowTutorialsQuestion when the page loads.
            Title = "h402bb6d3gff93g4f4fga983g36460a611cab",
            Text = "h86f06e64g4588g4798gb828gf6e0268122af",
            Uuid = "UUIDTutorialsCheck",
            Reason = "It only asks whether the tutorials are shown again. Its command, CheckShowTutorialsQuestion, touches no save."
        },
        {
            Id = "tutorials-welcome-back",
            -- The game itself opens this one, some seconds after the creation page loads and not in every campaign. Its name is
            -- GameMsgID, which other boxes share. Its buttons are UIAccept, Reset Tutorials, and UICancel, Don't Reset.
            Title = "h9ba0158egeb2ag40e8g84f4g23f979fadf09",
            Text = "h6fa04b19g93a0g424ag8cd2g5a1e961affde",
            Reason = "It only offers to forget which tutorials were seen. The harness answers UICancel, which changes nothing."
        }
    }
}

local HANDLE_PATTERN = "^h" .. string.rep("%x", 8) .. "g" .. string.rep("%x", 4)
    .. "g" .. string.rep("%x", 4) .. "g" .. string.rep("%x", 4) .. "g" .. string.rep("%x", 12) .. "$"
local UNTRANSLATED = "__BG3_HARNESS_MESSAGE_BOX_UNTRANSLATED__"
-- BG3 gives the text as TextProperty. The rest are the names that another build may use.
local TEXT_PROPERTIES = { "TextProperty", "MessageProperty", "DescriptionProperty", "Text", "Message" }
local MAX_BUTTONS, MAX_FIELDS, MAX_TEXT = 6, 40, 600

local function translate(handle)
    local read, text = pcall(function() return Ext.Loca.GetTranslatedString(handle, UNTRANSLATED) end)
    if read and type(text) == "string" and text ~= UNTRANSLATED and text ~= "" then return text end
    return nil
end

-- BG3 gives some texts as their handle and some already translated. The text of a box that a script
-- opened has a handle of the running game, which Ext.Loca resolves as well.
local RUNTIME_PATTERN = "^ResStr_%d+$"
local function describeText(value)
    if type(value) ~= "string" or value == "" then return nil end
    if value:match(HANDLE_PATTERN) or value:match(RUNTIME_PATTERN) then return { handle = value, text = (translate(value) or ""):sub(1, MAX_TEXT) } end
    return { text = value:sub(1, MAX_TEXT) }
end

-- The simple properties of an unknown box, by the names its own type declares.
local function readFields(read, box)
    local fields, count = {}, 0
    pcall(function()
        local info = box:TypeInfo()
        for _ = 1, 3 do
            if info == nil then break end
            for _, property in ipairs(info.Properties) do
                local name = tostring(property.Name)
                if count >= MAX_FIELDS then return end
                if fields[name] == nil then
                    local value = read(box, name)
                    local kind = type(value)
                    fields[name] = kind == "string" and value:sub(1, MAX_TEXT)
                        or (kind == "number" or kind == "boolean") and tostring(value) or "<" .. kind .. ">"
                    count = count + 1
                end
            end
            info = info.Base
        end
    end)
    return fields
end

-- `read(object, name)` is the safe property read of the harness. `deep` adds every simple property of the box.
function MessageBoxes.Describe(read, box, deep)
    local seen = { title = describeText(read(box, "TitleProperty")), buttons = {} }
    local uuid = read(box, "UUIDProperty")
    if type(uuid) == "string" and uuid ~= "" then seen.uuid = uuid end
    for _, name in ipairs(TEXT_PROPERTIES) do
        seen.text = describeText(read(box, name))
        if seen.text then seen.textProperty = name; break end
    end
    local actions = read(box, "Actions")
    for index = 1, MAX_BUTTONS do
        local found, action = pcall(function() return actions[index] end)
        if not found or action == nil then break end
        seen.buttons[index] = { event = tostring(read(action, "BoundEvent")), name = describeText(read(action, "Name")) }
    end
    if deep then seen.fields = readFields(read, box) end
    return seen
end

-- The page may drop the markup and change the line breaks of a translated text.
local function plain(text) return text and (text:gsub("<[^>]*>", ""):gsub("%s+", "")) or nil end
local function matches(seen, handle)
    if seen == nil then return nil end
    if seen.handle then return seen.handle == handle and "handle" or nil end
    local expected = plain(translate(handle))
    return expected and plain(seen.text) == expected and "text" or nil
end

-- The listed box, or nil. Its name, a handle or its whole question identify it alone. A translated title could be
-- shared with another box, so it counts only when the question could not be read.
function MessageBoxes.Identify(seen)
    for _, known in ipairs(MessageBoxes.Known) do
        local title, text = matches(seen.title, known.Title), matches(seen.text, known.Text)
        if known.Uuid and seen.uuid == known.Uuid or text or title == "handle" or title and seen.text == nil then return known end
    end
    return nil
end

local function quote(value)
    if value == nil then return "unread" end
    return ('"%s"%s'):format(value.text, value.handle and " (" .. value.handle .. ")" or "")
end

-- One line for an error message.
function MessageBoxes.Summary(seen)
    local buttons = {}
    for index, button in ipairs(seen.buttons) do buttons[index] = button.event .. " " .. quote(button.name) end
    return ("title %s, text %s, buttons [%s]"):format(quote(seen.title), quote(seen.text), table.concat(buttons, "; "))
        :gsub("%s+", " "):sub(1, 1600)
end

return MessageBoxes
