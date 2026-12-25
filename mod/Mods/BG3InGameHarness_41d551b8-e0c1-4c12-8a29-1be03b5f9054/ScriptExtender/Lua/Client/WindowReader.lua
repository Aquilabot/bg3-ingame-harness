-- What the client drivers of native windows share: finding a page of the game, reading it and
-- running one of its commands. Every function has to run inside the UI update of the caller
-- (Loop), because a Noesis object is only valid there.
local Reader = {}
local TREE_READS = 6000

function Reader.Uuid(value)
    if value == nil then return nil end
    local text = type(value) == "string" and value or tostring(value)
    local id = text:match("(%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x)$")
    return id and id:lower() or nil
end
function Reader.Now() return tonumber(Ext.Timer.ClockEpoch()) * 1000 end
-- The indexed getter is quiet. GetProperty logs every absent name.
function Reader.Read(object, name)
    if object == nil then return nil end
    local ok, value = pcall(function() return object[name] end)
    if ok then return value end
    return nil
end
-- Follows a path of properties: Path(context, "CurrentPlayer", "UIData").
function Reader.Path(object, ...)
    for _, name in ipairs({ ... }) do object = Reader.Read(object, name) end
    return object
end
function Reader.Rows(collection, limit)
    local result = {}
    if collection == nil then return result end
    pcall(function()
        for index, value in ipairs(collection) do
            if index > limit then break end
            result[#result + 1] = value
        end
    end)
    return result
end
-- What a report can keep of a value: SE gives an enumeration as its name.
function Reader.Scalar(value)
    if type(value) == "boolean" then return value end
    if type(value) == "number" and value == value and math.abs(value) < math.huge then return value end
    if type(value) == "string" then return value:sub(1, 400) end
    return nil
end
function Reader.Fields(object, names)
    local result = {}
    for _, name in ipairs(names) do result[name] = Reader.Scalar(Reader.Read(object, name)) end
    return result
end
-- SE gives a localized text as its handle. The handle of no text at all reads as nothing. A plain text
-- that a script hands to BG3, as OpenMessageBoxYesNo does, gets a handle of the running game: ResStr_<number>.
function Reader.IsHandle(value) return value:match("^h[%xg]+$") ~= nil and #value >= 30 or value:match("^ResStr_%d+$") ~= nil end
function Reader.Text(value)
    if type(value) ~= "string" or value:find("s_HandleUnknown", 1, true) then return nil end
    if not Reader.IsHandle(value) then return value end
    local ok, text = pcall(function() return Ext.Loca.GetTranslatedString(value, "") end)
    return ok and type(text) == "string" and text ~= "" and text or value
end
function Reader.Texts(object, names)
    local result = Reader.Fields(object, names)
    for name, value in pairs(result) do if type(value) == "string" then result[name] = Reader.Text(value) end end
    return result
end
-- A property that the type declares under the name of a member that SE gives every object: the
-- index answers the class of the object for "Type", and GetProperty the property.
function Reader.Declares(object, name)
    if object == nil then return nil end
    local ok, value = pcall(function() return object:GetProperty(name) end)
    return ok and value or nil
end
-- Texts of the game carry markup, and a line break is no difference.
function Reader.Plain(text)
    if type(text) ~= "string" then return nil end
    return (text:gsub("<[^<>]*>", ""):gsub("%s+", " "):gsub("^%s", ""):gsub("%s$", ""))
end

-- The open pages. In a loaded level the state machine can list none, so ui.PageWidgets also
-- reads the canvas. A page may exist without being drawn: Visible says so.
function Reader.Pages(ui)
    local pages, seen = {}, {}
    for _, widget in ipairs((ui.PageWidgets or ui.Widgets)()) do
        local key = tostring(widget)
        if not seen[key] and #pages < 64 then
            seen[key] = true
            local context = Reader.Read(widget, "DataContext")
            pages[#pages + 1] = { Widget = widget, Context = context, Name = Reader.Scalar(Reader.Read(widget, "Name")) or "",
                ContextType = ui.TypeName(context), Visible = Reader.Read(widget, "IsVisible") == true }
        end
    end
    return pages
end
-- The page of that name or with that context, a drawn one before one that is not.
function Reader.Find(pages, name, contextType)
    local hidden
    for _, page in ipairs(pages) do
        if page.Name == name or contextType ~= nil and page.ContextType == contextType then
            if page.Visible then return page end
            hidden = hidden or page
        end
    end
    return hidden
end
function Reader.Names(pages)
    local names = {}
    for index, page in ipairs(pages) do
        names[index] = page.Name .. (page.Visible and "" or " (not drawn)") .. " <" .. tostring(page.ContextType) .. ">"
    end
    return names
end

-- The named elements and the texts of a page, breadth first and bounded.
function Reader.Tree(ui, visual, limit)
    local result = { read = 0, elements = {}, texts = {} }
    local queue, offset, seen = { { visual, true } }, 1, {}
    while queue[offset] ~= nil and result.read < TREE_READS do
        local object, drawn = queue[offset][1], queue[offset][2]
        offset, result.read = offset + 1, result.read + 1
        local visible = Reader.Read(object, "IsVisible")
        drawn = drawn and visible ~= false
        local name, text = Reader.Scalar(Reader.Read(object, "Name")), Reader.Plain(Reader.Read(object, "Text"))
        if name and name ~= "" and #result.elements < limit then
            result.elements[#result.elements + 1] = { name = name, type = ui.TypeName(object), drawn = drawn }
        end
        if text and text ~= "" and not seen[text] and #result.texts < limit then
            seen[text] = true
            result.texts[#result.texts + 1] = { text = text:sub(1, 200), drawn = drawn }
        end
        local count = Reader.Read(object, "VisualChildrenCount")
        for index = 1, type(count) == "number" and math.min(count, 256) or 0 do
            local ok, child = pcall(function() return object:VisualChild(index) end)
            if ok and child ~= nil then queue[#queue + 1] = { child, drawn } end
        end
    end
    result.complete = queue[offset] == nil
    return result
end
-- The first element of that name under a visual, or nil. FindName does not see into a template.
function Reader.Element(visual, wanted)
    local queue, offset = { visual }, 1
    while queue[offset] ~= nil and offset <= TREE_READS do
        local object = queue[offset]
        offset = offset + 1
        if Reader.Scalar(Reader.Read(object, "Name")) == wanted then return object end
        local count = Reader.Read(object, "VisualChildrenCount")
        for index = 1, type(count) == "number" and math.min(count, 256) or 0 do
            local ok, child = pcall(function() return object:VisualChild(index) end)
            if ok and child ~= nil then queue[#queue + 1] = child end
        end
    end
end
-- Every property that the type of an object declares, with the value of the simple ones: what a
-- run needs to say why a wanted name was not there.
function Reader.Declared(object, limit)
    local result = {}
    pcall(function()
        local info, depth, count = object:TypeInfo(), 0, 0
        while info ~= nil and depth < 4 do
            for _, property in ipairs(info.Properties) do
                if count >= limit then return end
                local name = tostring(property.Name)
                if result[name] == nil then
                    local value = Reader.Scalar(Reader.Read(object, name))
                    if value == nil then value = "-" end
                    result[name], count = value, count + 1
                end
            end
            info, depth = info.Base, depth + 1
        end
    end)
    return result
end

-- One command, once. The answer is nil when it ran and the reason when it did not.
function Reader.Execute(command, parameter)
    if command == nil then return "missing" end
    local checked, can = pcall(function() return command:CanExecute(parameter) end)
    if not checked then return "can-execute-error: " .. tostring(can):sub(1, 300) end
    if can ~= true then return "disabled" end
    local ran, failure = pcall(function() command:Execute(parameter) end)
    if not ran then return "execute-error: " .. tostring(failure):sub(1, 300) end
    return nil
end
-- The boxed boolean of the shared styles of the game. A Lua boolean is no Noesis object, and the
-- commands that take one read it from their CommandParameter.
function Reader.Boolean(visual, value)
    local ok, resource = pcall(function() return visual:Resource(value and "TrueValue" or "FalseValue", true) end)
    if not ok or resource == nil or type(resource) == "boolean" then return nil end
    return resource
end

-- Runs step() inside the UI update every `interval` milliseconds until it answers true.
-- closing(reason) runs once in the UI update when the deadline comes, the server cancels or the
-- step raises, and may answer false to be asked again until `grace` milliseconds later.
-- ClockEpoch counts whole seconds and Authorize refuses from the deadline on: with less than one
-- second of grace the clock could step over the closing, and the driver would end without a word.
function Reader.Loop(ui, request, interval, grace, step, closing)
    local loop, ending = {}, nil
    function loop.Stop(reason) ending = ending or reason end
    local limit = request.deadline - math.max(grace, 1000)
    local function once(callback)
        local ok, failure = pcall(function()
            if Ext.UI and type(Ext.UI.Defer) == "function" then Ext.UI.Defer(callback) else callback() end
        end)
        return ok, failure
    end
    local function poll()
        if loop.Closed then return end
        if not ui.Authorize(request) then loop.Closed = true; return end
        if ending == nil and Reader.Now() >= limit then ending = "deadline" end
        local queued, failure = once(function()
            if loop.Closed then return end
            if ending == nil then
                local ok, done = xpcall(step, debug.traceback)
                if not ok then ending = tostring(done):sub(1, 1500) elseif done == true then loop.Closed = true; return end
            end
            if ending ~= nil then
                local ok, done = xpcall(function() return closing(ending) end, debug.traceback)
                if not ok or done ~= false then loop.Closed = true end
            end
        end)
        if not queued then ending = ending or "ui-update-unavailable: " .. tostring(failure):sub(1, 300) end
        Ext.Timer.WaitForRealtime(interval, poll)
    end
    poll()
    return loop
end

return Reader
