import { spawn, type ChildProcess } from "node:child_process";
import { cp, mkdir, mkdtemp, readFile, readdir, rename, rm, writeFile } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { setTimeout as wait } from "node:timers/promises";
import { afterEach, describe, expect, it } from "vitest";
import { bg3ModLoadStabilityMs, waitForBg3ModLoad } from "../src/node-platform.js";
import type { Bg3SessionRecord, Bg3TestPlatform } from "../src/platform.js";
import type { Bg3SessionReloadRequest, Bg3TestArm } from "../src/protocol.js";
import { runBg3TestSessions } from "../src/session-runner.js";
import {
  armBg3SessionRunInPlace,
  bg3SessionStart,
  waitForBg3SessionReload,
  waitForBg3SessionReuse,
} from "../src/session.js";
import { testCatalog } from "./fixtures.js";

const catalog = testCatalog;
const SCENARIO = "core.runtime-smoke";
const scenario = catalog.get(SCENARIO)!;
const start = bg3SessionStart(scenario)!;
const games: ChildProcess[] = [];
afterEach(() => { for (const game of games.splice(0)) game.kill("SIGKILL"); });

/**
 * The real session runner, arm transaction, waits and parsers on one side, and the real bridge, server harness and
 * world baseline on the other, joined only by the files they write. The process, the locks and the save are not part of it.
 */
