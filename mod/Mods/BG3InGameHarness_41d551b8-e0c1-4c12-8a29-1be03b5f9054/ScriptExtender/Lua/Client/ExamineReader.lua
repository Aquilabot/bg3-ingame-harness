-- Reads what the Examine window of the game would show of one creature: its name, race, hit points,
-- resistances, statuses and passives. It opens no window and presses nothing.
-- The view model comes from the lists of the game data that every page of the interface can reach.
-- Sources: Examine.xaml binds the window to CurrentPlayer.UIData.ExamineTarget, an object of the same
-- type, and the CharSheetTabController of CharacterSheetTemplates_k.xaml names every field read here.
local Reader = Ext.Require("Client/WindowReader.lua")
local ExamineReader = {}
local CHANNEL = "HarnessExamine"
local POLL_MS = 100
-- Polls for the creature to appear in the lists. A new one takes a moment to reach the client.
local LISTED = 80
-- The reply has to arrive before the deadline.
local REPLY_MS = 1000
-- SE reads a one byte enumeration without its sign, and Vulnerable is the one below None: the
-- templates know None, Resistant, Immune and Vulnerable, and the other three arrive by name.
local ANSWERS = { [255] = "Vulnerable", [-1] = "Vulnerable" }

local function safeId(value, limit)
    return type(value) == "string" and #value > 0 and #value <= limit and value:match("^[%w][%w_.-]*$") ~= nil
end

function ExamineReader.Install(ui)
    local channel = Ext.Net.CreateChannel(ModuleUUID, CHANNEL)
    local active, handled = nil, {}
    local function identity(object) return Reader.Uuid(Reader.Read(object, "EntityUUID")) end

    -- The rows of a list that say something, each with these fields.
    local function rows(collection, names, limit)
        local result = {}
        for _, value in ipairs(Reader.Rows(collection, limit)) do result[#result + 1] = Reader.Texts(value, names) end
        return result
    end
    local function describe(object)
        local stats = Reader.Read(object, "Stats")
        local race = Reader.Read(stats, "Race")
        local model = Reader.Texts(object, { "Name", "Title", "Type", "CharacterType", "IsPlayableCharacter", "IsExaminable" })
        model.uuid = identity(object)
        model.race = Reader.Texts(race, { "DisplayName", "Description", "IDString" })
        model.race.Type = Reader.Text(Reader.Declares(race, "Type"))
        if model.race.Type == ui.TypeName(race) then model.race.Type = nil end
        model.health = Reader.Fields(Reader.Read(stats, "Health"), { "Value", "Max" })
        model.activeResistances = Reader.Scalar(Reader.Read(stats, "NumActiveResistances"))
        model.resistances = {}
        for _, row in ipairs(rows(Reader.Read(stats, "Resistances"), { "DamageType", "Full", "NonMagical", "Magical", "Duration" }, 32)) do
            for _, name in ipairs({ "Full", "NonMagical", "Magical" }) do
                row[name] = ANSWERS[row[name]] or row[name]
            end
            for _, name in ipairs({ "Full", "NonMagical", "Magical" }) do
                if row[name] ~= nil and row[name] ~= "None" then model.resistances[#model.resistances + 1] = row; break end
            end
        end
        model.statuses = rows(Reader.Read(object, "StatusEffects"), { "Name", "StatusId", "Duration", "TooltipDescription" }, 48)
        model.passives = rows(Reader.Read(stats, "Passives"), { "Name", "PassiveName", "Description" }, 64)
        model.tags = rows(Reader.Read(object, "Tags"), { "Name", "Description" }, 48)
        return model
    end
    -- Names that the types declare, so that a field without a value can be told from a wrong name.
    local function declared(object)
        local stats = Reader.Read(object, "Stats")
        return { object = Reader.Declared(object, 80), stats = Reader.Declared(stats, 120), race = Reader.Declared(Reader.Read(stats, "Race"), 24),
            resistance = Reader.Declared(Reader.Rows(Reader.Read(stats, "Resistances"), 1)[1], 24),
            status = Reader.Declared(Reader.Rows(Reader.Read(object, "StatusEffects"), 1)[1], 32),
            passive = Reader.Declared(Reader.Rows(Reader.Read(stats, "Passives"), 1)[1], 32) }
    end

    -- The view model of the creature, in the lists of a page whose player is the actor of the request.
    local function find(pages, request)
        local count = 0
        for _, page in ipairs(pages) do
            local player = Reader.Uuid(Reader.Path(page.Context, "CurrentPlayer", "SelectedCharacter", "EntityUUID"))
            local data = player == request.actorUuid and Reader.Read(page.Context, "Data") or nil
            for _, list in ipairs(data ~= nil and { "Characters", "PartyCharacters" } or {}) do
                for _, object in ipairs(Reader.Rows(Reader.Read(data, list), 256)) do
                    count = count + 1
                    if identity(object) == request.targetUuid then return object, "data-" .. list, count end
                end
            end
            if count > 0 then break end
        end
        return nil, nil, count
    end

    local function start(request)
        local report = { polls = 0 }
        local types
        local function reply(failure)
            active = nil
            -- The types are for the file: the server judges the rest.
            pcall(function()
                Ext.IO.SaveFile("BG3InGameHarness/TestHarness/runs/" .. request.runId .. "/examine-" .. request.stepId .. ".json",
                    Ext.Json.Stringify({ request = request, error = failure, report = report, declared = types }))
            end)
            channel:SendToServer({ runId = request.runId, scenarioId = request.scenarioId, stepId = request.stepId, sequence = request.sequence,
                status = failure and "error" or "read", error = failure, report = report })
        end
        local function step()
            report.polls = report.polls + 1
            local pages = Reader.Pages(ui)
            local object, source, count = find(pages, request)
            if object == nil then
                if report.polls <= LISTED then return false end
                report.listed, report.last = count, Reader.Names(pages)
                reply("examine-target-not-listed")
                return true
            end
            report.model, report.source, types = describe(object), source, declared(object)
            reply()
            return true
        end
        local loop = Reader.Loop(ui, request, POLL_MS, REPLY_MS, step, function(reason)
            reply(reason == "deadline" and "examine-target-not-listed" or reason)
        end)
        if not loop.Closed then active = { Request = request, Loop = loop } end
    end

    channel:SetHandler(function(request)
        if type(request) ~= "table" or not safeId(request.runId, 80) or not safeId(request.scenarioId, 100) or not safeId(request.stepId, 80)
            or type(request.sequence) ~= "number" or request.sequence < 1 or request.sequence % 1 ~= 0 then return end
        if request.cancel == true then
            if active and active.Request.runId == request.runId and active.Request.stepId == request.stepId then active.Loop.Stop("cancelled") end
            return
        end
        if request.actorUuid == nil or Reader.Uuid(request.actorUuid) ~= request.actorUuid
            or request.targetUuid == nil or Reader.Uuid(request.targetUuid) ~= request.targetUuid
            or active ~= nil and not active.Loop.Closed or not ui.Authorize(request) then return end
        local key = request.runId .. ":" .. request.stepId
        if handled[key] then return end
        handled[key] = true
        start(request)
    end)
end

return ExamineReader
