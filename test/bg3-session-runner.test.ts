import { describe, expect, it } from "vitest";
import {
  Bg3TestInterruptedError,
  Bg3TestTimeoutError,
  Bg3UnsafeStateError,
  type Bg3SessionRecord,
  type Bg3TestPlatform,
} from "../src/platform.js";
import type { Bg3TestArm, Bg3TestCommand } from "../src/protocol.js";
import { runBg3Test } from "../src/runner.js";
import { bg3ResultAllowsSessionToContinue, planBg3SessionUnits } from "../src/session-runner.js";
import { createBg3TestScenarioCatalog } from "../src/scenario-catalog.js";
import {
  FIXTURE_LSV_SHA256,
  FIXTURE_SAVE_ID,
  exampleMod,
  harnessMod,
  testCatalog,
  testCatalogDefinition,
} from "./fixtures.js";

const SECOND_SAVE_ID = "harness-second__AutoSave_0";

// The shared catalog plus a pointer scenario and a runtime scenario on a
// second fixture, so planning can be checked across every kind of unit.
const sessionCatalog = createBg3TestScenarioCatalog({
  ...testCatalogDefinition,
  allowedRuntimeSaveIds: [FIXTURE_SAVE_ID, SECOND_SAVE_ID],
  runtimeFixtures: [
    ...testCatalogDefinition.runtimeFixtures,
    {
      id: "second",
      saveId: SECOND_SAVE_ID,
      expectedLsvSha256: FIXTURE_LSV_SHA256.replace(/^5/, "6"),
      requiredMods: testCatalogDefinition.runtimeFixtures[0]!.requiredMods,
    },
  ],
  scenarios: [
    ...testCatalogDefinition.scenarios,
    {
      id: "example.pointer-preview",
      ownerModUuid: exampleMod.uuid,
      savePolicy: "never",
      timeoutMs: 360_000,
      launch: { kind: "runtime", fixtureId: "baseline" },
      requiredAssertionIds: ["host-entity"],
      pointer: { operation: "preview-target", spellId: "Target_Example", steps: ["one"] },
    },
    {
      id: "example.second-fixture",
      ownerModUuid: harnessMod.uuid,
      savePolicy: "never",
      timeoutMs: 360_000,
      launch: { kind: "runtime", fixtureId: "second" },
      requiredAssertionIds: ["host-entity"],
    },
  ],
});

type Outcome = "passed" | "failed" | "error";

interface FakeOptions {
  /** Result status by 1-based run number across the whole batch. */
  outcomes?: Record<number, Outcome>;
  readResultThrows?: Record<number, Error>;
  /** Error code of an error result by run number; scenario-timeout otherwise. */
  errorCodes?: Record<number, string>;
  reloadThrows?: Record<number, Error>;
  armSessionThrows?: Record<number, Error>;
  terminateThrowsOnCall?: number;
  releaseThrows?: Record<number, Error>;
  terminateThrows?: boolean;
  abortAfterRun?: { run: number; controller: AbortController };
}

