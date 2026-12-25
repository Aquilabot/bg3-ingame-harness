# BG3 In-Game Harness

[![CI](https://github.com/Aquilabot/bg3-ingame-harness/actions/workflows/ci.yml/badge.svg)](https://github.com/Aquilabot/bg3-ingame-harness/actions/workflows/ci.yml)

Run scripted test scenarios inside the real Baldur's Gate 3, through Script Extender, from one command:

```bash
pnpm bg3:test --scenario example.runtime-smoke
```

The runner starts BG3 through Steam, loads an exact disposable save (or starts a new campaign), sends the scenario a command over a JSON file channel, waits for the result, closes the game process it started and restores everything it touched. It prints one `PASS`, `FAIL` or `ERROR` line per run and exits with `0` only when every required assertion passed.

Scenarios are Lua functions that run in the game's server context. They make assertions against real engine state: grant passives, spawn temporary actors, cast spells with real resource costs, advance turn-based rounds and check the outcome. Everything a scenario creates is cleaned up in reverse order before the result is accepted.

## Status

`example.runtime-smoke` passed inside BG3 on 2026-10-20 on the author's machine (Linux, Steam with Proton, Hyprland, headless display). Treat other setups as unsupported until someone tries them.

`--reuse-world`, `--campaign-sessions`, `--probe-menu-return`, the message box handling, the reaction probe, the [native windows](#native-windows), the [intro wait](#the-intro-of-a-new-campaign) with `--fast-intro`, the [combat turn clock](#fights-one-turn-at-a-time) and the [helpers for the rules of a mod](#helpers-for-the-rules-of-a-mod) come from a private project where they ran inside BG3. In the form this repository ships they have only run in the offline tests.

## Requirements

- Baldur's Gate 3, Patch 8, installed through Steam (app 1086940).
- [BG3 Script Extender](https://github.com/Norbyte/bg3se) v32 or later.
- Linux with Steam and Proton. Paths default to `~/.local/share/Steam`; set `BG3_HARNESS_STEAM_ROOT` or `steamRoot` in the config for another location.
- A Steamworks redistributable `libsteam_api.so` (64-bit, exporting `SteamAPI_InitFlat`). Point `BG3_STEAM_API_LIBRARY` or `steamApiLibrary` in the config at it; the environment variable wins. Only when neither is set does the runner fall back to `<steamRoot>/steamrt64/libsteam_api.so`, which Steam stopped shipping in its October 2026 client update. The helper accepts ISteamUtils v010 or v011. Keep the same path between a run and the recovery of that run: the Steam Cloud journal records it and refuses to restore through a different library.
- A C++20 compiler (`c++` or `$CXX`) to build the small Steam Cloud helper on first use.
- Node.js 24 or later and pnpm 12.6.0.
- `lua` for the offline Lua tests (tested with Lua 5.5).
- Hyprland for the default headless display mode (see below).
- [LSLib](https://github.com/Norbyte/lslib) (tested with 1.20.4) and the .NET 10 SDK to pack the mods. Download the LSLib release yourself; `pnpm mods:pack` compiles a small packer in `tools/lslib-packer/` against it. LSLib's own `Divine` CLI rejects every path on Linux (`This operation is not supported for a relative URI`), which is why the packer exists.

## Layout

| Path | Contents |
| --- | --- |
| `src/` | TypeScript runner: CLI, scenario catalog, JSON protocol, Linux/Proton platform, run lock, Steam Cloud, mod settings, engine logs, pointer session |
| `mod/` | The Script Extender harness mod (`BG3InGameHarness`, UUID `41d551b8-e0c1-4c12-8a29-1be03b5f9054`) |
| `bridge/` | Client startup bridge loaded through `LuaBuiltinResourceDirectory`: skips the splash, loads the exact save or drives new-campaign creation |
| `pointer/` | Optional Python pointer backend for scenarios that must hover a target with the real cursor |
| `steam-cloud-helper/` | C++ helper that disables Steam Cloud for the run and restores it afterwards |
| `examples/runtime-smoke/` | Example mod (`mod/`) with one scenario, and an example `harness.config.json` |
| `tools/lslib-packer/`, `scripts/` | Packer built against your LSLib download, and `pnpm mods:pack` |
| `test/`, `lua-tests/` | Vitest and Lua tests. Neither starts BG3 |

## Setup

1. Pack the harness mod and the example mod, then copy both files into the BG3 `Mods` folder of the Proton prefix (`.../compatdata/1086940/pfx/drive_c/users/steamuser/AppData/Local/Larian Studios/Baldur's Gate 3/Mods/`). You do not need to enable them in a mod manager; the runner writes a temporary load order for each run.

   ```bash
   LSLIB_DIR=/path/to/lslib/Packed/Tools pnpm mods:pack   # writes .cache/dist/BG3InGameHarness.pak and HarnessExample.pak
   ```

   The file names must match `packageFile` in your config. Remove the two files when you stop testing; BG3 ignores mods that are not in the load order, but nothing else needs them.

   The runner and the harness mod check each other's messages strictly and must come from the same revision. After you update this repository, pack the harness mod and copy it again before the next run.
2. Create a disposable save: start a new game with the mods your scenarios depend on, reach a point where the host character is in the world, and let an autosave happen. Do not use this save for anything else. An existing save works too: list its mods first in the fixture's `requiredMods.ordered`, then append the harness mod and your test mods. They do not have to be in the save; the runner loads them on top of it.
3. Find its folder under `.../compatdata/1086940/pfx/drive_c/users/steamuser/AppData/Local/Larian Studios/Baldur's Gate 3/PlayerProfiles/Public/Savegames/Story/`. The folder name is the save ID. Hash its single `.lsv` file:

   ```bash
   sha256sum "<save folder>"/*.lsv
   ```

4. Copy `examples/runtime-smoke/harness.config.example.json` to `harness.config.json` in your working directory (or point `BG3_HARNESS_CONFIG` at it). Fill in:
   - the save ID and hash;
   - one `mods` entry for every mod in the fixture chain. Copy `Folder`, `MD5`, `Name`, `PublishHandle`, `UUID` and `Version64` from that mod's `ModuleShortDesc` node in your current `PlayerProfiles/Public/modsettings.lsx` (or from its `meta.lsx`), and set `packageFile` to the `.pak` file name in `Mods/`. The entries for the harness and example mods are already in the example;
   - every save you care about under `protectedSaves`. Prefixes are the easiest way to cover a whole campaign (for example the character name that starts its save folders).
5. Install dependencies and run the offline checks:

   ```bash
   pnpm install
   pnpm check
   ```

6. Close any manual BG3 session, then run a scenario:

   ```bash
   export BG3_STEAM_API_LIBRARY=/path/to/steamworks/redistributable/linux64/libsteam_api.so
   pnpm bg3:test --scenario example.runtime-smoke
   ```

   Instead of the export, you can set `"steamApiLibrary": "/path/to/steamworks/redistributable/linux64/libsteam_api.so"` in `harness.config.json`.

   A passing run prints:

   ```text
   PASS mods-loaded: Required BG3 mods are loaded in order
   PASS host-entity: The runtime fixture host resolves to a loaded entity (...)
   PASS host-party-member: The runtime fixture host belongs to the active party (...)
   PASS example.runtime-smoke
   ```

   If Steam is not running, the runner starts it with `steam -silent` and leaves it open afterwards. BG3 rewrites `PlayerProfiles/Public/config.lsf` when it exits; the settings stay the same but the file bytes change, so do not expect that one file to match a backup byte for byte.

If a run was interrupted (the runner was killed, or it failed while restoring shared state), the next run recovers the expired lock before it launches BG3. To recover without launching anything, run:

```bash
pnpm bg3:test --recover
```

It performs the same recovery a new run would (expired lock, builtin bridge, `modsettings.lsx`, Steam Cloud), releases the lock and exits with `0`, or prints `ERROR recover-failed` and exits with `1`. It keeps every safety check: it still refuses while the lock is quarantined, while BG3 runs, or when a save changed since the interrupted launch. When the only changes are new save folders, the error says which of them also exist in Steam's local remote cache (`<steamRoot>/userdata/<account>/1086940/remote/_SAVE_Public/Savegames/Story`). Those are Steam Cloud copies that BG3 recreates at every launch, so running another scenario would not clear the refusal. Recovery mode never closes processes, so close a leftover `CrashReporter.exe` yourself.

### Session batches

To run several scenarios without paying a BG3 launch for each one:

```bash
pnpm bg3:test --scenarios example.runtime-smoke,example.runtime-smoke
pnpm bg3:test --scenarios-file ids.txt [--display headless|visible] [--max-session-runs 20] \
  [--continue-after-fail] [--relaunch-after-crash] [--reuse-world] [--campaign-sessions] [--fast-intro]
```

`--scenarios-file` reads one ID per line and ignores blank lines and `#` comments. Repeated IDs run again, each as its own run. Unknown IDs or flags (including `--save`) exit with `2` before anything is touched.

- **Grouping.** Runtime scenarios are grouped by fixture (ID, save ID, LSV hash and required mods), in order of first appearance, into sessions of at most `--max-session-runs` (default 20, at most 256). Each session is one BG3 launch. Native pointer scenarios keep one launch each, through the same path as `--scenario`, and so do character-creation scenarios unless `--campaign-sessions` is given.
- **Isolation.** Every run has its own run ID, arm, command, channel, cleanup barrier and assertions. Before each run after the first, the server Lua state of the previous run reloads the exact fixture save in game with the Osiris call `LoadGame`. The reload discards the world and both Script Extender Lua states; the startup bridge runs again in the new client state and suppresses autosave for the new run. A run starts only after the runner sees exactly one more `Load savegame request` for the fixture, and no other save, in the network log of this launch, and that load reaching a running client.
- **What is still shared.** The BG3 process and its engine caches, the loaded mod list (written once per launch), the run lock, the disabled Steam Cloud transaction, the display rule and the engine logs. The launch run owns all of them and the session restores them once, after it closes BG3.
- **Ending.** The first scenario that fails or errors, a crash, a reload that cannot be verified or an interruption ends the session: the runner closes the BG3 it launched, archives the last run with the launch evidence, restores shared state and stops the batch. Every scenario that did not start is printed as `NOT-RUN`. The exit code is `0` only when every scenario passed (`130` after an interruption).
- **Triage lists.** With `--continue-after-fail`, a scenario that ends in `FAIL`, or in an error the scenario raised (for example `scenario-error` or `scenario-timeout`), does not end the session: its result is written after its cleanup, and the next position reloads the fixture as usual, after the runner checks again that the owned BG3 is alive with no crash dump. A failed cleanup (`scenario-cleanup-error`, `scenario-cleanup-barrier-error`) does not end the session either, because the reload replaces the world it left dirty. Errors the harness writes about itself (autosave guard, session, reload, producer and save-protocol errors), a crash, a missing or invalid result, an unverified reload and an interruption still end the session.
- **Relaunch.** With `--relaunch-after-crash`, a session that ended early starts a new launch for the scenarios that never received a command. The batch stops after 3 relaunches in a row without one scenario that reached a verdict. A run whose command was written keeps its result or error and is not run again, except for the two retries described below. A single launch whose BG3 exited no longer ends the batch either, until 3 in a row do. It never relaunches after an interruption, a finalization failure, a save change, or a load of any other save or an extra load.
- **Reused worlds.** With `--reuse-world`, a scenario may go on in the world the previous one left instead of reloading the save. See [Reusing the loaded world](#reusing-the-loaded-world).
- **Campaign sessions.** With `--campaign-sessions`, scenarios that create a new campaign and discard it (`discard-campaign`) and need the same mods, in the same order, share one BG3. Those with another list of mods share another. After each campaign the client opens the game menu, returns to the main menu, accepts only the prompt that leaves the campaign and starts the next one. It loads and saves nothing. If the return fails, the runner closes that BG3 and, with `--relaunch-after-crash`, plays the rest in a new one. Campaigns that create a test fixture keep their own launch.
- **Fast intro.** With `--fast-intro`, also valid with `--scenario`, new campaigns skip the spoken lines around the wake-up answer. See [The intro of a new campaign](#the-intro-of-a-new-campaign).
- **Campaigns that never started.** If BG3 stops on the way to the world (`campaign-start-message-box`, `campaign-start-stalled`, `movie-skip-timeout`, `ui-defer-stalled`, a client that never answers from the main menu or the crash of [`campaign-level-map-race`](#when-bg3-closes-by-itself)), the scenario was not judged. The runner prints `NOT-STARTED` or `RETRY`, and with `--relaunch-after-crash` the scenario goes once more in another launch.
- **Evidence.** Each run is archived under `.cache/bg3-test-runs/<runId>/` with a `session.json` (session, position, launch run, previous run). Each session writes `.cache/bg3-test-sessions/<sessionId>.json`.

Each session run also prints `WORLD <id>: ...`, the world its result was taken in: `fresh load`, `new campaign`, or `reused after N since the load`.

Before arming each later run, the runner checks again that the owned BG3 is alive and alone, that no save changed since the launch, that the fixture `.lsv` still has its catalog hash and that the previous load completed. It extends the lock quarantine and the display rule watchdog under the same owner, writes the new arm, and only then writes the reload request. The old server state reloads only for the next arm of its own session (same session, launch run and save, one position later, naming it as the previous run), only after its own result is persisted and only while autosave is disabled. A recreated server state never runs a session run that already started.

### When BG3 closes by itself

If BG3 left a crash dump, the error of the run says what is in it: the file, the module and the offset of the instruction that failed, and the address that it could not read or write.

```text
ERROR runtime: BG3 exited before the Server result was available: CrashDump - <date>.dmp (read of 0x78 at bg3_dx11.exe+0x1fb6265)
```

The offset belongs to one build of the game. A dump that is cut short, or whose instruction lies outside every module, is named without the rest. An empty dump is not named.

One crash is told apart because it says nothing about the scenario. A mod that skips the tutorial by asking for the next level can do so while the client still prepares the first one. The client then hears that both levels were loaded in one update and starts to read the world map files of each. BG3 has one slot for such a batch and does not cancel the first, so when that one finishes at the wrong moment it clears the slot of the second, and BG3 reads through null and closes. Any player with such a mod runs the same risk. The run ends with `campaign-level-map-race`, which counts as a campaign that never started, and with `--relaunch-after-crash` the campaign goes once more. A second such crash of the same campaign is an error.

The runner does not trust the address, which every patch moves. It accepts a read of `0x18` in `bg3.exe` or `bg3_dx11.exe`, from the same build as the file on disk, only when the code of the function that failed is the one it knows. After a patch that changes that function the crash is an ordinary `ERROR runtime` again.

What is known: the crash was seen in 2 of 366 campaigns of the private project (BG3 4.1.1.7854485, Script Extender 33.0.0.0). The cause is read in the executable and not provoked. The reader of this repository recognizes the dumps of both and none of six others, two of which name their instruction. The repeat has only run in the offline tests, with a fake platform.

### Reusing the loaded world

```bash
pnpm bg3:test --scenarios-file ids.txt --reuse-world --continue-after-fail --relaunch-after-crash
```

A reload is most of the cost of a short runtime scenario. With this flag the server reads the world right after each load (`world-baseline.json` in the run archive): party, position, health, statuses, passives, boosts, spells, resources, inventory, gold and level of each party member, the characters, items, surfaces and combats of the level, and what the mods save. After a scenario that ended cleanly it reads the world again and compares it with that first reading, never with the previous one, so small differences do not add up.

- **Equal world.** The next scenario runs in it (`PASS world-reused`). At most 10 scenarios run on one load. `--max-session-runs` then counts save loads, not scenarios.
- **Additions that can be undone exactly.** Items, temporary characters and surfaces that the load did not have are removed first, and the world has to pass the comparison again (`RESTORED world: ...`).
- **Anything else** refuses the reuse and names the difference (`REFUSED world-reuse: ...`), and the next scenario reloads the save as usual. A fact that cannot be read refuses it too.
- **A result that is not a pass in a reused world is no verdict.** The runner prints `RETRY`, repeats that scenario after a reload and counts only the second result.

What mods save is part of the comparison. The `PersistentVars` of every loaded mod are read automatically, so a mod that changes them on its own while nothing happens will refuse every reuse. Script Extender cannot list mod variables, so name yours from your server bootstrap, and declare the saved tables that may be put back:

```lua
local harness = Mods.BG3InGameHarness
harness.WorldBaseline.TrackModVariables(ModuleUUID, { "MyModVariable" })
-- PersistentVars.Charges of the mod table MyMod may return to its value at the load.
harness.WorldRestore.AllowSavedTable("MyMod", "Charges")
```

Allow a table only if your code reads it again on every use and keeps nothing beside it (locals, timers, subscriptions) that the old value would contradict. Pass `true` as third argument when your code holds a reference to the table: it is then restored in place, and only while it has the same nested tables. A table that names a creature or item that still exists is never put back.

### Probing the return to the main menu

```bash
pnpm bg3:test --scenario mymod.new-campaign --probe-menu-return
```

Works with one `discard-campaign` scenario. After its result, the runner has the client leave the campaign and start creation again, and prints `PASS menu-return-confirming`, `-menu` and `-creation` with their times, or `FAIL menu-return`. Use it to check that `--campaign-sessions` can work on your setup.

Run artifacts, including passing runs, are archived under `.cache/bg3-test-runs/<runId>/` with the new network, Gold and Script Extender logs, any crash dumps from that launch, and a manifest of sizes and SHA-256 hashes. `BG3_HARNESS_WORK_DIR` moves `.cache/`.

## Configuration

`harness.config.json` holds everything machine- or project-specific. Unknown fields are rejected.

| Field | Meaning |
| --- | --- |
| `protectedSaves` | `ids` and `prefixes` of saves that can never be a fixture or be changed by a run. An ID also matches `<id>.`, `<id>_` and `<id>-` variants |
| `mods` | `modsettings.lsx` descriptors (`folder`, `md5`, `name`, `packageFile`, `publishHandle`, `uuid`, `version64`) for every mod a scenario may require |
| `preloadModuleUuids` | Required mods that must be written before all others |
| `modDiagnostics` | Extra `Script Extender/<directory>` files (matched by a regular expression) to archive when they change during a launch |
| `allowedRuntimeSaveIds` | Exact allowlist of save IDs a runtime fixture may name |
| `runtimeFixtures` | `id`, `saveId`, `expectedLsvSha256` and the ordered mod list the save was created with |
| `scenarios` | Catalog entries, described below |
| `harnessModUuid` | Override only if you repackage the harness mod under another UUID |
| `steamRoot` | Steam root; `BG3_HARNESS_STEAM_ROOT` wins over it |
| `steamApiLibrary` | Absolute path of the Steamworks `libsteam_api.so`; `BG3_STEAM_API_LIBRARY` wins over it, and `<steamRoot>/steamrt64/libsteam_api.so` is used only when both are unset |

## Writing a scenario

A scenario has two halves that must agree: a Lua registration in your mod and a catalog entry in the config.

Lua, in your mod's server bootstrap (declare the harness mod as a dependency so it loads first):

```lua
Mods.BG3InGameHarness.TestHarness.RegisterScenario({
    Id = "mymod.fire-bolt-cost",
    Mode = "runtime",
    SavePolicy = "never",
    Run = function(context)
        local host = Osi.GetHostCharacter()
        local fixture = context:CreateFixture()
        fixture:PrepareActor(host, { Spells = { "Projectile_FireBolt" } }, function()
            context:Assert("fire-bolt-ready", Osi.HasSpell(host, "Projectile_FireBolt") == 1,
                "The host can cast Fire Bolt")
            context:Finish()
        end)
    end
})
```

Catalog entry in `harness.config.json`:

```json
{
  "id": "mymod.fire-bolt-cost",
  "ownerModUuid": "<your mod UUID>",
  "savePolicy": "never",
  "timeoutMs": 180000,
  "launch": { "kind": "runtime", "fixtureId": "baseline" },
  "requiredAssertionIds": ["fire-bolt-ready"]
}
```

`timeoutMs` is the time of the scenario itself. The run that starts BG3 gets 180 more seconds for the launch and the save load. The time of a character-creation scenario includes its launch.

The run fails if any assertion fails, if a required assertion is missing, or if cleanup does not complete. The harness mod must appear before the owner mod in the fixture's `requiredMods.ordered`.

The context passed to `Run` offers:

- `Assert(id, passed, message, expected, actual)`, `Finish()`, `Error(code, message)`.
- `Checkpoint(phase, fields)`: small diagnostic records kept even when the game crashes. A run has 256 of them at most, each with up to 32 fields: strings of at most 512 bytes, finite numbers or booleans. A longer string ends the scenario with an error that names the field. So never put the JSON of a list there, because a scenario whose effect had passed can still stop at its own record: print it to the log, which is archived with the run.
- `Defer(callback)`: compensation run in reverse order during cleanup. `DeferCheck(label, predicate)` waits up to 5 s for asynchronous cleanup; a predicate that returns `false, "what is still there"` has that text in the error when the time is up. `BeforeCleanup(label, predicate)` holds compensations for up to 20 s until a pending task closes; its predicate may return `true, { Fault = "reason" }` to release them and still fail the run. When the scenario had already failed, that error stays first in the result and the cleanup failure is added behind it. All three also work in campaigns that are discarded.
- `CreateFixture()`: a scope for temporary changes, only in runtime scenarios that never save (or new campaigns that are discarded). It offers `PrepareActor`, `WaitUntil`, `SpawnNear`, `Boost`, `CastSpell`, `CastSpellTargets`, `CastTeleport`, `CastSpellAtPosition`, `CastFlightAtPosition`, `CastZoneAtActor`, `WhenSettled`, `WhenSized`, `WhenSighted`, `EndCombatTurn`, `EndForceTurnBasedTurn`, `OnForceTurnBasedRound`, `LendHost`, `OwnsActor` and `OwnedCharacters`. Each change registers its own undo before it is applied. Casts go through `ServerCastRequest` so the engine keeps its normal costs and validation.
- `OwnsActor(actor)` and `OwnedCharacters()`: what the fixtures of this run spawned.
- `SetCreatedAvatar(actor)`: in a new campaign, names the avatar it created, so the fixtures wait for its new spells to settle before a cast.
- `WaitForIntro(actor, ready)`: in a new campaign, waits until its opening dialogues are over. See [The intro of a new campaign](#the-intro-of-a-new-campaign).
- `ProbeInterrupt(stepId, fixture, request, trigger, ready)`: see [Reactions](#reactions).
- `DriveClientWindow(kind, stepId, options, ready)`: answers or reads a window of the game. See [Native windows](#native-windows).
- `GetDeadlineEpochMs()`, `GetCreationPlan()` and, for character-creation scenarios with `create-test-fixture`, `RequestTestSave()`.

`TestHarness.ExtendContext(function(context, run) ... end)` adds your own operations to every context. `run` exposes the validated `Command`, `IsActive()`, `OwnsFixture(fixture)` and `EpochMilliseconds()`. Extensions cannot replace the core methods. On the client, `Mods.BG3InGameHarness.ClientHarness.NewCampaignUI` and `.RuntimeUI` give extensions the same authorization checks the harness uses.

#### Fixture casts

- Every cast request carries its own GUID. Without one BG3 accepts a reaction to the cast but does not apply the damage it reduces. `{ Identified = false }` as last argument of `CastSpell` sends it without one.
- BG3 answers `CantCast` to a spell that was just unlocked, or to a caster that just got a boost. The fixture delays the request until about 600 ms after the change. For a spell that a passive brings, it can only do so when `PrepareActor` names both: `{ Passives = { "MyMod_Feat" }, InheritedSpells = { MyMod_Feat = { "Shout_MyMod_Pulse" } } }`. For a request you build yourself, use `WhenSettled(actor, spell, send, targets)` and `RuntimeFixture.SendCastRequest(request)`.
- What your mod changes on a caster holds its next cast too, so a scenario needs no pause of its own. While a fixture is open the harness hears each status with boosts or passives that comes to a creature or leaves it, and the next cast of that creature leaves 600 ms after the last one. It also leaves 200 ms or more after the previous cast of the same creature, because a rule that answers `CastedSpell` acts a tick or two later. A boost that a script gives without a status is seen only when it comes during such a wait. After 4 s the request leaves anyway, and an NPC in combat does not wait. Each wait is logged as `[BG3 In-Game Harness fixture settle]` with the last change, and a refused cast has it in `Changed`. In four scenarios of the private project a choice took its own button away after its cast, and BG3 refused the next cast of that character with `CantCast` and action 0. With this wait all four passed there, in one session of more than 50 waits (BG3 4.1.1.7854485, Script Extender 33.0.0.0). The copy in this repository has only run in the offline tests.
- `{ SourceType = "Boost" }` picks one grant when the caster has the spell more than once. `CastSpellTargets(actor, spell, targets, { Repeated = true })` accepts the same target several times.
- `CastSpellAtPosition(actor, spell, position, aim, { Paid = true })` sends a ground spell as a client request, so BG3 charges its costs. `CastFlightAtPosition(actor, spell, position)` does the same for a jump or flight.
- `CastTeleport(actor, spell, creature, position)` sends a teleportation that moves somebody else, such as `Teleportation_Revivify`. Without `position` the creature stays where it is. For a request that you build yourself use `RuntimeFixture.BuildTeleportRequest(caster, creature, place, spellId)`: BG3 takes the place from the target and the creature from its `Target2`. The other way round ended as `InvalidTarget` in the two runs that tried it. The right order is read in the executable, and with it the spell brought a dead creature back in three runs of the private project (BG3 4.1.1.7854485, Script Extender 33.0.0.0). `CastTeleport` builds the same request and has only run in the offline tests.
- BG3 refuses a jump or a flight as `InvalidTarget` when a creature or an item shuts a tile under its landing, and `Osi.FindValidPosition` gives such points. Ask `Mods.BG3InGameHarness.LandingTile.Shut({ x, y, z })` before the cast: an empty list means free, otherwise it names what shuts it, and `nil` means that BG3 gave no answer. `LandingTile.Height(x, y, z)` is the floor nearest to `y`. See [Where a jump may land](#where-a-jump-may-land).
- `SpawnNear` takes `Dry = true` to refuse ground in water, and `Companions` to find a place that also has room for actors you will spawn around it.
- While a run has a fixture, a cast that BG3 ends with a reason is logged as `[BG3 In-Game Harness cast refused]` with the spell, costs, resources and targets. The next failed assertion or error repeats the last three reasons, even behind a long value; one that passes is left alone. The log stops after 40 refusals and the reasons do not. The words of the reason, such as `InvalidTarget` or `CantCast`, are those of BG3 4.1.1.7854485 (Steam build 27290467) through Script Extender 33.0.0.0.
- A cast that takes its own spell away is no failed cast. When an effect of the spell removes the status that unlocks it, BG3 runs the whole effect, finds that the caster no longer has the spell and closes the cast with `CastSpellFailed` and `CantCast` instead of `CastedSpell`. The log row then has `Spent`, and `Mods.BG3InGameHarness.CastRefusals.SpentItself(caster, spell)` is true once BG3 has closed the last cast of that spell. Judge such a cast by both, `casted or SpentItself(caster, spell)`, and prove its effect as well. A refused cast has action 0 and never counts. When Lua removes the status, the cast may also end first with `CastedSpell`. The private project saw this end in the game (BG3 4.1.1.7854485, Script Extender 33.0.0.0) and judged it by a list of its spells; the function is new here and has only run in the offline tests.
- Outside a fight, keep a player near every creature that has to act. About 62 m from every player an NPC could not cast. In one run BG3 closed its melee cast with `CantFindCastPosition` and action 0, on open ground and 1.2 m from its target; in two others the cast started and never ended. The probable cause, read in the executable and not seen in a log, is that BG3 puts creatures far from every player to sleep. `Ext.Entity.Get(uuid).ServerCharacter.Activated` says whether one is awake. Have a player that the fixture owns there, and wait until the caster and its target are both awake before the cast. The scenario of the endless cast passed once its caster was such a player. The distance at which a creature falls asleep was not measured.
- Cleanup waits until BG3 finished building every spawned character. Deleting one earlier closes the game.

##### What a new creature or object does not have yet

BG3 fills in what it creates over some ticks, and what you read before that is wrong without an error:

- **Size.** A new object or creature starts with `Size.None`, and every size condition of the stats is false for it. Two runs of the private project asked `not SizeEqualOrGreater(Size.Small)` right after they created a Medium object, and BG3 allowed it. Wait first: `fixture:WhenSized({ object }, function(sizes) ... end)`, where `sizes[object]` goes from 0 (Tiny) to 5. That the missing size was the cause is read in the executable and not measured. An object whose stats name no `GameSize` gets one from its weight: a light one read Tiny in both runs.
- **Sight.** `SightData.DarkvisionRange` reads 0 in the tick that creates a character. After that BG3 gives 2 m to one without Darkvision (`RuntimeFixture.BASE_DARKVISION`), measured in several created avatars, a saved host and a spawned character. It is a floor: with a Darkvision of 18 m the reading is 18. So "has no Darkvision" means 2 at most, and never 0. `fixture:WhenSighted(actor, function(ranges) ... end)` waits for the reading.

Both take one UUID or a list, and a timeout in milliseconds as last argument (5000 by default) after which the run ends with the names. The numbers are from BG3 4.1.1.7854485 with Script Extender 33.0.0.0. The two waits themselves have only run in the offline tests.

##### Which entities stand on a tile

Ask `Ext.Level.GetEntitiesOnTile(point)`. `Ext.Level.GetTileDebugInfo(point)` returns one shared row whose `Entities` only change on a tile with metadata; on any other tile they repeat the list of the last one that had some. Its other fields are right when the lookup succeeds. One run showed it, and the source of Script Extender 33 (`Level.inl`) explains it.

The list has items as well as creatures: a torch on the wall and a ladder stood in it. So a check such as "nobody else stands here" has to leave out what is no character, `Osi.IsCharacter(uuid) == 1`. And an entity in the list does not mean that the tile is taken. What shuts a tile is in its flags, which `LandingTile.Shut` reads.

##### The height of a place

`Osi.FindValidPosition` repeats the height that it was asked for. It does not give the one of the floor, so on a slope every place that you compare looks level. Read the floor with `LandingTile.Height(x, y, z)`, which takes the nearest of the heights that `Ext.Level.GetHeightsAt` lists, before you ask and again for the answer:

```lua
local Tile = Mods.BG3InGameHarness.LandingTile
local x, y, z = Osi.FindValidPosition(px, Tile.Height(px, py, pz), pz, 0.3, attacker, 1)
if x ~= nil then y = Tile.Height(x, y, z) end
```

In one run of the private project a search for level ground beside a target took the answer as it came. Its attacker, who had no movement to walk with, ended 0.66 m below the target and 1.91 m from it, and BG3 closed the melee cast with `CantFindCastPosition`. In another run a creature stood 0.34 m below the height of the answer. So judge an arrival by its horizontal distance. With the read height the same scenario passed in the game. This library has no search of that kind: `SpawnNear` looks for ground and not for level ground.

##### Where a jump may land

The rule is read in the executable of BG3 4.1.1.7854485 (Steam build 27290467): every 0.5 m tile that the square of 0.249 m around the landing touches has to be free, and a creature shuts every tile that the square of 0.499 m around it touches. `LandingTile.CLEAR` (1.25 m along x or along z) follows from those numbers.

In the game, with Script Extender 33.0.0.0, two runs that aimed about 1.1 m from a creature on a diagonal were refused with `InvalidTarget`. Two earlier runs that aimed there 0.24 m above the floor did not jump either, but their reason was not recorded. One run that aimed about 1.39 m away, where `Shut` gave an empty list, was accepted. A teleport with `CanStand` does not follow this rule: BG3 accepted one onto a tile that `Shut` would refuse, in the one run that tried it.

#### Turns outside a fight

A scenario that reads a cost needs a turn: outside one, BG3 gives a spent action, bonus action or reaction back before you can read it. `Osi.ForceTurnBasedMode(host, 1)` opens one without a fight. Leave the mode again in a `BeforeCleanup`, and ask once more every 2 s, because BG3 can lose a request made while the world acts.

In that mode a turn lasts as long as its player holds it, and seconds are no turns:

- `WaitUntil` and the timers of Script Extender go on while the turn is held, and a status with a duration in turns does not. To let turns pass, call `fixture:EndForceTurnBasedTurn(host)` and count the callbacks of `fixture:OnForceTurnBasedRound(callback)`. A rule of your mod that counts 6 s as one turn needs the same care.
- BG3 sends no `TurnStarted` and no `TurnEnded`. When the players end their turn it takes away at once the statuses that end with the turn, and 6 s later it raises `FTBRoundEndedEvent` together with `FTBPlayersTurnStartedEvent`. Both carry no creature and live for one frame, so only `Ext.Entity.OnCreateDeferred` hears them. Leaving the mode in the middle of a round may raise neither.
- `Osi.IsInForceTurnBasedMode` answers `nil` for an NPC. The `IsInFTB` component is on every creature of the mode.

Measured in the private project on BG3 4.1.1.7854485 and earlier builds. No run measured the first point by itself.

#### Reactions

`ProbeInterrupt` runs `trigger` and follows the one reaction it must cause. Each run may use it once, in a runtime scenario:

```lua
context:ProbeInterrupt("parry", fixture, {
    observerUuid = guard, sourceUuid = attacker, targetUuid = guard,
    interruptId = "Interrupt_MyMod_Parry", decision = "Automatic", timeoutMs = 8000
}, function()
    fixture:CastSpell(attacker, "Target_MainHandAttack", guard)
end, function(result)
    context:Assert("parry-used", result.used, "BG3 used the reaction")
    context:Finish()
end)
```

All actors must belong to the fixture, and the observer must be a player character: spawn it and add it to the party. `decision` is one of:

- `"Automatic"`: stores the reaction as enabled without asking, turns off the other reactions that would ask that character, and requires proof from BG3 that it executed: the used-interrupt component or the functors it ran. This is the one to use unattended.
- `"Ignore"`: waits for the popup and declines it through the game's own command.
- `"Observe"`: like `"Ignore"`, but a window that never opens is also a valid result (`result.absence`).
- `"Use"`: waits for the popup, but Script Extender cannot read the parameter of its reaction button, so a person has to press it before the deadline.

Preferences and open windows are restored during cleanup. `Mods.BG3InGameHarness.InterruptPreferences` offers the same writes for actors your fixture owns (`Automatic`, `Prompted`, `Silence`, `Snapshot`). By default every `Interrupt_` ID counts as yours; set `InterruptPreferences.OwnInterruptPattern = "^Interrupt_MyMod_"` to have the probe refuse other IDs and report their windows as foreign.

BG3 stores the default of a reaction some time after it registers it, over what a script wrote meanwhile. Three runs of the private project (BG3 4.1.1.7854485, Steam build 27290467, Script Extender 33.0.0.0) wrote even over a default that was already stored, less than a second after the observer became a player, and the popup opened all the same. So the helpers guard each written value for 10 s: whenever the default comes back they write the choice again, and the log tells how long after the choice that was. To change your mind within those 10 s, call the helper again; a default that you write into the component yourself is taken for the one of BG3.

BG3 offers no reaction for some saving throws, whatever the conditions of the interrupt say:

- **The save that a status asks for**, as it lands (`OnApplyRoll`), on its turn (`OnTickRoll`) or to end (`RemoveConditions`). Auras and lasting effects make theirs this way. Read in the executable: outside a cast an interrupt comes only from a hit on a target, the roll of a passive, movement, the impact of a projectile, a death or a status that was applied. The last one tells of the status and not of its save. In two runs an automatic reaction to a failed save stayed silent through 20 s of such an effect, but they did not record whether the effect rolled.
- **The save that keeps a concentration.** Measured: an automatic reaction without cost or range did not run in any of 48 of them, in two runs. The same reaction rerolled an attack.
- **Death saves.** Measured once: two test interrupts without a condition on the roll heard an ordinary save of a creature and not its death save. The interrupts of the game agree, because their conditions know only attacks and saving throws.

So a probe that waits for one of these ends without a window. A rule that has to answer them needs something prepared before the roll. A save for concentration came only with `ServerRollFinishedEvent`, and not with `SavingThrowRolledEvent`, in the run that listened to both.

### Native windows

`context:DriveClientWindow(kind, stepId, options, ready)` has the client of the host work one window of the game, in a runtime scenario that never saves. One step runs at a time and each `stepId` is used once per run. `ready(report, failure)` hears what the client read, and `failure` says why it did not get what was asked for. The scenario goes on in both cases and decides what that means. `timeoutMs` in the options is 60000 by default. The client also writes the whole report to the folder of the run.

The run waits up to 6 s for the client to close its window before the cleanup. A window that may still be open refuses `--reuse-world` for the next scenario, which then reloads the save.

#### Message boxes

```lua
Osi.OpenMessageBoxYesNo(Osi.GetHostCharacter(), "Drink the potion?")
context:DriveClientWindow("message-box", "drink", { text = "Drink the potion?", answer = "yes" }, function(report, failure)
    context:Assert("answered", failure == nil, "The box closed with Yes", "closed", failure or "closed")
    context:Finish()
end)
```

`text` is the exact text of the box (markup and spaces do not count) and `answer` is `"yes"` or `"no"`. In a box of `OpenMessageBoxChoice`, `"yes"` pressed the first button; `"no"` should press the second, which was not tried. A box with one button takes `"yes"`. The driver touches only the box with that text, because a button of another one could load, save or delete a game. It describes any other box in `report.other` and leaves it alone. When its own box does not close, it answers No and reports the failure. The file is `message-box-<stepId>.json`.

| Measured in the private project | Result | Versions |
| --- | --- | --- |
| Boxes answered by running the command of the button | 13 of 13 closed, about 600 ms after the question | BG3 4.1.1.7854485 (Steam build 27290467), Script Extender 33.0.0.0 |
| The same buttons by the logical inputs `UIAccept` and `UICancel` | 0 of 2: the box stayed open until the command closed it | the same |

The arguments of the events that a box raises, heard once each with the host standing and controlled:

| Box | Event |
| --- | --- |
| `OpenMessageBoxYesNo` | `MessageBoxYesNoClosed(character, text, 1)` for Yes and `0` for No, as numbers |
| `OpenMessageBoxChoice` | `MessageBoxChoiceClosed(character, text, button)` with the text of the button |
| `OpenMessageBox` | `MessageBoxClosed(character, text)` |

`text` is the one that the script gave, and `character` carries the name of its template before the GUID. `example.message-box-answers` in the example mod repeats these four boxes and puts the raw arguments in the text of each assertion. In that form it has not run in the game yet.

So the driver only runs the command and has no option for the keys. The wait of five polls of 100 ms before an answer is part of those 600 ms.

#### Rolls and the dialogue in front of them

The `roll` step presses the roll window until the die has stopped and then its Continue, as a player would. With `dialogue = true` it first leads the open dialogue of the host to the roll:

```lua
Osi.QRY_StartDialog_Fixed(dialog, npc, host)
context:DriveClientWindow("roll", "persuade", {
    dialogue = true,
    answers = { "h<handle of the answer with the roll>", "h<handle of an answer that leads to it>" }
}, function(report, failure)
    local result = report and report.result
    context:Assert("persuaded", failure == nil and result ~= nil and result.Success == true, "The roll succeeded",
        "success", failure or tostring(result and result.FinalResult))
    context:Finish()
end)
```

`answers` are the text handles that the driver may choose, the wanted one first; it takes each once. When none of them is on offer it takes the first answer that BG3 marks as a roll, and when there is none it gives up and lists what was offered. It leaves the dialogue of another character alone. For a roll that a script asks for with `Osi.RequestActiveRoll`, leave both options out. The dialogue is named by the ID of its resource in the DialogBank, not by the UUID inside its file. The driver chooses no bonus and does not touch the die: to hold the result, give the host a boost such as `MinimumRollResult(SkillCheck,20)` through the fixture. The dialogue stays open after its roll; `Osi.DialogRequestStop(npc)` ends it.

`report.states` has one reading for each phase, with the difficulty class and the bonuses shown, `report.result` the reading at the result, and `report.answers` and `report.chosen` what the dialogue offered and what was taken. The file is `roll-window-<stepId>.json`.

| Measured in the private project | Result | Versions |
| --- | --- | --- |
| Rolls inside a dialogue, one of them in Force Turn Based mode | 10 of 10 finished and closed | BG3 4.1.1.7854485 (Steam build 27290467), Script Extender 33.0.0.0 |
| Rolls that a script asked for outside a dialogue | 2 of 2 | the same |
| Time from the request to the closed window | 22 to 33 polls of 100 ms | the same |

All of them needed only the commands of the window. The driver there also had a key to fall back on that no run ever used, so it is left out here. A window that its commands do not move ends the step with `roll-window-not-finished`.

#### What Examine shows of a creature

```lua
context:DriveClientWindow("examine", "goblin", { targetUuid = goblin }, function(report, failure)
    local row = failure == nil and report.model.resistances[1] or nil
    context:Assert("fire-shown", row ~= nil and row.DamageType == "Fire", "Examine shows the resistance", "Fire", failure or tostring(row and row.DamageType))
    context:Finish()
end)
```

This step reads the view model of the creature on the client: `Name`, `race`, `health`, `resistances`, `statuses` and `passives`. It opens no window. `resistances` lists only the damage types with something other than `None`, as `Resistant`, `Immune` or `Vulnerable`. The file is `examine-<stepId>.json` and also has the names that the types of the game declare.

In the private project it read the creature in 8 of 8 trials (BG3 4.1.1.7854485, Steam build 27290467, Script Extender 33.0.0.0). A script never opened the Examine window itself: the event and the bound key of the game were tried three times in each trial without a result, so that part is not here. That the window shows an object of the same type is read in the interface files of the game, not measured. The view model has no member for condition immunities.

### Fights, one turn at a time

`CombatTurnClock` runs a real fight between the host and one NPC that it spawns, and hands you each turn. It spawns the NPC, makes the two hostile, ends turns only when you ask and takes everything back afterwards. Any combat event, cast or change of the two actors that you did not allow fails the run, so what a status or a passive did in a turn is not mixed with something else. The clock listens to nothing until your mod asks for it, once, in its server bootstrap. Call it after you register your own listeners, so that they have run when the clock hands over a turn:

```lua
Mods.BG3InGameHarness.CombatTurnClock.Install()
```

```lua
Run = function(context)
    local clock = Mods.BG3InGameHarness.CombatTurnClock.Create(context, context:CreateFixture(), {
        -- Copies of both actors, before (HostBefore, NPCBefore) and now. Return true to accept them.
        ValidateActors = function(state, phase)
            return state.HostBefore == nil or state.Host.Health[1] == state.HostBefore.Health[1]
        end,
        -- Casts, hits and statuses during the fight. Nothing is allowed here.
        ValidateActivity = function(event, turn) return false end
    })
    clock:Prepare(function()
        clock:Enter(function(first, turn)               -- turn.Actor has the first turn
            clock:Advance(first, function(second)       -- ends it and waits for the next one
                clock:Withdraw(second, function(ledger) -- leaves the fight
                    context:Assert("both-had-a-turn", ledger.Starts[ledger.Host] == 1
                        and ledger.Starts[ledger.NPC] == 1, "Each actor had one turn")
                    context:Finish()
                end)
            end)
        end)
    end)
end
```

A token such as `first` allows one operation. The host has to be outside combat and in control. The comment above `Clock.Create` in `Server/CombatTurnClock.lua` describes every option; these are the usual ones:

| Option | Allows |
| --- | --- |
| `MaxHandoffs` | up to eight ended turns, one by default |
| `NPCCasts`, `NPCTurnEnd` | casts of the NPC in its turn, and a turn that BG3 ends by itself |
| `Actors = 3` with `clock:Join(actor, ready)` | one more actor of yours, on the side of the host |
| `OwnedSummon = true` with `clock:ExpectSummon(token, { Spell, Template, Position })` | one summon that the host casts in its turn |
| `clock:ExpectGroundCast(token, { Actor, Spell, Position, Tolerance })` | one cast at a point of the ground |
| `Concentration`, `SceneItemTarget`, `CastTarget` | functions that accept concentration, an item hit by an aura or another target |
| `SettledTurns = "host"` or `"all"` | turns handed over a little later, once BG3 has counted the previous one |
| `NPCReady(npc)` | returns `true` once your rules mod has finished the new NPC |

The clock knows nothing about your rules mod. Tell it what that mod does by itself, before the first scenario runs:

```lua
local Harness = Mods.BG3InGameHarness
Harness.HostLoans.WoundedStatus = "MYMOD_WOUNDED"              -- follows from the hit points
Harness.HostLoans.MarkPattern = "^MYMOD_%u+_INIT$"             -- only notes that a passive was created
Harness.CombatHostStatuses.Renewed = { MYMOD_FEAT_SPELL = true } -- comes back with a new handle
Harness.RuntimeFixture.GroundTargetSpellPattern = "^Target_MyMod_"
```

Give the clock `OwnedSummon` when the host summons a creature in its turn. In three runs of the private project (BG3 4.1.1.7854485, Script Extender 33.0.0.0) BG3 put the summon in the party and in the initiative group of the host at once, with one point less of initiative, opened its turn beside that of the host and before its `EnteredCombat`, and gave it the control of the player. The clock takes all of this for normal. It finds the creature by its `IsSummon.Summoner`, because the `SummonContainer` of the host never listed it. `clock:SummonEvidence()` returns the summon once BG3 has built it, and `clock:Withdraw` is the only operation after that. The clock takes back its NPC and not the summon: before you create the clock, register `context:Defer(function() Osi.RemoveSummons(host, 0) end)`. How the summon leaves the fight has only run in the offline tests. A host that never rested after the tutorial still has the status `TUT_SUMMON_BLOCK`, and BG3 then refuses its Find Familiar with `CastSpellFailed` and action 0.

What `PrepareActor` and `Boost` give the host is remembered as a loan, and the clock compares the host only once BG3 has published it. If your scenario lends something with an `Osi` call of its own, call `fixture:LendHost({ Boosts = boosts })` or `fixture:LendHost({ Passives = true })` before it.

Times measured in the private project:

| What | Measured | Build |
| --- | --- | --- |
| BG3 ends the turn of the NPC although its cast has just begun | about 470 ms after the start, two runs | 4.1.1.7854485, Script Extender 33.0.0.0 |
| An idle NPC ends its own turn | before 400 ms in one run | 4.1.1.7854485, Script Extender 33.0.0.0 |
| The same | after about 700 ms in another | an earlier build, Script Extender v32 |
| A new summon shows -1 of -1 hit points until its stats arrive | 76 and 99 ms, two runs | an earlier build, Script Extender v32 |

The wait until the NPC has stayed unchanged for 600 ms and the settings above are new in this repository: only the offline tests have run them.

#### The turn of a player that you made

The clock ends the turns of its own fight. In a fight that your scenario drives by itself, use the fixture:

```lua
fixture:EndCombatTurn({ fighter, cleric }, function()
    -- BG3 has closed both turns.
end)
```

It takes one UUID or a list of creatures whose turn is open. The host and an NPC get `Osi.EndTurn`. For an actor that `Osi.MakePlayer` converted that call only writes `TurnActionsCompleted`, and in the logs of the private project the turn stayed open. So the fixture writes `RequestedEndTurn` in `TurnBased` and replicates it, which ended them, most with one request.

Players that follow each other in the order share one place. Their turns open together, and BG3 keeps all of them until each one has asked for the end. In two runs only one of two players asked, and its turn was still open after ten requests. In a third run both asked and both turns closed. `TurnBased` of a player held like this has `IsActiveCombatTurn`, `TurnActionsCompleted` and `RequestedEndTurn` true and `ActedThisRoundInCombat` false. So name all of them in one call, or put a foe between them in the order, which gave each one a turn of its own in the run that tried it.

A turn that is still open after 15 s (or the milliseconds of a third argument) ends the run, and the error names what holds it: who shares the place, a reaction window without an answer or a cast that did not end.

These runs are from the private project (BG3 4.1.1.7854485, Script Extender 33.0.0.0). The method of the fixture is new here and has only run in the offline tests.

### Helpers for the rules of a mod

These modules are not tied to a scenario. Use them from `Mods.BG3InGameHarness` in your tests, or copy the file into your mod: a released mod should not depend on the harness. The numbers below were measured on BG3 4.1.1.7854485 (Steam build 27290467) with Script Extender 33.0.0.0.

#### Was a status replaced?

BG3 has no event for a status that is renewed. It raises `StatusApplied` for the new row and then `StatusRemoved` for the old one, so a rule that ends something at `StatusRemoved` would also end what the new row began. Ask first:

```lua
Ext.Osiris.RegisterListener("StatusRemoved", 4, "after", function(object, status)
    if status ~= "MYMOD_AURA" or Mods.BG3InGameHarness.StatusEnds.Replaced(object, status) then return end
    endTheAura(object)
end)
```

In BG3, `StatusRemoved` of the replaced row came 1 to 33 ms after `StatusApplied` of the new one. `Replaced` answered `true` in all 7 renewals and `false` in all 7 real ends that were heard.

#### Two applications of a status in one tick

When a rule asks twice for the same status on one creature in one tick, for example because two attacks land together, the second one may do nothing. BG3 puts everything that was asked for since its last update in the list of the creature before the first of it takes effect. Then the fields of the status decide, whoever caused it:

| Field | Compares | What acts |
| --- | --- | --- |
| `StackType` `Ignore` | the same status | the one that is there; the new one is dropped |
| `StackType` `Overwrite` | the same status | the last one |
| `StackType` `Additive` | the same status | the one that is there, which lasts longer; the new one never acts while it lives |
| `StackType` `Deactivate` | the same status | none: the one that is there goes and the new one is dropped |
| `StackId` | any status with that `StackId` | with equal `StackPriority` and duration, the first. A higher priority wins, then the longer duration, and one without end yields to one that ends |
| neither | nothing | every one |

So a status that pays damage or healing needs neither field. To ask again a little later is not safe with `Additive`: a status of zero duration was still there after 45 to 90 ms or 480 to 545 ms. And do not count payments with `StatusApplied`, because Osiris also hears it for a row that a `StackId` keeps from acting. In one run it came three times in 3 ms and `StatusRemoved` once.

The table is read in the executable of BG3 4.1.1.7854485. The game showed one case of it: two payments of 4 damage in one tick, by a status with a `StackId`, left 4. The other rows were not measured. For your offline tests `lua-tests/fixtures/status-law.lua` answers which application acts, and needs nothing else of this repository. It answers when it is asked, so it cannot know of a second application that wins in the same tick. Then `ended` names the first one, which in the game never acts: take its effect back in your double.

```lua
local law = dofile("status-law.lua").New({ Now = clock, Field = function(status, field) return STATS[status][field] end })
local acts, told, ended = law:Acts(target, "MYMOD_BURST", 0, source) -- told: StatusApplied is raised
```

#### One status from two auras

Give each aura of your mod a status of its own. An aura gives its status to a creature once, when the creature comes into its list, and from then on only checks that it is inside. When the creature leaves or the aura ends, BG3 removes every row of that status on it that has the same bearer, also the one that another aura of that bearer gave. The other aura does not give it back until the creature has left and come in again.

In one run a creature stood in two auras of the same bearer that gave one status, and the end of one aura took it away for both. With a status for each aura the same scenario passed, and so did two more with other auras and two casters. Auras of two bearers do not disturb each other. The law is read in the executable of the version above.

#### What the events of a hit and a status say

- The damage of a status behind a saving throw (`OnTickRoll`, `OnApplyRoll`) has the cause `None` in `BeforeDealDamage`. Without a save it is `StatusTick`. So `None` does not mean that nobody caused it: `Originator.StatusId` names the status. About 130 to 145 ms later an `AttackedBy` follows with the whole amount, the cause `Attack` and the story action of the cast. One run measured it, on entry and on a tick.
- `Osi.HasActiveStatus` answers 1 before `StatusApplied` reaches a listener. A test that waits for the status and then reads what a listener wrote can come too early, so wait for the record of the listener. One run failed for this.
- `Died` comes when the animation of the death ends. That was 0.3 to 1.5 s after the hit or the script that killed an NPC, and 2.7 s after `Dying` for a member of the party in turn-based mode. A rule that has to act at the moment of the death listens to `Dying`.
- A number of `ExtraData` is a float in Lua: `Ext.Stats.GetStatsManager().ExtraData` answers 20.0 for a key that was written as 20. So `"1d" .. value` is `1d20.0` and `math.type` is not `integer`. Use `math.tointeger`, and let the double of an offline test answer a float too: one that answers 20 hides the mistake.

#### What a roll says about its dice

- **A dropped die is no Advantage.** In `SavingThrowRolledEvent`, `ConditionRoll.Roll.Result.DiscardedDiceTotal` is the die that BG3 left out, and it can be there although the save had neither Advantage nor Disadvantage: in 78 of 162 saves of the logs without either flag. Read the flags in `ConditionRoll.Roll.Roll`. The `Advantage` and `Disadvantage` of the event itself only repeat what the condition of the functor asked for, and a boost never shows there. Both flags of the roll are true when the two cancel each other.
- **`Result.RollsCount` is empty for most rolls.** BG3 fills it only when the roller has a `Reroll` boost for that type of roll. That is read in the executable, and the logs agree: the list was empty in all 69 rolls of a d20 without one and had a row in all 12 with `Reroll(Attack,1,true)`. To read the damage dice give the attacker `Reroll(Damage,0,false)`, which rerolls nothing because no face is 0. In one run a rule then read both dice of a Sneak Attack. `MinimumRollResult` and `MaximumRollResult` act after the list is written.
- **`CriticalHit(AttackTarget,Failure,Never)` refuses only the critical miss.** The target can still take a critical hit, which doubles the dice that a test counts. Give it `CriticalHit(AttackTarget,Success,Never)` as well. This is read in the stats of the game, where adamantine armour has the second one.

#### Is a cast over?

A rule that marks a creature while a cast lives cannot wait for `SpellCastState` to go away: in one run it was still on the entity of the cast 1.5 s after `CastedSpell`, and the mark met the rolls of the next cast. `SpellCastFinishedEvent` comes on the same entity when the cast ends, with `None` as its result, and when BG3 refuses it, with the reason.

```lua
local Span = Mods.BG3InGameHarness.CastSpan
Span.Install()   -- once, from your bootstrap

local function follow(cast)
    if cast.SpellCastState == nil or Span.Over(cast, Span.TAIL_MS) then return unmark(cast) end
    Ext.Timer.WaitFor(100, function() follow(cast) end)
end
```

`Over(cast)` is true from the event on. `Over(cast, Span.TAIL_MS)` leaves 1.5 s more for what the cast still has to land. In the private project the rules built on it passed four scenarios in the game, on the versions above. There the file subscribed by itself when it was loaded; `Install` is new here.

#### Dropping several items

BG3 serves one `Osi.Drop` per creature at a time and forgets the others without an event: a creature told to drop both of its swords in one tick kept the second one in two runs out of two. With the queue below, both swords of the same scenario fell.

```lua
local ordered = Mods.BG3InGameHarness.OrderedDrops
local drops = ordered.Create(ordered.Native())
drops:Ask(sword, function(left) print("sword", left) end)
drops:Ask(dagger)
```

Each item gets its next order after 1 s and is given up after 5 s with a warning. `drops:Empty(items, give, done)` lets go of everything that `items()` returns, and hands what will not fall to `give(item)`. `ordered.Native(paused)` takes a function that says whether a level is changing: BG3 answers then that nothing exists.

For a creature that dies or is unsummoned now there is no time for a queue. `drops:Rush(creature, items, give, done)` orders `give(item, waited)` for everything that `items()` returns in the same tick, asks again in each tick for what is still there, and calls `done(kept)` when nothing is left or after 5 s:

```lua
drops:Rush(summon, function() return thingsOf(summon) end, function(item, waited)
    -- An order to take off and one to move in the same tick only takes the item off when that one comes first.
    local worn = Osi.IsEquipped(item) == 1
    if worn and waited > 0 then Osi.Unequip(summon, item) end
    Osi.ToInventory(item, owner, (Osi.GetStackAmount(item)), 0, 0)
    if worn and waited == 0 then Osi.Unequip(summon, item) end
end)
```

What the game does with several orders for one creature in one tick, read 100 ms later (300 ms for the drops), in two trials of each and one for the worn items:

| Orders in one tick | Served |
| --- | --- |
| `Unequip`, three items | 3 |
| `ToInventory`, two items in the bag | 2 |
| `ToInventory`, two worn items | 2 |
| `RequestDelete`, two items | 2 |
| `Drop`, three items | 1 |

So give things to somebody with `ToInventory` in a rush and leave `Drop` to the queue. A summon that was killed at once was gone 143 ms after the order, and its worn sword and both things in its bag had already moved at the reading after 100 ms. With only one order for each item the worn sword was lost. Four scenarios of the private project passed with it.

One item takes one order in a tick: two runs created an item, sent it to one creature and then to another in the same tick, and 8 s later the second had not got it. Wait until somebody carries the item, then send it on.

#### Who answered a message box?

BG3 sends a box to the player of the character and does not say afterwards who was asked: the event that closes it names the character that this player controls at that moment. A rule that asks a fallen companion hears the name of the selected hero. `MessageBoxAnswers` opens the boxes, remembers who was asked and gives the answer back to that character:

```lua
local boxes = Mods.BG3InGameHarness.MessageBoxAnswers.Shared()
boxes:On("YesNo", function(asked, text, value)
    if text == "Spend the charge?" and value == 1 then spendTheCharge(asked) end
end)
boxes:Ask("YesNo", companion, "Spend the charge?")
```

The kinds are `"YesNo"`, `"Choice"` (with the texts of both buttons as last arguments of `Ask`) and `"Ok"`. The file needs no other module of the harness.

Let the second button be the one that costs nothing, because Escape presses it: `No`, or the second text of a choice. A box with one button stays on the screen. This is deduced and no key was pressed: one run read that the first button has the input `UIAccept` and the second `UICancel`, the interface file of the box has no other way to close it, and the input settings of the game put cancel on Escape.

Measured in the game: with a companion that nobody controlled, the event named the controlled hero, and this module returned Yes and No to the companion. Only read in the executable: BG3 opens the box without looking at whether the character is down or controlled, and it drops a second box with the same text for the same player while the first one stands. For that reason two characters with the same question are asked one after the other here. The offline tests cover this case and the game has not run it.

#### Reading, skipping and halving a functor

Script Extender raises `ExecuteFunctor` right before BG3 runs a list of functors and `AfterExecuteFunctor` right after. The functors belong to the stats entry, so a change made there has to be undone, also when executions nest. `FunctorGate` does both:

```lua
local Gate = Mods.BG3InGameHarness.FunctorGate
local gate = Gate.Create({ RegainHitPoints = true, Kill = true }, function(row)
    if not isCursed(row.Receiver) then return nil end   -- runs as written
    return row.Kind == "Kill" and "skip" or "half"
end, Ext.Utils.PrintWarning)
Ext.Events.ExecuteFunctor:Subscribe(gate.Execute)
Ext.Events.AfterExecuteFunctor:Subscribe(gate.After)
```

`row` also has `Healer` (who causes it), `Status` (what an `ApplyStatus` applies), `Origin` (the status that runs the functor) and `Conditional`. `Receiver` and `Healer` are entities of the event: do not keep them. `Gate.Describe(event)` returns the whole event as plain values for a log or a checkpoint.

Each of these trials ran twice in BG3 with the same result:

| Functor | Verdict | Result | Next execution without verdict |
| --- | --- | --- | --- |
| `RegainHitPoints(25)` | `half` | 12 hit points | 25 |
| `RegainHitPoints(Level+24)` | `half` | 12, from `(Level+24)/2` | not tried |
| `RegainHitPoints(25)` | `skip` | 0 | 25 |
| `Kill()` | `skip` | alive, same hit points | killed |
| `ApplyStatus(...)` | `skip` | not applied | not tried |

Other functor types were not tried. Inside `AfterExecuteFunctor` the hit points of a healed creature still show the value from before the heal; those of a killed one already show 0.

#### A resource that never comes back

Do not give `ReplenishType` `Never` to an action resource that your mod restores. BG3 lowers the maximum of such a resource to what is left each time it is spent, and `RestoreResource` never passes the maximum, neither with a number nor with a percentage. After the first point is spent it gives nothing back. Two runs showed it, and the executable has the rule. The maximum returns when BG3 counts the `ActionResource` boosts of the creature again.

With `Rest` or `ShortRest` the maximum stays, and a restore of the private project passed in the game after that change. Those rests then refill it too. When no rest may do that, write `MaxAmount` from Lua before the restore, which also passed. A test of a refill has to spend the resource first and read 0: with the resource untouched it cannot fail.

#### Long texts in a field of the stats

Script Extender refuses to make a `FixedString` of 2047 characters or more. It logs `Tried to create FixedString of length ... - this will crash!`, goes on, and the field stays empty. A game log showed it for three lists of `ContainerSpells` with 2364 to 2536 characters, and those three spells offered nothing to choose. The exact limit is read in the source of Script Extender. `Boosts`, `ContainerSpells`, `DescriptionParams`, `RootSpellID` and `UseCosts` are such fields; most conditions and functors are not.

For a list that comes from a `.txt` file the game has a limit of its own: it loaded 2048 characters and closed with 2049, in one trial of the private project on an earlier build. So keep both under 2047 and look for that line in the log after your bootstrap writes to the stats.

#### Two modules with the same khn function

BG3 loads the `.khn` helpers of every module, in load order, into one environment, and the last definition of a name wins for all of them. So give your functions a prefix of your own. To extend a function of the game or of another mod, load after it and repeat what it had. This is read in the executable and not measured.

#### Who asked for a summon?

`Ext.System.ServerSummonSpawn` has two lists, and the same thing has another name in each:

| List | What it brings | Who | Spell |
| --- | --- | --- | --- |
| `SummonDescs` | a creature | `SummonTopOwner` | `SpellId` |
| `SummonInInventoryDescs` | an item for an inventory, such as a conjured weapon | `Source` | `Spell` |

Reading a field that the kind does not have raises an error, also behind an `or`. A rule that read `row.SummonTopOwner or row.Source` in both lists stopped at every conjured weapon, in ten logs of the private project.

#### A status made by Lua is lost with the game process

Do not create the stats entry of a lasting status with `Ext.Stats.Create`. BG3 saves the name of each active status and looks its entry up again while it opens the save, before the Lua of the session runs. An entry made by Lua lives as long as the process, so the status is still there after a reload in the same process and is lost when the save is opened in a new one. Write the entry in a `.txt` file of the mod and let Lua only change it.

A test that applies the status, reloads and looks does not catch this, because `--scenarios` and every reload of the harness stay in one process. `Ext.Stats.Get(name).ModId` tells the two apart: it is the module for an entry that was loaded and empty for one that Lua made.

This is read in the source, for BG3 4.1.1.7854485 (Steam build 27290467) with Script Extender 33.0.0.0. It was not measured in the game.

### Character-creation scenarios

`"launch": { "kind": "character-creation", "creationPlan": { ... } }` starts a new campaign instead of loading a save. The plan selects a background by UUID, and optionally a class (`classUuid`), race, subrace and race passive (`racePassiveId`). For a race that offers several passives at once, use `racePassiveGroups` instead of `racePassiveId`: one or two entries such as `{ "capacity": 2, "passiveIds": ["MyMod_TraitA", "MyMod_TraitB"] }`, where `capacity` (1 to 9) is the number of picks of that selector and must equal the number of IDs. The client drives the menus through Noesis commands, skips intro movies and confirms the avatar. It closes the two tutorial questions that BG3 may open during creation. Any other message box is described in the error of the run and left alone. `create-test-fixture` keeps exactly one new save after all assertions pass; `discard-campaign` closes the game without saving. Creation scenarios declare their own `requiredMods` and need a mod that skips the opening sequence (`requiredTransitionModUuid`).

#### A background that BG3 does not take

In 3 of 111 creations of the private project, BG3 ignored the background: the race, its passives and the class were in place, the harness wrote the same background again on every poll, and the phase used its whole 180 s. The client now writes another background after 10 s, so that the next write is a change. If BG3 still has not taken it after 60 s, and the phase has not used its 180 s before, the run ends with `campaign-start-stalled`. That is an error for which `--relaunch-after-crash` repeats the campaign, and its message has what the menu reads and how many times it was written. The three failures were seen in the game. This way out has only run in the offline tests: no run in the game is known to have needed it since.

#### Characters above level 12

BG3 has two limits, and both are in `ExtraData`. `MaxXPLevel` is 12, and `MaximumXPCap` is 200000 (SharedDev). A test mod that adds `Level13` to `Level19` and raises only the first one works up to level 15: level 16 needs 205000 experience, `SetLevel` writes it, and the available level stays at 15 without an error. That was measured in two runs. Raise `MaximumXPCap` too, to 355000 or more for level 20. Classes also need their progression rows above 12. The levels with the higher cap have not been proven in the game yet.

The proficiency bonus stays at 4 as well. Its level map, `StandardProficiencyBonusScale`, ends at level 9 in the game, and 45 readings of `Stats.ProficiencyBonus` at levels 13 to 15 gave 4. A test mod that needs the bonus of those levels has to continue the map, with 5 at level 13 and 6 at level 17. That repair has not been seen in the game yet.

#### The intro of a new campaign

Without the ship, a new campaign opens with a crash cinematic of about 77 s and a wake-up dialogue that waits for an answer. Until both are over the avatar cannot act. Call this once the created avatar stands in `WLD_Main_A` and before the cinematic can have ended, because a wait that finds neither dialogue takes the intro for finished:

```lua
context:WaitForIntro(Osi.GetHostCharacter(), function(result)
    -- result.observed is false if there was no intro left to wait for.
    context:Assert("intro-over", result.observed and result.answered, "The avatar is awake")
    context:Finish()
end)
```

The client skips the cinematic with the command of the dialogue page and gives the first of the two wake-up answers. With `--fast-intro` it also skips the lines before and after that answer. It accepts only these two dialogues of the game, with your avatar as speaker; any other one ends the run with `created-avatar-intro-failed`. The wait gives up after 120 s. `result` has the times and the number of skips, and each step leaves a checkpoint.

| Intro | BG3 4.1.1.7854485 with Script Extender 33.0.0.0 | BG3 before its update of 2026-12-19 |
| --- | --- | --- |
| Cinematic played whole | not tried | 110 to 111 s in 18 campaigns |
| Cinematic skipped | median 36 s, 35 to 37 s in 18 campaigns | median 36 s, 34 to 36 s in 43 campaigns |
| `--fast-intro` | median 12 s, 11 to 15 s in 81 campaigns | not tried |

The skipped cinematic ended after 1 to 4 s. The key for skipping a line (`UISkipDialog`) had no effect on it in the one campaign that only injected the key: 96 presses, 78 s. It stays as the fallback for a page whose command cannot run. These times come from the private project, where the wait was part of its creation scenarios.

## Display modes

- `--display headless` (default) creates one Hyprland headless output and a reserved workspace once per Hyprland session, and moves BG3 there with temporary window rules. BG3 never takes focus. The rules are removed when the run ends, guarded by a watchdog inside Hyprland, so a crashed runner cannot capture a BG3 you start by hand later.
- `--display visible` places a floating, centered BG3 window on the focused monitor.

Without Hyprland, use `--display visible` and expect to adapt `src/node-platform.ts`.

### Pointer input (optional)

Some client checks need the real cursor over a target, for example a spell preview. A scenario opts in with a `pointer` policy in its catalog entry (`operation`, `spellId` and the ordered `steps`), and must then run with `--display visible`. The client renders a unique label over the target; `pointer/bg3-pointer.py` finds it by OCR and moves a temporary relative pointer device to it. It never clicks or presses keys, and it closes the device as soon as the run loses authorization or focus.

The backend needs `python`, `python-evdev`, Pillow, `tesseract` with English data, `grim`, `hyprctl` and write access to `/dev/uinput`. It supports a full BG3 window on a monitor with scale 1 and no rotation. Check the dependencies without starting BG3 or touching the mouse:

```bash
python pointer/bg3-pointer.py --check
```

The backend reads a box of 480x280 pixels around the `projection` that the request brings, in up to five renderings, and the whole window every third frame or when there is no projection. The label has to be exact, unique and read with a confidence of 70 or more. A banner of the game may cover it for a few seconds, so the backend goes on reading until 2 s before the 8 s limit of the runner. If the label is never read, the error says how many frames there were and the nearest readings, and `pointer/*hover-unread.png` keeps the last window. If the backend does not answer at all, the error quotes the last stage it reported.

This was measured on the screenshots that two failed runs left (BG3 4.1.1.7854485 with Script Extender 33.0.0.0, 2560x1440), not in a new run. The 14 that show the label are read inside the box: 13 in 0.2 to 0.4 s and one in about 1 s. Reading the whole window took 1 to 2 s for each and missed most of them. Those screenshots carry the label prefix of the private project, which has the same length as the one used here.

The client side that asks for pointer input (`RuntimeUI.ReportSpellPointer`) has no caller in this repository yet; your scenario or extension provides it.

## Safety guarantees

- **Disposable save only.** A runtime scenario loads one exact save ID from the allowlist. Before changing anything, and again right before launching, the runner checks that the save folder holds a single non-empty `.lsv` whose SHA-256 matches the catalog, and refuses protected saves. In a session the hash is checked again before every in-game reload, and the reload names that same save ID.
- **Never saves over your saves.** Runtime scenarios must use `savePolicy: "never"`; the harness suppresses autosave and refuses save requests. The runner snapshots every save before launch and fails the run if any existing save changes. A creation scenario may add exactly one new save, and only after all its assertions pass.
- **Mod configuration restored byte for byte.** `modsettings.lsx` and `ScriptExtenderSettings.json` are replaced for the run and restored from the exact original bytes afterwards. If another program changed either file meanwhile, the runner fails instead of overwriting it.
- **Steam Cloud left as it was.** Cloud sync for BG3 is disabled through a journal before launch and restored afterwards, including after a crashed run.
- **Run lock.** One run at a time, guarded by `flock` on a stable file. Abandoned locks are recovered only after strict age and identity checks.
- **Only its own process.** The runner records the PID and start time of the BG3 it launched and only ever terminates that process. It refuses to start if another BG3 is running. The exceptions are two helpers that keep the Steam AppID session open: Script Extender's `CrashReporter.exe` after a crash dump from that launch, and the `dxdiag.exe` that BG3 starts at every launch and that can hang. The runner closes them, but only when they descend from the Steam `reaper` recorded above that BG3 while it was alive and started after it.
- **Crash marker.** BG3 can leave an empty `ModCrashSanityCheck` folder after an unclean exit, which disables mods on the next start. The runner removes only that exact empty directory and refuses anything else.

## Development

```bash
pnpm check          # tsc, Vitest and the Lua tests
pnpm test:python    # pointer backend tests (needs Pillow)
```

None of these start BG3, Steam or touch the desktop.

## Acknowledgements

- [BG3 Script Extender](https://github.com/Norbyte/bg3se) by Norbyte (MIT with the Commons Clause). The harness mod runs on it. It is a runtime dependency you install yourself.
- [LSLib](https://github.com/Norbyte/lslib) by Norbyte (MIT), used to pack the mods into `.pak` files.

This is an unofficial fan project. It is not affiliated with or endorsed by Larian Studios. Baldur's Gate 3 is a trademark of its owners.

## License

MIT. See [LICENSE](LICENSE).