async function playSession(count: number, plays: string[], ...flags: string[]) {
  const root = await mkdtemp(path.join(os.tmpdir(), "bg3-reuse-session-"));
  const harness = path.join(root, "BG3InGameHarness", "TestHarness");
  const armPath = path.join(harness, "arm.json");
  const channel = (runId: string) => path.join(harness, "runs", runId);
  const output: string[] = [];
  const log: string[] = [];
  const records: Bg3SessionRecord[] = [];
  const arms = new Map<string, Bg3TestArm>();
  const cursor = { sessionId: "", launchRunId: "", runId: "", position: 0, loads: 0 };
  const since = new Map<string, number>();
  const reused = new Set<string>();
  let runs = 0;
  let firstLine = 0;
  await writeFile(path.join(root, "plays.txt"), plays.join("\n"));
  await writeFile(path.join(root, "scenarios.txt"), `${SCENARIO}=${scenario.requiredAssertionIds.join(",")}`);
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
  const alive = async () => { if (games.at(-1)?.exitCode !== null) throw new Error("The game double exited"); };
  const countLoads = async () => {
    const loads = log.slice(firstLine).filter((line) => line.startsWith("LOAD ")).length;
    return { requests: loads, completed: loads, lastCompleted: loads > 0 };
  };
  const writeRequest = (name: string) => (request: Bg3SessionReloadRequest) => write(path.join(channel(request.runId), name), request);
  const removeRun = async (runId: string) => {
    await rm(channel(runId), { recursive: true, force: true });
    await rm(armPath, { force: true });
  };
  const platform: Bg3TestPlatform = {
    now: () => new Date(),
    runId: () => `run-${runs += 1}`,
    armRun: async (arm) => {
      arms.set(arm.runId, arm);
      Object.assign(cursor, { sessionId: arm.session!.sessionId, launchRunId: arm.runId, runId: arm.runId, position: 1, loads: 1 });
      await mkdir(channel(arm.runId), { recursive: true });
      await write(armPath, arm);
    },
    writeCommand: (command) => write(path.join(channel(command.runId), "command.json"), command),
    launchGame: async () => {
      firstLine = log.length;
      const order = scenario.requiredMods.ordered.map((mod) => mod.uuid.toLowerCase());
      const game = spawn("lua", ["test/bg3-reuse-session-game.lua", root, order.join(","), path.join(root, "plays.txt")]);
      for (const stream of [game.stdout, game.stderr]) stream.on("data", (data: Buffer) => log.push(...data.toString().trim().split("\n")));
      games.push(game);
      return { pid: game.pid!, startTimeTicks: "1" };
    },
    waitForModLoad: (runId, _scenarioId, _mode, timeoutMs) => {
      const { scenarioId, createdAtEpochMs, expiresAtEpochMs } = arms.get(runId)!;
      return waitForBg3ModLoad({
        runId, scenarioId, createdAtEpochMs, expiresAtEpochMs, maxBytes: 1_048_576, ...polling,
        requiredMods: scenario.requiredMods, timeoutMs, assertGameRunning: alive,
        stabilityMs: bg3ModLoadStabilityMs(reused.has(runId) ? { reused: true } : {}),
        readStartupError: () => observed(runId, "startup-error.json"),
        readAutosaveGuard: () => observed(runId, "autosave-guard.json"),
        readObservation: () => observed(runId, "mod-load.json"),
      });
    },
    waitForSaveLoaded: async () => {},
    readResult: async (runId) => {
      for (;;) {
        const result = await read(runId, "result.json");
        if (result !== undefined) return result;
        await alive();
        await wait(5);
      }
    },
    releaseSessionRun: async (runId) => {
      await cp(channel(runId), path.join(root, "archive", runId), { recursive: true });
      await removeRun(runId);
    },
    armSessionRun: async (arm, command, scenariosSinceLoad) => {
      arms.set(arm.runId, arm);
      if (scenariosSinceLoad !== undefined) since.set(arm.runId, scenariosSinceLoad);
      const none = async () => {};
      await armBg3SessionRunInPlace(arm, { ...cursor, start }, arm.expiresAtEpochMs, Date.now(), {
        assertGameAlive: alive, assertOnlyOwnedGame: none, assertSavesUnchanged: none, assertFixtureHash: none,
        extendLock: none, renewDisplay: none, countLoads,
        createChannel: async (runId) => { await mkdir(channel(runId)); },
        writeCommand: platform.writeCommand,
        writeArm: (value) => write(armPath, value),
        writeReloadRequest: writeRequest(scenariosSinceLoad === undefined ? "reload-request.json" : "reuse-request.json"),
        removeArm: () => rm(armPath), removeChannel: (runId) => rm(channel(runId), { recursive: true }),
      }, command);
      Object.assign(cursor, { runId: arm.runId, position: cursor.position + 1 });
    },
    waitForSessionReuse: async (runId, timeoutMs) => {
      const arm = arms.get(runId)!;
      const answer = await waitForBg3SessionReuse({
        arm, start, loads: cursor.loads, scenariosSinceLoad: since.get(runId)!, timeoutMs, ...polling,
        assertGameAlive: alive, readArtifact: (name) => read(runId, name), countLoads,
        requestReload: () => writeRequest("reload-request.json")({
          schemaVersion: 2, runId, scenarioId: arm.scenarioId, sessionId: arm.session!.sessionId,
          previousRunId: arm.session!.previousRunId!, saveId: arm.saveId, requestedAtEpochMs: Date.now(),
        }),
      });
      const restored = answer.restored === undefined ? {} : { restored: answer.restored };
      if (answer.status === "refused") return { reused: false, difference: answer.difference!, ...restored };
      reused.add(runId);
      return { reused: true, ...restored };
    },
    waitForSessionReload: async (runId, timeoutMs) => {
      await waitForBg3SessionReload({
        arm: arms.get(runId)!, start, loads: cursor.loads, timeoutMs, acknowledgementTimeoutMs: 20_000, ...polling,
        assertGameAlive: alive, readArtifact: (name) => read(runId, name), countLoads,
      });
      cursor.loads += 1;
    },
    terminateGame: async () => { games.at(-1)!.kill("SIGKILL"); },
    archiveRunArtifacts: async (runId) => { await cp(channel(runId), path.join(root, "archive", runId), { recursive: true }); },
    cleanupRun: removeRun,
    recordSession: async (_sessionId, record) => { records.push(record); },
    writeOutput: (line) => output.push(line),
  };
  try {
    const code = await runBg3TestSessions(
      ["--scenarios", Array.from({ length: count }, () => SCENARIO).join(","), "--reuse-world", "--relaunch-after-crash", ...flags], platform, catalog,
    );
    const evidence: Record<string, string[]> = {};
    for (const runId of (await readdir(path.join(root, "archive"))).sort()) {
      evidence[runId] = (await readdir(path.join(root, "archive", runId))).sort();
    }
    return { code, output, log, records, evidence };
  } finally {
    await rm(root, { recursive: true, force: true });
  }
}

const own = (output: string[]) => output.filter((line) => /^(PASS (world-reused|fixture-reloaded|core\.)|FAIL core\.|RETRY|REFUSED|RELAUNCH)/.test(line))
  .map((line) => line.replace(/:.*/, ""));

describe("the mod load of a run", () => {
  const observeOnce = async (run: { reused?: true }) => {
    let now = 0;
    const evidence = (status: string, more: object) => async () => {
      const contents = JSON.stringify({ schemaVersion: 2, runId: "run-2", scenarioId: SCENARIO, status, ...more });
      return { size: contents.length, contents };
    };
    await waitForBg3ModLoad({
      runId: "run-2", scenarioId: SCENARIO, createdAtEpochMs: 0, expiresAtEpochMs: 60_000, timeoutMs: 10_000, pollMs: 250,
      requiredMods: scenario.requiredMods, maxBytes: 1_048_576, stabilityMs: bg3ModLoadStabilityMs(run),
      now: () => now, sleep: async (ms) => { now += ms; }, assertGameRunning: async () => {}, readStartupError: async () => undefined,
      readAutosaveGuard: evidence("suppressed", { suppressedAtEpochMs: 0 }),
      readObservation: evidence("observed", {
        observedAtEpochMs: 0, loadOrder: scenario.requiredMods.ordered.map((mod) => mod.uuid.toLowerCase()),
      }),
    });
    return now;
  };

  it("takes the one observation that a reused world writes at once", async () => {
    await expect(observeOnce({ reused: true })).resolves.toBe(0);
  });

  it("still waits for a load order that stays the same after a load", async () => {
    expect(bg3ModLoadStabilityMs(undefined)).toBe(1_000);
    await expect(observeOnce({})).rejects.toThrow("waiting for the builtin mod-load observation");
  });
});