function fakePlatform(options: FakeOptions = {}) {
  const calls: string[] = [];
  const output: string[] = [];
  const arms: Bg3TestArm[] = [];
  const sessionArms: Bg3TestArm[] = [];
  const commands: Bg3TestCommand[] = [];
  const records: Bg3SessionRecord[] = [];
  let runCounter = 0;
  let clock = Date.parse("2026-10-24T12:00:00.000Z");
  // Shared state as the node platform would hold it: one lock and one Steam
  // Cloud transaction per launch, restored only by the final cleanup.
  const shared = {
    lockAcquisitions: 0,
    lockHeldBy: undefined as string | undefined,
    steamCloudDisabledBy: undefined as string | undefined,
    steamCloudPreparations: 0,
    steamCloudRestores: 0,
    liveGame: false,
  };
  const runNumber = new Map<string, number>();
  const scenarioOf = new Map<string, string>();
  const created = new Map<string, number>();
  const expires = new Map<string, number>();

  const platform: Bg3TestPlatform = {
    now: () => {
      clock += 1_000;
      return new Date(clock);
    },
    runId: () => {
      runCounter += 1;
      const id = `run-${runCounter}`;
      runNumber.set(id, runCounter);
      return id;
    },
    armRun: async (arm) => {
      calls.push(`arm:${arm.runId}`);
      arms.push(arm);
      expect(shared.lockHeldBy).toBeUndefined();
      shared.lockAcquisitions += 1;
      shared.lockHeldBy = arm.runId;
      scenarioOf.set(arm.runId, arm.scenarioId);
      created.set(arm.runId, arm.createdAtEpochMs);
      expires.set(arm.runId, arm.expiresAtEpochMs);
    },
    archiveRunArtifacts: async (runId) => {
      calls.push(`archive:${runId}`);
    },
    writeCommand: async (command) => {
      calls.push(`command:${command.runId}`);
      commands.push(command);
    },
    launchGame: async (saveId, runId, mode, display) => {
      calls.push(`launch:${runId}:${saveId ?? "new"}:${mode}:${display ?? ""}`);
      expect(shared.liveGame).toBe(false);
      shared.liveGame = true;
      shared.steamCloudPreparations += 1;
      shared.steamCloudDisabledBy = runId;
      return { pid: 4100 + shared.steamCloudPreparations, startTimeTicks: "1" };
    },
    waitForModLoad: async (runId) => {
      calls.push(`mods:${runId}`);
    },
    waitForSaveLoaded: async (saveId) => {
      calls.push(`loaded:${saveId}`);
    },
    waitForClientReady: async (runId) => {
      calls.push(`client-ready:${runId}`);
    },
    validateNewSave: async () => "new-save",
    readResult: async (runId) => {
      calls.push(`result:${runId}`);
      const number = runNumber.get(runId) as number;
      const thrown = options.readResultThrows?.[number];
      if (thrown !== undefined) throw thrown;
      if (options.abortAfterRun?.run === number) options.abortAfterRun.controller.abort("SIGINT");
      const status = options.outcomes?.[number] ?? "passed";
      const scenarioId = scenarioOf.get(runId) as string;
      const assertions = [...(sessionCatalog.get(scenarioId)?.requiredAssertionIds ?? [])].map((id) => ({
        id, passed: true, message: `${id} holds`,
      }));
      if (status === "failed") assertions.push({ id: "extra", passed: false, message: "extra fails" });
      const start = (created.get(runId) as number) + 1_000;
      return JSON.stringify({
        schemaVersion: 2,
        runId,
        scenarioId,
        status,
        startedAtEpochMs: start,
        completedAtEpochMs: Math.min(start + 1_000, expires.get(runId) as number),
        assertions: status === "error" ? [] : assertions,
        ...(status === "error" ? {
          error: { code: options.errorCodes?.[number] ?? "scenario-timeout", message: "Scenario timed out" },
        } : {}),
      });
    },
    terminateGame: async () => {
      calls.push("terminate");
      shared.liveGame = false;
      const terminations = calls.filter((call) => call === "terminate").length;
      if (options.terminateThrows === true || options.terminateThrowsOnCall === terminations) {
        throw new Error("terminate failed");
      }
    },
    cleanupRun: async (runId) => {
      calls.push(`cleanup:${runId}`);
      if (shared.lockHeldBy !== undefined && !shared.liveGame) {
        // Only the final cleanup of a launch restores Steam Cloud and releases the lock.
        if (shared.steamCloudDisabledBy !== undefined) {
          shared.steamCloudRestores += 1;
          shared.steamCloudDisabledBy = undefined;
        }
        shared.lockHeldBy = undefined;
      }
    },
    releaseSessionRun: async (runId) => {
      calls.push(`release:${runId}`);
      expect(shared.liveGame).toBe(true);
      const thrown = options.releaseThrows?.[runNumber.get(runId) as number];
      if (thrown !== undefined) throw thrown;
    },
    armSessionRun: async (arm) => {
      calls.push(`arm-session:${arm.runId}`);
      expect(shared.liveGame).toBe(true);
      expect(shared.lockHeldBy).toBe(arm.session?.launchRunId);
      const thrown = options.armSessionThrows?.[runNumber.get(arm.runId) as number];
      if (thrown !== undefined) throw thrown;
      sessionArms.push(arm);
      scenarioOf.set(arm.runId, arm.scenarioId);
      created.set(arm.runId, arm.createdAtEpochMs);
      expires.set(arm.runId, arm.expiresAtEpochMs);
    },
    waitForSessionReload: async (runId) => {
      calls.push(`reload:${runId}`);
      const thrown = options.reloadThrows?.[runNumber.get(runId) as number];
      if (thrown !== undefined) throw thrown;
    },
    recordSession: async (_sessionId, record) => {
      records.push(record);
    },
    writeOutput: (line) => output.push(line),
  };
  return { platform, calls, output, arms, sessionArms, commands, records, shared };
}

