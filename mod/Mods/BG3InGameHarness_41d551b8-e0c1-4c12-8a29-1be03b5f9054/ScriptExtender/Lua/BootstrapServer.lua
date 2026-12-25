Mods.BG3InGameHarness.EntityIdentity = Ext.Require("Server/EntityIdentity.lua")
Mods.BG3InGameHarness.HarnessTargetLabel = Ext.Require("HarnessTargetLabel.lua")
Mods.BG3InGameHarness.CreatureBuild = Ext.Require("Server/CreatureBuild.lua")
Mods.BG3InGameHarness.CastRefusals = Ext.Require("Server/CastRefusals.lua")
Mods.BG3InGameHarness.RuntimeFixture = Ext.Require("Server/RuntimeFixture.lua")
Mods.BG3InGameHarness.InterruptPreferences = Ext.Require("Server/InterruptPreferences.lua")
Mods.BG3InGameHarness.InterruptProbe = Ext.Require("Server/InterruptProbe.lua")
-- For the rules of a mod as well as for its scenarios.
Mods.BG3InGameHarness.StatusEnds = Ext.Require("Server/StatusEnds.lua")
Mods.BG3InGameHarness.OrderedDrops = Ext.Require("Server/OrderedDrops.lua")
Mods.BG3InGameHarness.FunctorGate = Ext.Require("Server/FunctorGate.lua")
-- Read only by a runtime session that asks to reuse its loaded world.
Mods.BG3InGameHarness.WorldRestore = Ext.Require("Server/WorldRestore.lua")
Mods.BG3InGameHarness.WorldBaseline = Ext.Require("Server/WorldBaseline.lua")
Mods.BG3InGameHarness.TestHarness = Ext.Require("Server/TestHarness.lua")

Ext.Utils.Print("[BG3 In-Game Harness] Server runtime loaded")
