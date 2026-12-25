local Protocol = Ext.Require("IntroSkipProtocol.lua")
-- Read-only access to the native Dialogue page, shared by the line skip drivers.
local DialoguePage = {}
local function present(value) return type(value) ~= "nil" end

-- Breadth-first search for Dialogue.xaml or Dialogue_c.xaml. Each widget, root or child read spends one of
-- PageSearchLimit reads, so failed child reads are bounded too. The state machine widgets come first.
-- A hidden page is kept only while no visible one turns up.
local function findPage(ui)
    local queue, index, budget, hidden, truncated = {}, 1, Protocol.PageSearchLimit, nil, false
    local function spend()
        if budget <= 0 then truncated = true; return false end
        budget = budget - 1
        return true
    end
    local function enqueue(object) if present(object) then queue[#queue + 1] = object end end
    local widgets = ui.Widgets()
    if type(widgets) == "table" then
        for _, widget in ipairs(widgets) do
            if not spend() then break end
            enqueue(widget)
        end
    end
    if spend() then enqueue(ui.Root()) end
    while index <= #queue do
        local object = queue[index]
        index = index + 1
        if Protocol.Pages[ui.Read(object, "Name")] == true and ui.TypeName(object) == "ls.UIWidget" then
            if ui.Read(object, "IsVisible") == true then return object, "visible" end
            hidden = hidden or object
        else
            local count = ui.Read(object, "VisualChildrenCount")
            if type(count) == "number" and count % 1 == 0 then
                for child = 1, count do
                    if not spend() then break end
                    local read, value = pcall(function() return object:VisualChild(child) end)
                    if read then enqueue(value) end
                end
            end
        end
    end
    if hidden then return hidden, "hidden" end
    return nil, truncated and "limit" or "absent"
end
-- Reads the page, its SelectorSkipCommand and ShowAnswers within this callback. Never raises: a read
-- that raises is the "error" observation and leaves the input path. The command is read only from a
-- gui::DCDialogue whose selected character is the avatar, the checks the wake answer passes natively;
-- any other page is "mistyped" or "foreign" and keeps the input path.
function DialoguePage.Probe(ui, actorUuid)
    local reading = { page = "absent", command = "none", canExecute = "none", answers = "none" }
    local command
    local ok = pcall(function()
        local page, status = findPage(ui)
        reading.page = status
        if not present(page) then return end
        local context = ui.Read(page, "DataContext")
        local character = ui.Read(ui.Read(context, "CurrentPlayer"), "SelectedCharacter")
        local properties, actor = ui.Read(character, "PlayerCharacterProperties"), ui.Read(character, "EntityUUID")
        if ui.TypeName(context) ~= Protocol.DialogueContext then
            reading.command = "mistyped"
        elseif type(actor) ~= "string" or actor:lower() ~= actorUuid:lower()
            or ui.Read(properties, "IsSelectedCharacter") ~= true then
            reading.command = "foreign"
        else
            local value = ui.Read(context, Protocol.Command)
            reading.command = present(value) and "present" or "absent"
            if present(value) then
                command = value
                -- Dialogue.xaml passes CurrentPlayer.PlayerId. SE accepts only a Noesis object or nothing and
                -- unboxes that number on read, so the command is queried and executed without a parameter.
                local read, can = pcall(function() return value:CanExecute() end)
                reading.canExecute = read and type(can) == "boolean" and tostring(can) or "unreadable"
            end
        end
        -- The page shows its selected character's answers, avatar or not, and the input reaches that page.
        local read, shown = pcall(function() return ui.Read(ui.Read(properties, "ActiveDialogue"), "ShowAnswers") end)
        reading.answers = read and type(shown) == "boolean" and tostring(shown) or "unreadable"
    end)
    if not ok then return { page = "error", command = "none", canExecute = "none", answers = "none" } end
    return reading, command
end
return DialoguePage
