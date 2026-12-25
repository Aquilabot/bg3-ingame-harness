import { spawn, type ChildProcess } from "node:child_process";
import { cp, mkdir, mkdtemp, readFile, readdir, rename, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { setTimeout as wait } from "node:timers/promises";
import { afterEach, describe, expect, it } from "vitest";
import { waitForBg3ClientReady, waitForBg3ModLoad } from "../src/node-platform.js";
import type { Bg3TestPlatform } from "../src/platform.js";
import type { Bg3TestArm } from "../src/protocol.js";
import { runBg3TestSessions } from "../src/session-runner.js";
import {
  armBg3SessionRunInPlace,
  bg3SessionStart,
  waitForBg3CampaignClient,
  waitForBg3SessionReload,
} from "../src/session.js";
import { createBg3TestScenarioCatalog } from "../src/scenario-catalog.js";
import { campaignScenario, testCatalogDefinition } from "./fixtures.js";

const MAIN_MENU_TITLE = "hcd513626gb5dag4f11gbb01gf07ec2826423";
const SCENARIO = "example.background-discard";
const catalog = createBg3TestScenarioCatalog({ ...testCatalogDefinition, scenarios: [campaignScenario(SCENARIO)] });
const games: ChildProcess[] = [];
afterEach(() => { for (const game of games.splice(0)) game.kill("SIGKILL"); });

/**
 * The real session runner, arm transaction, waits and parsers on one side, and
 * the real bridge, client and server Lua on the other, joined only by the files
 * they write. The process, the locks and the save folder are not part of it.
 */
async function playSession(ids: string[], promptTitles: string[]) {
  const root = await mkdtemp(path.join(os.tmpdir(), "bg3-campaign-session-"));
  const harness = path.join(root, "BG3InGameHarness", "TestHarness");
  const armPath = path.join(harness, "arm.json");
  const channel = (runId: string) => path.join(harness, "runs", runId);
  const output: string[] = [];
  const log: string[] = [];
  const arms = new Map<string, Bg3TestArm>();
  const cursor = { sessionId: "", launchRunId: "", runId: "", position: 0 };
  let runs = 0;
  // The runner replaces its files whole, so the game never reads half of one.
  const write = async (file: string, value: unknown) => {
    await writeFile(`${file}.tmp`, JSON.stringify(value));
    await rename(`${file}.tmp`, file);
  };
  const read = async (runId: string, name: string) => {
    try {
      const contents = await readFile(path.join(channel(runId), name), "utf8");
      JSON.parse(contents);
      return contents;
    } catch {
      return undefined;
    }
  };
  const observed = async (runId: string, name: string) => {
    const contents = await read(runId, name);
    return contents === undefined ? undefined : { size: contents.length, contents };
  };
  const polling = { pollMs: 5, now: Date.now, sleep: async (ms: number) => { await wait(ms); } };
  const alive = async () => { if (games.at(-1)?.exitCode !== null) throw new Error(`The game double exited: ${log.join("\n")}`); };
  const window = (runId: string) => {
    const { scenarioId, createdAtEpochMs, expiresAtEpochMs } = arms.get(runId)!;
    return { runId, scenarioId, createdAtEpochMs, expiresAtEpochMs, maxBytes: 1_048_576, ...polling };
  };
  const removeRun = async (runId: string) => {
    await rm(channel(runId), { recursive: true, force: true });
    await rm(armPath, { force: true });
  };
  const platform: Bg3TestPlatform = {
    now: () => new Date(),
    runId: () => `run-${runs += 1}`,
    armRun: async (arm) => {
      arms.set(arm.runId, arm);
      Object.assign(cursor, { sessionId: arm.session!.sessionId, launchRunId: arm.runId, runId: arm.runId, position: 1 });
      await mkdir(channel(arm.runId), { recursive: true });
      await write(armPath, arm);
    },
    writeCommand: (command) => write(path.join(channel(command.runId), "command.json"), command),
    launchGame: async (saveId, runId) => {
      expect(saveId).toBeUndefined();
      const mods = catalog.get(arms.get(runId)!.scenarioId)!.requiredMods.ordered.map((mod) => mod.uuid.toLowerCase());
      const game = spawn("lua", ["test/bg3-campaign-session-game.lua", root, mods.join(","), promptTitles[games.length] ?? MAIN_MENU_TITLE]);
      for (const stream of [game.stdout, game.stderr]) stream.on("data", (data: Buffer) => log.push(...data.toString().trim().split("\n")));
      games.push(game);
      return { pid: game.pid!, startTimeTicks: "1" };
    },
    waitForModLoad: (runId, scenarioId, _mode, timeoutMs) => waitForBg3ModLoad({
      ...window(runId), requiredMods: catalog.get(scenarioId)!.requiredMods, timeoutMs, stabilityMs: 0, assertGameRunning: alive,
      readStartupError: () => observed(runId, "startup-error.json"),
      readAutosaveGuard: () => observed(runId, "autosave-guard.json"),
      readObservation: () => observed(runId, "mod-load.json"),
    }),
    waitForClientReady: (runId, _scenarioId, timeoutMs) => waitForBg3ClientReady({
      ...window(runId), timeoutMs, assertGameRunning: alive, readAcknowledgement: () => observed(runId, "client-ready.json"),
    }),
    waitForSaveLoaded: () => Promise.reject(new Error("a campaign session loads no save")),
    readResult: async (runId) => {
      for (;;) {
        const result = await read(runId, "result.json");
        if (result !== undefined) return result;
        await alive();
        await wait(5);
      }
    },
    releaseSessionRun: async (runId) => {
      await waitForBg3CampaignClient({
        runId, timeoutMs: 10_000, ...polling, assertGameAlive: alive, readArtifact: (name) => read(runId, name),
      });
      await cp(channel(runId), path.join(root, "archive", runId), { recursive: true });
      await removeRun(runId);
    },
    armSessionRun: async (arm, command) => {
      arms.set(arm.runId, arm);
      const none = async () => {};
      await armBg3SessionRunInPlace(
        arm, { ...cursor, loads: 0, start: bg3SessionStart(catalog.get(arm.scenarioId)!)! }, arm.expiresAtEpochMs, Date.now(), {
          assertGameAlive: alive, assertOnlyOwnedGame: none, assertSavesUnchanged: none, extendLock: none, renewDisplay: none,
          assertFixtureHash: () => Promise.reject(new Error("a campaign session has no fixture")),
          countLoads: async () => ({ requests: 0, completed: 0, lastCompleted: false }),
          createChannel: async (runId) => { await mkdir(channel(runId)); },
          writeCommand: platform.writeCommand,
          writeArm: (value) => write(armPath, value),
          writeReloadRequest: (request) => write(path.join(channel(request.runId), "reload-request.json"), request),
          removeArm: () => rm(armPath), removeChannel: (runId) => rm(channel(runId), { recursive: true }),
        }, command,
      );
      Object.assign(cursor, { runId: arm.runId, position: cursor.position + 1 });
    },
    waitForSessionReload: (runId, timeoutMs) => {
      const arm = arms.get(runId)!;
      return waitForBg3SessionReload({
        arm, loads: 0, start: bg3SessionStart(catalog.get(arm.scenarioId)!)!, timeoutMs, acknowledgementTimeoutMs: 20_000, ...polling,
        assertGameAlive: alive, readArtifact: (name) => read(runId, name),
        countLoads: async () => ({ requests: 0, completed: 0, lastCompleted: false }),
      });
    },
    terminateGame: async (game) => {
      expect(game.pid).toBe(games.at(-1)?.pid);
      games.at(-1)!.kill("SIGKILL");
    },
    archiveRunArtifacts: async (runId) => {
      // A state that outlived its campaign would have brought a released channel back.
      expect(await readdir(path.join(harness, "runs"))).toEqual([runId]);
      await cp(channel(runId), path.join(root, "archive", runId), { recursive: true });
    },
    cleanupRun: removeRun,
    writeOutput: (line) => output.push(line),
  };
  try {
    const code = await runBg3TestSessions(
      ["--scenarios", ids.join(","), "--campaign-sessions", "--relaunch-after-crash", "--fast-intro"], platform, catalog,
    );
    const archive = path.join(root, "archive");
    const evidence: Record<string, string[]> = {};
    for (const runId of (await readdir(archive)).sort()) {
      const files = (await readdir(path.join(archive, runId))).sort();
      evidence[runId] = files;
      for (const file of files) {
        expect(JSON.parse(await readFile(path.join(archive, runId, file), "utf8")), `${runId}/${file}`)
          .toMatchObject({ runId, scenarioId: arms.get(runId)!.scenarioId });
      }
    }
    return { code, output, log, evidence };
  } finally {
    await rm(root, { recursive: true, force: true });
  }
}

const RETURNED = ["menu-return-confirming.json", "reload-request.json", "reload-requested.json"];

describe("campaign session over the real files", () => {
  it("plays three campaigns in one game process, each with its own evidence", async () => {
    const { code, output, log, evidence } = await playSession([SCENARIO, SCENARIO, SCENARIO], []);
    expect(output.at(-1), [...output, ...log].join("\n")).toBe("SUMMARY passed=3 failed=0 error=0 not-run=0");
    expect(code).toBe(0);
    // Every menu starts with the autosaves on, and every campaign is entered with them off.
    expect(log).toEqual(["MENU", "CAMPAIGN run-1 false", "MENU", "CAMPAIGN run-2 false", "MENU", "CAMPAIGN run-3 false"]);
    expect(Object.keys(evidence)).toEqual(["run-1", "run-2", "run-3"]);
    expect(evidence["run-1"]).toContain("client-closed.json");
    expect(evidence["run-1"]).not.toContain("reload-requested.json");
    for (const runId of ["run-2", "run-3"]) {
      expect(evidence[runId]).toEqual(expect.arrayContaining([...RETURNED, "autosave-guard.json", "client-ready.json", "result.json"]));
    }
  }, 60_000);

  it("leaves another dialog alone, closes that game and plays the rest in a new one", async () => {
    const { code, output, log } = await playSession([SCENARIO, SCENARIO], ["another-dialog"]);
    expect([...output, ...log].join("\n")).toContain("message-box-unexpected");
    expect(output).toContain("RELAUNCH 1/3: 1 scenarios after runtime");
    expect(output.at(-1)).toBe("SUMMARY passed=2 failed=0 error=0 not-run=0");
    expect(code).toBe(0);
    expect(log).toEqual(["MENU", "CAMPAIGN run-1 false", "MENU", "CAMPAIGN run-3 false"]);
  }, 60_000);
});