async function run(arguments_: string[], fake: ReturnType<typeof fakePlatform>, signal?: AbortSignal): Promise<number> {
  return runBg3Test(arguments_, fake.platform, sessionCatalog, signal);
}

describe("bg3:test --scenarios session batches", () => {
  it("runs three runtime scenarios in one launch and reloads the fixture before each later one", async () => {
    const fake = fakePlatform();
    const exitCode = await run(
      ["--scenarios", "core.runtime-smoke,example.runtime-mechanic,core.runtime-smoke"],
      fake,
    );

    expect(exitCode).toBe(0);
    expect(fake.calls).toEqual([
      "cleanup:run-1",
      "arm:run-1",
      `launch:run-1:${FIXTURE_SAVE_ID}:runtime:headless`,
      "mods:run-1",
      `loaded:${FIXTURE_SAVE_ID}`,
      "command:run-1",
      "result:run-1",
      "release:run-1",
      "arm-session:run-2",
      "reload:run-2",
      "mods:run-2",
      "command:run-2",
      "result:run-2",
      "release:run-2",
      "arm-session:run-3",
      "reload:run-3",
      "mods:run-3",
      "command:run-3",
      "result:run-3",
      "terminate",
      "archive:run-3",
      "cleanup:run-3",
    ]);
    expect(fake.arms.map((arm) => arm.session)).toEqual([
      { sessionId: "session-run-1", position: 1, launchRunId: "run-1" },
    ]);
    expect(fake.sessionArms.map((arm) => arm.session)).toEqual([
      { sessionId: "session-run-1", position: 2, launchRunId: "run-1", previousRunId: "run-1" },
      { sessionId: "session-run-1", position: 3, launchRunId: "run-1", previousRunId: "run-2" },
    ]);
    // Each run keeps its own arm and command, never another run's.
    expect(fake.commands.map((command) => [command.runId, command.scenarioId])).toEqual([
      ["run-1", "core.runtime-smoke"],
      ["run-2", "example.runtime-mechanic"],
      ["run-3", "core.runtime-smoke"],
    ]);
    for (const arm of [...fake.arms, ...fake.sessionArms]) {
      expect(arm.mode).toBe("runtime");
      expect(arm.savePolicy).toBe("never");
      expect(arm.saveId).toBe(FIXTURE_SAVE_ID);
    }
    expect(fake.output).toContain("PASS fixture-reloaded: harness-fixture__AutoSave_0 reloaded in game for position 2");
    expect(fake.output.filter((line) => /^PASS (core|example)\./.test(line))).toEqual([
      "PASS core.runtime-smoke",
      "PASS example.runtime-mechanic",
      "PASS core.runtime-smoke",
    ]);
    expect(fake.output.at(-1)).toBe("SUMMARY passed=3 failed=0 error=0 not-run=0");
    expect(fake.records).toHaveLength(1);
    expect(fake.records[0]).toMatchObject({
      sessionId: "session-run-1",
      launchRunId: "run-1",
      saveId: FIXTURE_SAVE_ID,
      endReason: "completed",
      runs: [
        { position: 1, scenarioId: "core.runtime-smoke", status: "passed", runId: "run-1" },
        { position: 2, scenarioId: "example.runtime-mechanic", status: "passed", runId: "run-2" },
        { position: 3, scenarioId: "core.runtime-smoke", status: "passed", runId: "run-3" },
      ],
    });
  });

  it("holds one lock and one Steam Cloud transaction across the whole session", async () => {
    const fake = fakePlatform();
    expect(await run(["--scenarios", "core.runtime-smoke,core.runtime-smoke,core.runtime-smoke"], fake)).toBe(0);
    expect(fake.shared.lockAcquisitions).toBe(1);
    expect(fake.shared.steamCloudPreparations).toBe(1);
    expect(fake.shared.steamCloudRestores).toBe(1);
    expect(fake.shared.lockHeldBy).toBeUndefined();
    expect(fake.shared.steamCloudDisabledBy).toBeUndefined();
    expect(fake.calls.filter((call) => call === "terminate")).toHaveLength(1);
    expect(fake.calls.filter((call) => call.startsWith("cleanup:"))).toEqual(["cleanup:run-1", "cleanup:run-3"]);
  });

  it("ends the session at the first failure and reports the rest as not run", async () => {
    const fake = fakePlatform({ outcomes: { 2: "failed" } });
    const exitCode = await run(
      ["--scenarios", "core.runtime-smoke,core.runtime-smoke,example.runtime-mechanic,core.runtime-smoke"],
      fake,
    );
    expect(exitCode).toBe(1);
    expect(fake.calls).not.toContain("release:run-2");
    expect(fake.calls.slice(-3)).toEqual(["terminate", "archive:run-2", "cleanup:run-2"]);
    expect(fake.output).toContain("FAIL core.runtime-smoke");
    expect(fake.output).toContain("NOT-RUN example.runtime-mechanic: an earlier run ended the batch");
    expect(fake.output.filter((line) => line.startsWith("NOT-RUN"))).toHaveLength(2);
    expect(fake.output.at(-1)).toBe("SUMMARY passed=1 failed=1 error=0 not-run=2");
    expect(fake.records[0]?.endReason).toBe("scenario-failed");
    expect(fake.records[0]?.runs.map((entry) => entry.status)).toEqual(["passed", "failed", "not-run", "not-run"]);
    expect(fake.shared.steamCloudRestores).toBe(1);
  });

  it("ends the session on a scenario error result", async () => {
    const fake = fakePlatform({ outcomes: { 1: "error" } });
    expect(await run(["--scenarios", "core.runtime-smoke,core.runtime-smoke"], fake)).toBe(1);
    expect(fake.output).toContain("ERROR scenario-timeout: Scenario timed out");
    expect(fake.calls).not.toContain("release:run-1");
    expect(fake.records[0]?.runs).toEqual([
      { position: 1, scenarioId: "core.runtime-smoke", status: "error", runId: "run-1", errorCode: "scenario-timeout" },
      { position: 2, scenarioId: "core.runtime-smoke", status: "not-run" },
    ]);
  });

  it("finalizes the launch once when BG3 crashes in the middle of a session", async () => {
    const fake = fakePlatform({
      readResultThrows: { 2: new Error("BG3 exited before the Server result was available") },
    });
    const exitCode = await run(["--scenarios", "core.runtime-smoke,core.runtime-smoke,core.runtime-smoke"], fake);
    expect(exitCode).toBe(1);
    expect(fake.output).toContain("ERROR runtime: BG3 exited before the Server result was available");
    expect(fake.calls.slice(-3)).toEqual(["terminate", "archive:run-2", "cleanup:run-2"]);
    expect(fake.calls.filter((call) => call === "terminate")).toHaveLength(1);
    expect(fake.records[0]?.runs.map((entry) => entry.status)).toEqual(["passed", "error", "not-run"]);
    expect(fake.records[0]?.endReason).toBe("runtime");
    expect(fake.shared.lockHeldBy).toBeUndefined();
    expect(fake.shared.steamCloudRestores).toBe(1);
  });

  it("ends the session when the in-game reload cannot be verified", async () => {
    const fake = fakePlatform({
      reloadThrows: { 2: new Bg3TestTimeoutError("Timed out waiting for the in-game reload") },
    });
    expect(await run(["--scenarios", "core.runtime-smoke,core.runtime-smoke,core.runtime-smoke"], fake)).toBe(1);
    expect(fake.output).toContain("ERROR timeout: Timed out waiting for the in-game reload");
    expect(fake.calls).not.toContain("command:run-2");
    expect(fake.calls.slice(-3)).toEqual(["terminate", "archive:run-2", "cleanup:run-2"]);
    // No command reached BG3, so the second scenario never ran.
    expect(fake.records[0]?.runs.map((entry) => entry.status)).toEqual(["passed", "not-run", "not-run"]);
  });

  it("files the launch evidence with the released run when the next arm is refused", async () => {
    const fake = fakePlatform({ armSessionThrows: { 2: new Error("BG3 requested unexpected save Other") } });
    expect(await run(["--scenarios", "core.runtime-smoke,core.runtime-smoke"], fake)).toBe(1);
    expect(fake.calls.slice(-5)).toEqual([
      "release:run-1",
      "arm-session:run-2",
      "terminate",
      "archive:run-1",
      "cleanup:run-1",
    ]);
    expect(fake.records[0]?.runs.map((entry) => entry.status)).toEqual(["passed", "not-run"]);
  });

  it("finalizes through the previous run when releasing it fails", async () => {
    const fake = fakePlatform({ releaseThrows: { 1: new Error("archive failed") } });
    expect(await run(["--scenarios", "core.runtime-smoke,core.runtime-smoke"], fake)).toBe(1);
    expect(fake.calls.slice(-3)).toEqual(["terminate", "archive:run-1", "cleanup:run-1"]);
    expect(fake.calls).not.toContain("arm-session:run-2");
  });

  it("stops the batch and reports later units as not run after a finalization failure", async () => {
    const fake = fakePlatform({ terminateThrows: true });
    expect(await run(["--scenarios", "core.runtime-smoke,example.second-fixture"], fake)).toBe(1);
    expect(fake.output.some((line) => line.startsWith("ERROR session-finalization: terminate failed"))).toBe(true);
    expect(fake.output).toContain("NOT-RUN example.second-fixture: an earlier run ended the batch");
    expect(fake.calls.filter((call) => call.startsWith("launch:"))).toHaveLength(1);
  });

  it("finalizes and exits 130 when interrupted between session runs", async () => {
    const controller = new AbortController();
    const fake = fakePlatform({ abortAfterRun: { run: 1, controller } });
    expect(await run(["--scenarios", "core.runtime-smoke,core.runtime-smoke"], fake, controller.signal)).toBe(130);
    expect(fake.output.some((line) => line.startsWith("ERROR interrupted:"))).toBe(true);
    expect(fake.calls).not.toContain("arm-session:run-2");
    expect(fake.calls.slice(-3)).toEqual(["terminate", "archive:run-1", "cleanup:run-1"]);
  });

  it("splits a long group into several launches", async () => {
    const fake = fakePlatform();
    expect(await run(
      ["--scenarios", "core.runtime-smoke,core.runtime-smoke,core.runtime-smoke", "--max-session-runs", "2"],
      fake,
    )).toBe(0);
    expect(fake.calls.filter((call) => call.startsWith("launch:"))).toHaveLength(2);
    expect(fake.records.map((record) => record.runs.length)).toEqual([2, 1]);
    expect(fake.output).toContain("PLAN 3 scenarios in 2 launches");
  });

  it("gives creation and pointer scenarios their own launch and groups runtime scenarios by fixture", async () => {
    const fake = fakePlatform();
    const exitCode = await run(
      [
        "--scenarios",
        "core.runtime-smoke,example.background-creation,example.second-fixture,example.runtime-mechanic,example.pointer-preview",
        "--display",
        "visible",
      ],
      fake,
    );
    expect(exitCode).toBe(0);
    expect(fake.calls.filter((call) => call.startsWith("launch:"))).toEqual([
      `launch:run-1:${FIXTURE_SAVE_ID}:runtime:visible`,
      "launch:run-3:new:character-creation:visible",
      `launch:run-4:${SECOND_SAVE_ID}:runtime:visible`,
      `launch:run-5:${FIXTURE_SAVE_ID}:runtime:visible`,
    ]);
    // The baseline group runs smoke and mechanic in one launch; the creation
    // run and the pointer run never carry a session block.
    expect(fake.sessionArms.map((arm) => [arm.runId, arm.scenarioId])).toEqual([["run-2", "example.runtime-mechanic"]]);
    const creationArm = fake.arms.find((arm) => arm.scenarioId === "example.background-creation");
    expect(creationArm?.session).toBeUndefined();
    const pointerArm = fake.arms.find((arm) => arm.scenarioId === "example.pointer-preview");
    expect(pointerArm?.session).toBeUndefined();
    expect(fake.output).toContain("SINGLE example.background-creation");
    expect(fake.output).toContain("SAVE new-save");
  });

  it("plans units in order of first appearance", () => {
    const get = (id: string) => sessionCatalog.get(id)!;
    const units = planBg3SessionUnits(
      [get("core.runtime-smoke"), get("example.second-fixture"), get("example.runtime-mechanic"), get("example.background-creation")],
      20,
    );
    expect(units.map((unit) => unit.kind === "single"
      ? `single:${unit.entry.scenario.id}`
      : `session:${unit.entries.map((entry) => entry.scenario.id).join("+")}`)).toEqual([
      "session:core.runtime-smoke+example.runtime-mechanic",
      "session:example.second-fixture",
      "single:example.background-creation",
    ]);
  });

  it("reads one scenario id per line from a file and ignores comments", async () => {
    const fake = fakePlatform();
    const file = "# smoke twice\ncore.runtime-smoke\n\ncore.runtime-smoke # again\n";
    const { runBg3TestSessions } = await import("../src/session-runner.js");
    expect(await runBg3TestSessions(["--scenarios-file", "ids.txt"], fake.platform, sessionCatalog, undefined, {
      readTextFile: async (filePath) => {
        expect(filePath).toBe("ids.txt");
        return file;
      },
    })).toBe(0);
    expect(fake.commands).toHaveLength(2);
  });

  it.each([
    [["--scenarios", "core.runtime-smoke", "--save", FIXTURE_SAVE_ID], "invalid-arguments"],
    [["--scenarios", "core.runtime-smoke", "--scenarios-file", "ids.txt"], "invalid-arguments"],
    [["--scenarios", "core.runtime-smoke", "--scenarios", "core.runtime-smoke"], "invalid-arguments"],
    [["--scenarios", "core.runtime-smoke,missing.scenario"], "unknown-scenario"],
    [["--scenarios", ","], "invalid-arguments"],
    [["--scenarios", "core.runtime-smoke", "--display", "native"], "invalid-display"],
    [["--scenarios", "example.pointer-preview", "--display", "headless"], "invalid-display"],
    [["--scenarios", "core.runtime-smoke", "--max-session-runs", "0"], "invalid-arguments"],
    [["--scenarios", "core.runtime-smoke", "--max-session-runs", "257"], "invalid-arguments"],
    [["--scenarios", "core.runtime-smoke", "--continueGame"], "invalid-arguments"],
  ])("rejects %j before touching the platform", async (arguments_, code) => {
    const output: string[] = [];
    const unexpected = async (): Promise<never> => { throw new Error("Unexpected platform mutation"); };
    const platform: Bg3TestPlatform = {
      now: () => { throw new Error("Unexpected clock access"); },
      runId: () => { throw new Error("Unexpected run creation"); },
      armRun: unexpected, archiveRunArtifacts: unexpected, cleanupRun: unexpected,
      launchGame: unexpected, readResult: unexpected, terminateGame: unexpected,
      waitForModLoad: unexpected, waitForSaveLoaded: unexpected, writeCommand: unexpected,
      releaseSessionRun: unexpected, armSessionRun: unexpected, waitForSessionReload: unexpected,
      writeOutput: (line) => output.push(line),
    };
    expect(await runBg3Test(arguments_, platform, sessionCatalog)).toBe(2);
    expect(output).toHaveLength(1);
    expect(output[0]?.startsWith(`ERROR ${code}:`)).toBe(true);
  });

  it("does not launch when the batch is already interrupted", async () => {
    const controller = new AbortController();
    controller.abort("SIGTERM");
    const fake = fakePlatform();
    expect(await run(["--scenarios", "core.runtime-smoke"], fake, controller.signal)).toBe(130);
    expect(fake.calls).toEqual([]);
  });

  it("keeps the single-scenario path unchanged", async () => {
    const fake = fakePlatform();
    expect(await runBg3Test(["--scenario", "core.runtime-smoke"], fake.platform, testCatalog)).toBe(0);
    expect(fake.arms[0]?.session).toBeUndefined();
    expect(fake.calls).not.toContain("release:run-1");
    expect(fake.output.some((line) => line.startsWith("SESSION"))).toBe(false);
  });

  it("treats an interruption thrown by the platform as a stop", async () => {
    const fake = fakePlatform({ reloadThrows: { 2: new Bg3TestInterruptedError("BG3 test interrupted by SIGINT") } });
    expect(await run(["--scenarios", "core.runtime-smoke,core.runtime-smoke,core.runtime-smoke"], fake)).toBe(130);
    expect(fake.records[0]?.runs.map((entry) => entry.status)).toEqual(["passed", "not-run", "not-run"]);
  });
});

