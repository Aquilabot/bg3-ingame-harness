-- CharacterCreation.xaml binds SelectableClasses to SelectedClass.
-- Keep the native item and wait for stable read-back before continuing creation.
-- VMSelectableClass exposes no Guid (every item reads back empty). Vanilla
-- DataTemplates.xaml derives the class icon from IDString, the ClassDescription Name.
local ClassSelection = {}
local function read(object, key)
    local ok, value = pcall(function() return object[key] end)
    if ok then return value end
end
local function readIdString(object)
    -- Only GetProperty: the first probe also indexed Name and closed BG3.
    local ok, value = pcall(function() return object:GetProperty("IDString") end)
    if ok and value ~= nil then return tostring(value) end
end
local function className(uuid)
    local ok, name = pcall(function()
        local definition = Ext.StaticData.Get(uuid, "ClassDescription")
        return definition and definition.Name
    end)
    if ok and name ~= nil and tostring(name) ~= "" then return tostring(name) end
end
function ClassSelection.Select(creation, plan, state, get, set, idOf, nameOf)
    if plan.classUuid == nil then return true end
    get = get or read
    set = set or function(object, key, value) return pcall(function() object[key] = value end) end
    idOf, nameOf = idOf or readIdString, nameOf or className
    local selection = state.ClassSelection or {}
    state.ClassSelection = selection
    selection.Verified = false
    local wanted = nameOf(plan.classUuid:lower())
    if wanted == nil then return false, "class-definition-unavailable" end
    local matches, item = 0, nil
    local ok = pcall(function()
        for index, candidate in ipairs(get(creation, "SelectableClasses")) do
            if index > 256 then error("class-list-limit") end
            if idOf(candidate) == wanted then matches, item = matches + 1, candidate end
        end
    end)
    if not ok then return false, "class-list-unavailable" end
    if matches == 0 and not selection.Reported and Ext ~= nil and Ext.Utils ~= nil then
        selection.Reported = true
        local rows = {}
        pcall(function()
            for index, candidate in ipairs(get(creation, "SelectableClasses")) do
                if index > 24 then break end
                rows[#rows + 1] = tostring(idOf(candidate))
            end
        end)
        Ext.Utils.Print("[BG3 In-Game Harness class selection] wanted=" .. wanted .. " candidates=" .. table.concat(rows, ";"):sub(1, 3000))
    end
    if matches ~= 1 then return false, matches == 0 and "class-not-found" or "class-ambiguous" end
    local current = get(creation, "SelectedClass")
    if current == nil or idOf(current) ~= wanted then
        selection.LastSample = nil
        if selection.Written then return false, "class-selection-pending" end
        selection.Written = true
        local written = set(creation, "SelectedClass", item)
        return false, written and "class-selection-pending" or "class-write-rejected"
    end
    if selection.LastSample ~= wanted then
        selection.LastSample = wanted
        return false, "class-selection-settling"
    end
    selection.ClassUuid, selection.ClassName, selection.Verified = plan.classUuid:lower(), wanted, true
    return true
end
return ClassSelection