describe("reused worlds over the real files", () => {
  it("goes on after a clean pass, reloads a wounded world and repeats a failure on a fresh one", async () => {
    const { code, output, log, records, evidence } = await playSession(4, ["pass", "wound", "pass", "fail", "pass"]);
    expect(own(output), [...output, ...log].join("\n")).toEqual([
      `PASS ${SCENARIO}`,
      "PASS world-reused", `PASS ${SCENARIO}`,
      "REFUSED world-reuse", "PASS fixture-reloaded", `PASS ${SCENARIO}`,
      "PASS world-reused", `RETRY ${SCENARIO}`, "PASS fixture-reloaded", `PASS ${SCENARIO}`,
    ]);
    expect(output.find((line) => line.startsWith("REFUSED"))).toContain("health: hp 42.00 at the load, 41.00 now");
    expect(code).toBe(0);
    expect(output.at(-1)).toBe("SUMMARY passed=4 failed=0 error=0 not-run=0");
    expect(log.filter((line) => line.startsWith("LOAD"))).toHaveLength(3);
    expect(evidence["run-1"]).toContain("world-baseline.json");
    expect(evidence["run-2"]).toEqual(expect.arrayContaining(["autosave-guard.json", "mod-load.json", "reuse-answer.json", "reuse-request.json", "result.json"]));
    expect(evidence["run-2"]).not.toContain("reload-requested.json");
    expect(evidence["run-3"]).toEqual(expect.arrayContaining(["reuse-answer.json", "reload-request.json", "reload-requested.json", "world-baseline.json"]));
    expect(records[0]?.runs.map((run) => [run.status, run.scenariosSinceLoad, run.retried])).toEqual([
      ["passed", undefined, undefined], ["passed", 1, undefined], ["passed", undefined, undefined],
      ["failed", 1, true], ["passed", undefined, undefined],
    ]);
  }, 60_000);

  it("goes on after what it could undo and after a clean failure", async () => {
    const { code, output, log, records } = await playSession(4, ["loot", "pass", "wound", "fail", "pass"], "--continue-after-fail");
    expect(own(output), [...output, ...log].join("\n")).toEqual([
      `PASS ${SCENARIO}`,
      "PASS world-reused", `PASS ${SCENARIO}`,
      "PASS world-reused", `PASS ${SCENARIO}`,
      "REFUSED world-reuse", "PASS fixture-reloaded", `FAIL ${SCENARIO}`,
    ]);
    const restored = "item Template_88888888 88888888-8888-4888-8888-000000000001";
    expect(output).toContain(`RESTORED world: position 2, before the last comparison: ${restored}`);
    expect(output.filter((line) => line.startsWith("WORLD"))).toEqual([
      `WORLD ${SCENARIO}: fresh load`,
      `WORLD ${SCENARIO}: reused after 1 since the load, restored ${restored}`,
      `WORLD ${SCENARIO}: reused after 2 since the load`,
      `WORLD ${SCENARIO}: fresh load`,
    ]);
    expect(records[0]?.runs.map((run) => run.restored)).toEqual([undefined, restored, undefined, undefined]);
    expect(code).toBe(1);

    const failed = await playSession(3, ["fail", "pass", "pass"], "--continue-after-fail");
    expect(own(failed.output), [...failed.output, ...failed.log].join("\n")).toEqual([
      `FAIL ${SCENARIO}`, "PASS world-reused", `PASS ${SCENARIO}`, "PASS world-reused", `PASS ${SCENARIO}`,
    ]);
    expect(failed.log.filter((line) => line.startsWith("LOAD"))).toHaveLength(1);
  }, 60_000);

  it("repeats a scenario that closed the game on a reused world in the next launch", async () => {
    const { code, output, log } = await playSession(2, ["pass", "exit"]);
    // The second launch reads the plan from its start, so its only scenario passes.
    expect(own(output), [...output, ...log].join("\n")).toEqual([
      `PASS ${SCENARIO}`, "PASS world-reused", `RETRY ${SCENARIO}`, "RELAUNCH 1/3", `PASS ${SCENARIO}`,
    ]);
    expect(code).toBe(0);
  }, 60_000);
});