describe("bg3:test --continue-after-fail and --relaunch-after-crash", () => {
  const four = ["--scenarios", "core.runtime-smoke,example.runtime-mechanic,core.runtime-smoke,core.runtime-smoke"];

  it("reloads the fixture after a clean failure and keeps the session going", async () => {
    const fake = fakePlatform({ outcomes: { 2: "failed" } });
    expect(await run([...four, "--continue-after-fail"], fake)).toBe(1);
    expect(fake.calls.filter((call) => call.startsWith("launch:"))).toHaveLength(1);
    expect(fake.calls).toContain("release:run-2");
    expect(fake.sessionArms.map((arm) => arm.session?.previousRunId)).toEqual(["run-1", "run-2", "run-3"]);
    expect(fake.output).toContain(
      "CONTINUE example.runtime-mechanic: failed ended cleanly; the next position reloads the fixture",
    );
    expect(fake.records[0]?.runs.map((entry) => entry.status)).toEqual(["passed", "failed", "passed", "passed"]);
    expect(fake.records[0]?.endReason).toBe("completed");
    expect(fake.output.at(-1)).toBe("SUMMARY passed=3 failed=1 error=0 not-run=0");
  });

  it("continues after a scenario error such as a timeout", async () => {
    const fake = fakePlatform({ outcomes: { 1: "error", 3: "error" }, errorCodes: { 3: "dead-aim-probe-missing" } });
    expect(await run([...four, "--continue-after-fail"], fake)).toBe(1);
    expect(fake.records[0]?.runs.map((entry) => entry.status)).toEqual(["error", "passed", "error", "passed"]);
  });

  it.each(["scenario-cleanup-error", "scenario-cleanup-barrier-error", "session-state-lost", "autosave-guard-lost", "test-save-request-failed"])(
    "ends the session after the harness error %s",
    async (code) => {
      const fake = fakePlatform({ outcomes: { 2: "error" }, errorCodes: { 2: code } });
      expect(await run([...four, "--continue-after-fail"], fake)).toBe(1);
      expect(fake.calls).not.toContain("release:run-2");
      expect(fake.records[0]?.runs.map((entry) => entry.status)).toEqual(["passed", "error", "not-run", "not-run"]);
      expect(fake.records[0]?.endReason).toBe(`scenario-error:${code}`);
    },
  );

  it("still ends the session and the batch after a crash without --relaunch-after-crash", async () => {
    const fake = fakePlatform({ readResultThrows: { 2: new Error("BG3 exited before the Server result was available") } });
    expect(await run([...four, "--continue-after-fail"], fake)).toBe(1);
    expect(fake.records[0]?.runs.map((entry) => entry.status)).toEqual(["passed", "error", "not-run", "not-run"]);
    expect(fake.calls.filter((call) => call.startsWith("launch:"))).toHaveLength(1);
  });

  it("relaunches for the scenarios a crash left unrun", async () => {
    const fake = fakePlatform({ readResultThrows: { 2: new Error("BG3 exited before the Server result was available") } });
    expect(await run([...four, "--relaunch-after-crash"], fake)).toBe(1);
    expect(fake.calls.filter((call) => call.startsWith("launch:"))).toEqual([
      `launch:run-1:${FIXTURE_SAVE_ID}:runtime:headless`,
      `launch:run-3:${FIXTURE_SAVE_ID}:runtime:headless`,
    ]);
    expect(fake.output).toContain("RELAUNCH 1/3: 2 scenarios after runtime");
    expect(fake.arms.map((arm) => arm.session?.position)).toEqual([1, 1]);
    expect(fake.records.map((record) => record.runs.map((entry) => entry.status))).toEqual([
      ["passed", "error", "not-run", "not-run"],
      ["passed", "passed"],
    ]);
    expect(fake.shared.lockAcquisitions).toBe(2);
    expect(fake.shared.steamCloudRestores).toBe(2);
    expect(fake.output.at(-1)).toBe("SUMMARY passed=3 failed=0 error=1 not-run=0");
  });

  it("runs a scenario whose reload failed again in the next launch", async () => {
    const fake = fakePlatform({ reloadThrows: { 2: new Bg3TestTimeoutError("Timed out waiting for the in-game reload") } });
    expect(await run(["--scenarios", "core.runtime-smoke,example.runtime-mechanic", "--relaunch-after-crash"], fake)).toBe(0);
    expect(fake.records.map((record) => record.runs.map((entry) => entry.status))).toEqual([
      ["passed", "not-run"],
      ["passed"],
    ]);
    expect(fake.records[1]?.runs[0]?.scenarioId).toBe("example.runtime-mechanic");
  });

  it("relaunches after a plain failure ended a session without --continue-after-fail", async () => {
    const fake = fakePlatform({ outcomes: { 1: "failed" } });
    expect(await run(["--scenarios", "core.runtime-smoke,core.runtime-smoke", "--relaunch-after-crash"], fake)).toBe(1);
    expect(fake.calls.filter((call) => call.startsWith("launch:"))).toHaveLength(2);
  });

  it("stops after three relaunches", async () => {
    const crash = new Error("BG3 exited before the Server result was available");
    const fake = fakePlatform({ readResultThrows: { 1: crash, 2: crash, 3: crash, 4: crash } });
    expect(await run(
      ["--scenarios", "core.runtime-smoke,core.runtime-smoke,core.runtime-smoke,core.runtime-smoke,core.runtime-smoke", "--relaunch-after-crash"],
      fake,
    )).toBe(1);
    expect(fake.calls.filter((call) => call.startsWith("launch:"))).toHaveLength(4);
    expect(fake.output).toContain("ERROR relaunch-limit: 3 relaunches used; 1 scenarios are not run");
    expect(fake.output.at(-1)).toBe("SUMMARY passed=0 failed=0 error=4 not-run=1");
  });

  it.each([
    ["another save was requested", new Bg3UnsafeStateError("BG3 requested unexpected save AnotherSave__AutoSave_0")],
    ["a save changed", new Bg3UnsafeStateError("1 .lsv identities changed between session runs")],
  ])("never relaunches or continues when %s", async (_label, error) => {
    const fake = fakePlatform({ armSessionThrows: { 2: error } });
    expect(await run([...four, "--continue-after-fail", "--relaunch-after-crash"], fake)).toBe(1);
    expect(fake.calls.filter((call) => call.startsWith("launch:"))).toHaveLength(1);
    expect(fake.output.some((line) => line.startsWith("ERROR unsafe-state:"))).toBe(true);
    expect(fake.output.filter((line) => line.startsWith("NOT-RUN"))).toHaveLength(3);
  });

  it("never relaunches after a finalization failure", async () => {
    const fake = fakePlatform({
      readResultThrows: { 2: new Error("BG3 exited before the Server result was available") },
      terminateThrowsOnCall: 1,
    });
    expect(await run([...four, "--relaunch-after-crash"], fake)).toBe(1);
    expect(fake.calls.filter((call) => call.startsWith("launch:"))).toHaveLength(1);
    expect(fake.output.some((line) => line.startsWith("ERROR session-finalization:"))).toBe(true);
  });

  it("never relaunches after an interruption", async () => {
    const fake = fakePlatform({ readResultThrows: { 2: new Bg3TestInterruptedError("BG3 test interrupted by SIGINT") } });
    expect(await run([...four, "--relaunch-after-crash", "--continue-after-fail"], fake)).toBe(130);
    expect(fake.calls.filter((call) => call.startsWith("launch:"))).toHaveLength(1);
  });

  it("moves on to later units after failures when asked to continue", async () => {
    const fake = fakePlatform({ outcomes: { 1: "failed" } });
    expect(await run(["--scenarios", "core.runtime-smoke,example.second-fixture", "--continue-after-fail"], fake)).toBe(1);
    expect(fake.calls.filter((call) => call.startsWith("launch:"))).toHaveLength(2);
    const stopping = fakePlatform({ outcomes: { 1: "failed" } });
    expect(await run(["--scenarios", "core.runtime-smoke,example.second-fixture"], stopping)).toBe(1);
    expect(stopping.calls.filter((call) => call.startsWith("launch:"))).toHaveLength(1);
  });

  it("decides from the result whether a session may continue", () => {
    expect(bg3ResultAllowsSessionToContinue({ status: "failed" })).toBe(true);
    expect(bg3ResultAllowsSessionToContinue({ status: "error", error: { code: "scenario-error" } })).toBe(true);
    expect(bg3ResultAllowsSessionToContinue({ status: "error", error: { code: "scenario-timeout" } })).toBe(true);
    expect(bg3ResultAllowsSessionToContinue({ status: "error", error: { code: "scenario-cleanup-error" } })).toBe(false);
    expect(bg3ResultAllowsSessionToContinue({ status: "error", error: { code: "test-save-start-timeout" } })).toBe(false);
    expect(bg3ResultAllowsSessionToContinue({ status: "error" })).toBe(false);
  });

  it("rejects a repeated switch before touching the platform", async () => {
    const fake = fakePlatform();
    expect(await run(["--scenarios", "core.runtime-smoke", "--continue-after-fail", "--continue-after-fail"], fake)).toBe(2);
    expect(fake.calls).toEqual([]);
  });
});
