-- The part of a loaded save that Server/WorldBaseline.lua reads, as plain tables a test can
-- change: a host and a companion, one character of the level, their belongings, the entity
-- lists, the surfaces and what the mods save. World.Create(Ext, Osi, Mods) adds the readers.
local World = {}
World.HOST = "11111111-1111-4111-8111-111111111111"
World.FRIEND = "22222222-2222-4222-8222-222222222222"
World.NPC = "33333333-3333-4333-8333-333333333333"
World.FAR = "44444444-4444-4444-8444-444444444444"
World.ACTOR = "99999999-9999-4999-8999-999999999999"
World.SWORD = "55555555-5555-4555-8555-555555555555"
World.PURSE = "66666666-6666-4666-8666-666666666666"
World.POTIONS = "77777777-7777-4777-8777-777777777777"
World.MOD = "a0a0a0a0-0000-4000-8000-00000000e0a1"
local ACTION = "734cbcfb-8922-4b6d-8330-b2a7e4c14b6a"

function World.Create(Ext, Osi, Mods)
    local world = { Entities = {}, ByUuid = {}, Region = "WLD_Main_A", Variables = {}, Surface = {}, Exists = {},
        Combat = {}, Turns = {}, Gold = {}, Stacks = {}, Party = { World.HOST, World.FRIEND }, Reads = 0,
        Pending = {}, Removals = {} }
    local serial = 0

    -- An entity is its components and prints as Script Extender prints a handle.
    function world.Add(uuid, components)
        serial = serial + 1
        local name = ("Entity (02000001%08x)"):format(serial)
        local entity = setmetatable(components, { __tostring = function() return name end })
        entity.Id = uuid
        world.Entities[#world.Entities + 1] = entity
        if uuid then world.ByUuid[uuid] = entity; world.Exists[uuid] = 1 end
        return entity
    end
    function world.Remove(entity)
        for index, other in ipairs(world.Entities) do
            if other == entity then table.remove(world.Entities, index); break end
        end
        if entity.Id then world.ByUuid[entity.Id] = nil; world.Exists[entity.Id] = 0 end
    end
    function world.Item(uuid, amount)
        world.Stacks[uuid] = amount
        return world.Add(uuid, { ServerItem = {} })
    end
    function world.Character(uuid, at, hp)
        return world.Add(uuid, {
            ServerCharacter = {}, Transform = { Transform = { Translate = at } },
            Health = { Hp = hp, MaxHp = hp, TemporaryHp = 0, MaxTemporaryHp = 0 },
            StatusContainer = { Statuses = {} }, PassiveContainer = { Passives = {} }, BoostsContainer = { Boosts = {} },
            SpellBook = { Spells = {} }, SpellBookPrepares = { PreparedSpells = {} }, SpellBookCooldowns = { Cooldowns = {} },
            ActionResources = { Resources = { [ACTION] = { { Amount = 1, MaxAmount = 1, Level = 0 } } } },
            InterruptPreferences = { Preferences = { Interrupt_Riposte = 2 } },
            EocLevel = { Level = 5 }, Experience = { TotalExperience = 6500 },
            Stats = { Abilities = { 0, 10, 14, 12, 8, 13, 16 } }, Resistances = { AC = 15, Resistances = { "None", "Resistant" } },
            InventoryOwner = { Inventories = {} }
        })
    end
    function world.Carry(entity, items)
        local slots = {}
        for index, item in ipairs(items) do slots[index] = { Item = item } end
        local bag = world.Add(nil, { InventoryContainer = { Items = slots } })
        table.insert(entity.InventoryOwner.Inventories, bag)
        return bag
    end

    -- Deletions are requests: the engine serves them after the call returned.
    function world.Settle()
        local pending = world.Pending
        world.Pending = {}
        for _, serve in ipairs(pending) do serve() end
    end

    local host = world.Character(World.HOST, { 10, 5, -20 }, 42)
    local friend = world.Character(World.FRIEND, { 12, 5, -20 }, 30)
    world.Host, world.Friend = host, friend
    world.Npc = world.Character(World.NPC, { 20, 5, -20 }, 9)
    world.Far = world.Character(World.FAR, { 90, 5, 40 }, 7)
    host.StatusContainer.Statuses = { [host] = "HARNESS_ONE", [friend] = "HARNESS_TWO" }
    host.PassiveContainer.Passives = { { Passive = { PassiveId = "Darkvision" } },
        { Passive = { PassiveId = "Metamagic_Twinned", ToggledOn = false } } }
    host.BoostsContainer.Boosts = { { Type = "AC", Boosts = { { BoostInfo = { Params = { Params = "1", Params2 = "" } } } } } }
    host.SpellBook.Spells = { { Id = { Prototype = "Target_MainHandAttack" } }, { Id = { Prototype = "Projectile_FireBolt" } } }
    host.SpellBookPrepares.PreparedSpells = { { OriginatorPrototype = "Projectile_FireBolt" } }
    world.Sword = world.Item(World.SWORD, 1)
    world.Purse = world.Item(World.PURSE, 1)
    world.Purse.InventoryOwner = { Inventories = {} }
    world.Carry(world.Purse, { world.Item(World.POTIONS, 3) })
    world.Worn = world.Carry(host, { world.Sword })
    world.Bag = world.Carry(host, { world.Purse })
    world.Calendar = world.Add(nil, { CalendarDaysPassed = { Days = 4 } })
    world.Gold[World.HOST] = 120

    local function flag(value) return value and 1 or 0 end
    Ext.Entity = {
        Get = function(value) if type(value) == "table" then return value end return world.ByUuid[value] end,
        HandleToUuid = function(entity) return entity.Id end,
        GetAllEntitiesWithComponent = function(name)
            world.Reads = world.Reads + 1
            world.Settle()
            if world.Unreadable == name then return nil end
            local found = {}
            for _, entity in ipairs(world.Entities) do if entity[name] ~= nil then found[#found + 1] = entity end end
            return found
        end
    }
    Ext.Level = {
        -- One shared row, as the engine returns it: a point without a tile keeps the previous one.
        GetTileDebugInfo = function(point)
            local x, z = math.floor(point[1] * 2), math.floor(point[3] * 2)
            world.Tile = world.Tile or {}
            if point[1] > 25 or point[1] < (world.Void or -100) then return world.Tile end
            local surface = world.Surface[x .. ":" .. z] or {}
            world.Tile.SubgridId, world.Tile.TileX, world.Tile.TileY = 1, x, z
            -- The tiles of the next subgrid count from its own edge (127 is beside 0 in the game).
            if world.Split and x >= world.Split then world.Tile.SubgridId, world.Tile.TileX = 2, x - world.Split end
            world.Tile.GroundSurface, world.Tile.CloudSurface = surface.Ground or "None", surface.Cloud or "None"
            return world.Tile
        end
    }
    Ext.Vars = { GetModVariables = function(module) return module == World.MOD and world.Variables or nil end }
    Ext.Mod = Ext.Mod or {}
    Ext.Mod.IsModLoaded = Ext.Mod.IsModLoaded or function(module) return module == World.MOD end
    Mods.ExampleMod = { PersistentVars = { Rests = { Count = 2 }, Marks = { [World.HOST] = { Uses = 1 } } } }
    world.Saved = Mods.ExampleMod.PersistentVars

    local function database()
        return { Get = function()
            local rows = {}
            for index, actor in ipairs(world.Party) do rows[index] = { "S_Harness_" .. actor } end
            return rows
        end }
    end
    Osi.DB_PartyMembers, Osi.DB_Players = database(), database()
    function Osi.GetHostCharacter() return "S_Harness_" .. World.HOST end
    function Osi.GetPosition(actor)
        local entity = world.ByUuid[Mods.BG3InGameHarness.EntityIdentity.Canonical(actor)]
        if not entity then return nil end
        return table.unpack(entity.Transform.Transform.Translate)
    end
    function Osi.GetRegion() return world.Region end
    function Osi.Exists(id) return world.Exists[id] or 0 end
    function Osi.GetTemplate(id) return "Template_" .. id:sub(1, 8) end
    function Osi.IsItem(id) return flag(world.ByUuid[id] and world.ByUuid[id].ServerItem ~= nil) end
    function Osi.IsCharacter(id) return flag(world.ByUuid[id] and world.ByUuid[id].ServerCharacter ~= nil) end
    function Osi.GetInventoryOwner(id) return world.ByUuid[id] and world.ByUuid[id].Owner end
    function Osi.RequestDelete(id)
        world.Removals[#world.Removals + 1] = id
        local entity = world.ByUuid[id]
        if entity and entity.ServerItem and not entity.Stuck then
            table.insert(world.Pending, function() world.Remove(entity) end)
        end
    end
    -- Like the engine, it ignores a character that is not temporary. What it carried falls.
    function Osi.RequestDeleteTemporary(id)
        world.Removals[#world.Removals + 1] = id
        local entity = world.ByUuid[id]
        if entity and entity.ServerCharacter and entity.Temporary then
            table.insert(world.Pending, function()
                world.Remove(entity)
                if entity.Loot then world.Item(entity.Loot, 1) end
            end)
        end
    end
    -- Every tile that the circle touches loses that layer. How the engine rounds a circle that is
    -- smaller than a tile was not measured, so a test can make it reach farther (Overreach), take no
    -- circle below a radius (Smallest) or ignore the first calls (Deaf).
    function Osi.RemoveSurfaceLayerAtPosition(x, _, z, layer, radius)
        world.Removals[#world.Removals + 1] = layer
        if radius < (world.Smallest or 0) or #world.Removals <= (world.Deaf or 0) then return end
        for key, surface in pairs(world.Surface) do
            local column, row = key:match("^(-?%d+):(-?%d+)$")
            local dx = math.max(0, math.abs((column + 0.5) / 2 - x) - 0.25)
            local dz = math.max(0, math.abs((row + 0.5) / 2 - z) - 0.25)
            if dx * dx + dz * dz < (radius + (world.Overreach or 0)) ^ 2 and not surface.Stuck then surface[layer] = nil end
        end
    end
    function Osi.IsInCombat(actor) return flag(world.Combat[actor]) end
    function Osi.IsInForceTurnBasedMode(actor) return flag(world.Turns[actor]) end
    function Osi.GetStackAmount(id) return world.Stacks[id] end
    function Osi.GetGoldInMagicPockets(actor) return world.Gold[actor] or 0 end
    function Osi.GetFaction() return world.Faction or "Hero_Player1" end
    function Osi.CanFight() return 1 end
    function Osi.CanJoinCombat() return world.CanJoinCombat or 1 end
    function Osi.IsControlled(actor) return flag(actor == (world.Controlled or World.HOST)) end
    return world
end

return World
