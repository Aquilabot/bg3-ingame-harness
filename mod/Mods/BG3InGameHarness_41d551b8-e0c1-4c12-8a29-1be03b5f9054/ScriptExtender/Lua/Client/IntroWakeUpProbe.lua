local Protocol = Ext.Require("IntroWakeUpProtocol.lua")
local Probe = {}
local PROPERTIES_PER_PAGE = 11
local function text(value, limit)
    if type(value) ~= "string" then return "unavailable" end
    return value:gsub("%c", " "):sub(1, limit)
end
local function same(left, right)
    return type(left) ~= "nil" and type(right) ~= "nil" and left == right
end

-- Inspect only the two native answer models already present in the owned wake-up UI.
-- No value from this capture authorizes selecting a response.
function Probe.Capture(ui, request, answers, buttons, guard)
    if #answers ~= 2 or #buttons ~= 2 then return false end
    local contexts = {}
    for index, answer in ipairs(answers) do
        if ui.TypeName(answer) ~= "gui::VMDialogueAnswer" then return false end
        contexts[index] = ui.Read(answer, "CtxAnswer")
        if type(contexts[index]) == "nil" or ui.TypeName(contexts[index]) ~= "ls.VMContextTransString" then return false end
    end
    local files = 0
    local function persist(kind, classIndex, pageIndex, data)
        guard()
        files = files + 1
        if files > 13 then error("wakeup-model-probe-file-limit") end
        local record = Protocol.Message(request, "select-wakeup-answer")
        record.phase, record.classIndex, record.pageIndex = kind, classIndex, pageIndex
        record.probeIndex, record.probeLimit, record.capturedAtEpochMs = files, 13, tonumber(Ext.Timer.ClockEpoch()) * 1000
        record.capture = data
        local encoded = Ext.Json.Stringify(record)
        if type(encoded) ~= "string" or #encoded > 8192 then error("wakeup-model-probe-too-large") end
        local path = "BG3InGameHarness/TestHarness/runs/" .. request.runId
            .. "/intro-wakeup-models-" .. string.format("%02d", files) .. "-class-" .. classIndex .. "-page-" .. pageIndex .. ".json"
        if Ext.IO.SaveFile(path, encoded) ~= true or Ext.IO.LoadFile(path) ~= encoded then error("wakeup-model-probe-write-failed") end
        guard()
    end
    local function attempt(report, callback)
        local ok, value = pcall(callback)
        if not ok then report.readErrors = report.readErrors + 1; return nil end
        return value
    end
    local function key(report, value)
        if type(value) == "nil" then return "unavailable" end
        return text(attempt(report, function() return tostring(value) end), 64)
    end
    local function nativeType(report, value)
        if type(value) == "nil" then return "unavailable" end
        return text(attempt(report, function() return ui.TypeName(value) end), 48)
    end
    local function scalar(report, object, name)
        local value = attempt(report, function() return ui.Read(object, name) end)
        local kind = type(value)
        if kind == "string" then
            local captured = text(value, 48)
            return kind, captured, captured ~= value
        end
        if kind == "boolean" then return kind, value end
        if kind == "number" and value > -math.huge and value < math.huge then return kind, value end
        if kind == "nil" then return "nil-or-unreadable", "unavailable" end
        return "object", nativeType(report, value)
    end
    for classIndex, models in ipairs({ answers, contexts }) do
        guard()
        local report = { readErrors = 0, inspected = 0, limit = 64, truncated = false,
            nativeType = ui.TypeName(models[1]) }
        report.firstKey, report.secondKey = key(report, models[1]), key(report, models[2])
        local info = attempt(report, function() return models[1]:TypeInfo() end)
        local properties = info and attempt(report, function() return ui.Read(info, "Properties") end)
        report.typeInfoPresent, report.propertiesPresent = type(info) ~= "nil", type(properties) ~= "nil"
        local rows = {}
        if type(properties) ~= "nil" then
            local scanned, failure = pcall(function()
                for index, descriptor in ipairs(properties) do
                    if index > 64 then report.truncated = true; break end
                    report.inspected = index
                    local name = attempt(report, function() return ui.Read(descriptor, "Name") end)
                    local contentType = attempt(report, function() return ui.Read(descriptor, "ContentType") end)
                    local typeName = contentType and attempt(report, function() return ui.Read(contentType, "Name") end)
                    local row = { name = text(name, 32), contentType = text(typeName, 32) }
                    if type(typeName) ~= "string" then row.contentType = key(report, contentType):sub(1, 32) end
                    local firstClipped, secondClipped
                    if type(name) == "string" and #name <= 256 and name ~= "" then
                        row.firstKind, row.first, firstClipped = scalar(report, models[1], name)
                        row.secondKind, row.second, secondClipped = scalar(report, models[2], name)
                    else row.firstKind, row.secondKind = "invalid-name", "invalid-name" end
                    row.clipped = (type(name) == "string" and row.name ~= name and "n" or "")
                        .. (type(typeName) == "string" and row.contentType ~= typeName and "t" or "")
                        .. (firstClipped and "1" or "") .. (secondClipped and "2" or "")
                    rows[#rows + 1] = row
                end
            end)
            if not scanned then report.readErrors = report.readErrors + 1; report.failure = text(tostring(failure), 128) end
        end
        local totalPages = math.max(1, math.ceil(#rows / PROPERTIES_PER_PAGE))
        for page = 1, totalPages do
            local data = {}
            for name, value in pairs(report) do data[name] = value end
            data.pageCount, data.properties = totalPages, {}
            for index = (page - 1) * PROPERTIES_PER_PAGE + 1, math.min(page * PROPERTIES_PER_PAGE, #rows) do
                data.properties[#data.properties + 1] = rows[index]
            end
            persist("answer-model-properties", classIndex, page, data)
        end
    end
    local report = { readErrors = 0, buttons = {} }
    for index, button in ipairs(buttons) do
        local context = attempt(report, function() return ui.Read(button, "DataContext") end)
        local parameter = attempt(report, function() return ui.Read(button, "CommandParameter") end)
        local row = { index = index, nativeKey = key(report, button), nativeType = nativeType(report, button),
            contextKey = key(report, context), contextType = nativeType(report, context),
            parameterKey = key(report, parameter), parameterType = nativeType(report, parameter),
            contextAvailable = type(context) ~= "nil", parameterAvailable = type(parameter) ~= "nil" }
        for answerIndex = 1, 2 do
            local contextEqual = attempt(report, function() return same(context, answers[answerIndex]) end)
            local parameterEqual = attempt(report, function() return same(parameter, answers[answerIndex]) end)
            row["contextEquals" .. answerIndex] = type(contextEqual) == "boolean" and tostring(contextEqual) or "unavailable"
            row["parameterEquals" .. answerIndex] = type(parameterEqual) == "boolean" and tostring(parameterEqual) or "unavailable"
        end
        report.buttons[#report.buttons + 1] = row
    end
    persist("answer-button-contexts", 3, 1, report)
    return true
end
return Probe
