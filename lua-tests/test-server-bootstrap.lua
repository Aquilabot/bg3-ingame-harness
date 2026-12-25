-- BootstrapServer.lua: every module that the README, the mod or the example reads from Mods.BG3InGameHarness is there.
local ROOT = "mod/Mods/BG3InGameHarness_41d551b8-e0c1-4c12-8a29-1be03b5f9054/ScriptExtender/Lua/"
local EXAMPLE = "examples/runtime-smoke/mod/Mods/HarnessExample_cd639062-7736-457d-aa6a-c364979b8921/ScriptExtender/Lua/"
local function source(path) local file = assert(io.open(path)); local text = file:read("a"); file:close(); return text end
local function bootstrap(root)
    local loaded = {}
    Ext = { Utils = { Print = function() end }, Require = function(path)
        source(root .. path)
        loaded[path] = { Path = path }
        return loaded[path]
    end }
    dofile(root .. "BootstrapServer.lua")
    return loaded
end

Mods = { BG3InGameHarness = {} }
local loaded = bootstrap(ROOT)
local texts, wanted = { source("README.md") }, {}
for path in pairs(loaded) do texts[#texts + 1] = source(ROOT .. path) end
for path in pairs(bootstrap(EXAMPLE)) do texts[#texts + 1] = source(EXAMPLE .. path) end
for _, text in ipairs(texts) do for name in text:gmatch("Mods%.BG3InGameHarness%.(%a%w*)") do wanted[name] = true end end
wanted.ClientHarness = nil -- BootstrapClient.lua makes this one.
local count = 0
for name in pairs(wanted) do
    local module = Mods.BG3InGameHarness[name]
    assert(module and module.Path:match("([%w]+)%.lua$") == name, "The server bootstrap does not register " .. name)
    count = count + 1
end
assert(wanted.ClientWindows and wanted.LandingTile and wanted.CastSpan and wanted.MessageBoxAnswers, "a module is read from nowhere")

-- Both example scenarios are loaded by the example mod.
local config = source("examples/runtime-smoke/harness.config.example.json")
local scenarios = ""
for path in pairs(bootstrap(EXAMPLE)) do scenarios = scenarios .. source(EXAMPLE .. path) end
for id in config:gmatch('"id": "(example%.[%w-]+)"') do
    assert(scenarios:find('"' .. id .. '"', 1, true), "The example mod does not load " .. id)
end
print("Server bootstrap: " .. count .. " modules registered")
