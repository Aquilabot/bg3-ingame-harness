import { describe, expect, it } from "vitest";
import {
  Bg3TestInterruptedError,
  Bg3TestTimeoutError,
  Bg3UnsafeStateError,
  type Bg3SessionRecord,
  type Bg3TestPlatform,
} from "../src/platform.js";
import { Bg3TestProtocolError, type Bg3TestArm, type Bg3TestCommand } from "../src/protocol.js";
import { Bg3NativeCrashError } from "../src/crash-dump.js";
import { runBg3Test } from "../src/runner.js";
import { bg3ResultAllowsSessionToContinue, planBg3SessionUnits } from "../src/session-runner.js";
import { createBg3TestScenarioCatalog } from "../src/scenario-catalog.js";
import {
  campaignScenario,
  FIXTURE_LSV_SHA256,
  FIXTURE_SAVE_ID,
  exampleMod,
  harnessMod,
  introSkipMod,
  rulesMod,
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
    campaignScenario("example.background-discard"),
    campaignScenario("example.campaign-two"),
    campaignScenario("example.campaign-three"),
    campaignScenario("example.campaign-four"),
    campaignScenario("example.campaign-saving", { savePolicy: "create-test-fixture" }),
    campaignScenario("example.campaign-saving-two", { savePolicy: "create-test-fixture" }),
    campaignScenario("example.campaign-other-mods", { mods: { ordered: [rulesMod, harnessMod, introSkipMod, exampleMod], present: [] } }),
    campaignScenario("example.campaign-other-mods-two", { mods: { ordered: [rulesMod, harnessMod, introSkipMod, exampleMod], present: [] } }),
    campaignScenario("example.campaign-other-order", { mods: { ordered: [harnessMod, rulesMod, introSkipMod, exampleMod], present: [] } }),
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
  clientReadyThrows?: Record<number, Error>;
  /** This run reads back the result of another run. */
  staleResultOf?: Record<number, string>;
  abortDuringReload?: { run: number; controller: AbortController };
  /** The game refuses to go on in the loaded world for this run, and names what differs. */
  refuses?: Record<number, string>;
  /** What the game undid before it answered for this run. */
  restores?: Record<number, string>;
  reuseThrows?: Record<number, Error>;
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
      const thrown = options.clientReadyThrows?.[runNumber.get(runId) as number];
      if (thrown !== undefined) throw thrown;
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
        runId: options.staleResultOf?.[number] ?? runId,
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
    armSessionRun: async (arm, command, scenariosSinceLoad) => {
      calls.push(`arm-session:${arm.runId}${scenariosSinceLoad === undefined ? "" : `:after-${scenariosSinceLoad}`}`);
      if (scenariosSinceLoad !== undefined) expect(arm.session?.reuseWorld).toBe(true);
      // Only a campaign reads its command before it starts, so only a campaign brings it with the arm.
      expect(command?.runId).toBe(arm.mode === "character-creation" ? arm.runId : undefined);
      if (command !== undefined) commands.push(command);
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
      if (options.abortDuringReload !== undefined && options.abortDuringReload.run === runNumber.get(runId)) {
        options.abortDuringReload.controller.abort("SIGINT");
        throw new Bg3TestInterruptedError("BG3 test interrupted by SIGINT");
      }
      const thrown = options.reloadThrows?.[runNumber.get(runId) as number];
      if (thrown !== undefined) throw thrown;
    },
    waitForSessionReuse: async (runId) => {
      calls.push(`reuse:${runId}`);
      const number = runNumber.get(runId) as number;
      const thrown = options.reuseThrows?.[number];
      if (thrown !== undefined) throw thrown;
      const difference = options.refuses?.[number];
      const undone = options.restores?.[number];
      const restored = undone === undefined ? {} : { restored: undone };
      return difference === undefined ? { reused: true, ...restored } : { reused: false, difference, ...restored };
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

  it("asks for a fast intro only in the arm of a new campaign", async () => {
    const both = ["--scenarios", "example.background-discard,core.runtime-smoke,core.runtime-smoke"];
    const plain = fakePlatform();
    expect(await run(both, plain)).toBe(0);
    const fast = fakePlatform();
    expect(await run([...both, "--fast-intro"], fast)).toBe(0);
    expect(fast.calls).toEqual(plain.calls);
    expect(fast.output).toEqual(plain.output);
    expect(fast.commands).toEqual(plain.commands);
    expect(fast.sessionArms).toEqual(plain.sessionArms);
    expect(plain.arms.map((arm) => "fastIntro" in arm)).toEqual([false, false]);
    // The flag adds one key to the creation arm and changes no other byte.
    expect(fast.arms.map((arm) => JSON.stringify(arm))).toEqual([
      JSON.stringify(plain.arms[0]).replace(/}$/, ',"fastIntro":true}'),
      JSON.stringify(plain.arms[1]),
    ]);
  });

  it("takes --fast-intro in a single creation launch and refuses it for a loaded save", async () => {
    const single = async (...flags: string[]) => {
      const fake = fakePlatform();
      return { fake, code: await runBg3Test(["--scenario", ...flags], fake.platform, sessionCatalog) };
    };
    const creation = await single("example.background-discard", "--fast-intro");
    expect(creation.code).toBe(0);
    expect(creation.fake.arms[0]?.fastIntro).toBe(true);
    for (const flags of [
      ["core.runtime-smoke", "--fast-intro"],
      ["example.background-discard", "--fast-intro", "--fast-intro"],
      ["example.background-discard", "--fast-intro=yes"],
    ]) {
      const refused = await single(...flags);
      expect(refused.code).toBe(2);
      expect(refused.fake.calls).toEqual([]);
      expect(refused.fake.output[0]).toMatch(/^ERROR invalid-arguments: /);
    }
  });

  it("probes the menu return after the result of a discarded campaign and reports each stage", async () => {
    const probe = async (failure?: Error) => {
      const fake = fakePlatform();
      const probes: string[] = [];
      fake.platform.probeMenuReturn = async (runId, scenarioId, timeoutMs, onStage) => {
        probes.push(`${runId} ${scenarioId} ${timeoutMs}`);
        expect(fake.calls.some((call) => call.startsWith("terminate"))).toBe(false);
        onStage({ stage: "confirming", observedAtEpochMs: 1, details: { inputs: 1 } });
        if (failure !== undefined) throw failure;
        onStage({ stage: "menu", observedAtEpochMs: 2, details: {} });
        onStage({ stage: "creation", observedAtEpochMs: 3, details: {} });
      };
      const code = await runBg3Test(
        ["--scenario", "example.background-discard", "--probe-menu-return"], fake.platform, sessionCatalog,
      );
      return { fake, probes, code };
    };
    const passed = await probe();
    expect(passed.code).toBe(0);
    expect(passed.fake.arms[0]?.menuReturnProbe).toBe(true);
    expect(passed.probes).toEqual(["run-1 example.background-discard 180000"]);
    expect(passed.fake.output.filter((line) => line.includes("menu-return")).map((line) => line.replace(/\d+ ms/, "N ms")))
      .toEqual(['PASS menu-return-confirming: N ms {"inputs":1}', "PASS menu-return-menu: N ms {}", "PASS menu-return-creation: N ms {}"]);

    for (const failure of [new Bg3TestTimeoutError("no menu"), new Bg3TestProtocolError("no accept")]) {
      const failed = await probe(failure);
      expect(failed.code).toBe(1);
      expect(failed.fake.output).toContain("PASS example.background-discard");
      expect(failed.fake.output).toContain(`FAIL menu-return: ${failure.message}`);
      // The probe never skips the normal close and cleanup.
      expect(failed.fake.calls).toEqual(passed.fake.calls);
    }
  });

  it("refuses --probe-menu-return for any run that is not one discarded campaign", async () => {
    for (const arguments_ of [
      ["--scenario", "core.runtime-smoke", "--probe-menu-return"],
      ["--scenario", "example.background-discard", "--probe-menu-return", "--probe-menu-return"],
      ["--scenario", "example.background-discard", "--probe-menu-return=1"],
      ["--scenarios", "example.background-discard", "--probe-menu-return"],
    ]) {
      const fake = fakePlatform();
      expect(await runBg3Test(arguments_, fake.platform, sessionCatalog)).toBe(2);
      expect(fake.calls).toEqual([]);
      expect(fake.output[0]).toMatch(/^ERROR invalid-arguments: /);
    }
    const plain = fakePlatform();
    expect(await runBg3Test(["--scenario", "example.background-discard"], plain.platform, sessionCatalog)).toBe(0);
    expect("menuReturnProbe" in plain.arms[0]!).toBe(false);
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
    const fake = fakePlatform({ outcomes: { 1: "error", 3: "error" }, errorCodes: { 3: "example-probe-missing" } });
    expect(await run([...four, "--continue-after-fail"], fake)).toBe(1);
    expect(fake.records[0]?.runs.map((entry) => entry.status)).toEqual(["error", "passed", "error", "passed"]);
  });

  it.each(["session-state-lost", "autosave-guard-lost", "test-save-request-failed"])(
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

  it("keeps going when every launch gives a verdict before it dies", async () => {
    const crash = new Error("BG3 exited before the Server result was available");
    const fake = fakePlatform({ readResultThrows: { 2: crash, 4: crash, 6: crash, 8: crash, 10: crash } });
    expect(await run(
      ["--scenarios", Array.from({ length: 11 }, () => "core.runtime-smoke").join(","), "--relaunch-after-crash"], fake,
    )).toBe(1);
    expect(fake.output).toContain("RELAUNCH 1/3: 1 scenarios after runtime");
    expect(fake.output.at(-1)).toBe("SUMMARY passed=6 failed=0 error=5 not-run=0");
  });

  it("stops after three relaunches without a verdict", async () => {
    const crash = new Error("BG3 exited before the Server result was available");
    const fake = fakePlatform({ readResultThrows: { 1: crash, 2: crash, 3: crash, 4: crash } });
    expect(await run(
      ["--scenarios", "core.runtime-smoke,core.runtime-smoke,core.runtime-smoke,core.runtime-smoke,core.runtime-smoke", "--relaunch-after-crash"],
      fake,
    )).toBe(1);
    expect(fake.calls.filter((call) => call.startsWith("launch:"))).toHaveLength(4);
    expect(fake.output).toContain("ERROR relaunch-limit: 3 relaunches in a row without a verdict; 1 scenarios are not run");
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

  const singles = ["--scenarios", `example.background-discard,example.pointer-preview,core.runtime-smoke`];
  const exited = () => new Error("BG3 exited before the Server result was available");

  // One exit in a single launch must not leave the rest of a batch unrun.
  it("goes on with the next units after BG3 exits in a single launch", async () => {
    const fake = fakePlatform({ readResultThrows: { 1: exited() } });
    expect(await run([...singles, "--continue-after-fail", "--relaunch-after-crash"], fake)).toBe(1);
    expect(fake.calls.filter((call) => call.startsWith("launch:"))).toHaveLength(3);
    expect(fake.output.at(-1)).toBe("SUMMARY passed=2 failed=0 error=1 not-run=0");
    expect(fake.shared).toMatchObject({ lockAcquisitions: 3, steamCloudRestores: 3, liveGame: false });
  });

  it("still ends the batch after a single launch dies without --relaunch-after-crash", async () => {
    const fake = fakePlatform({ readResultThrows: { 1: exited() } });
    expect(await run([...singles, "--continue-after-fail"], fake)).toBe(1);
    expect(fake.output.at(-1)).toBe("SUMMARY passed=0 failed=0 error=1 not-run=2");
  });

  it("ends the batch when a single launch died and could not be closed", async () => {
    const fake = fakePlatform({ readResultThrows: { 1: exited() }, terminateThrows: true });
    expect(await run([...singles, "--continue-after-fail", "--relaunch-after-crash"], fake)).toBe(1);
    expect(fake.output.at(-1)).toBe("SUMMARY passed=0 failed=0 error=1 not-run=2");
  });

  it("ends the batch after three single launches in a row died", async () => {
    const creation = "example.background-discard";
    const fake = fakePlatform({ readResultThrows: { 1: exited(), 2: exited(), 3: exited() } });
    expect(await run([
      "--scenarios", [creation, creation, creation, creation].join(","), "--continue-after-fail", "--relaunch-after-crash",
    ], fake)).toBe(1);
    expect(fake.output).toContain("ERROR relaunch-limit: 3 single launches in a row died");
    expect(fake.output.at(-1)).toBe("SUMMARY passed=0 failed=0 error=3 not-run=1");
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
    expect(bg3ResultAllowsSessionToContinue({ status: "error", error: { code: "scenario-cleanup-error" } })).toBe(true);
    expect(bg3ResultAllowsSessionToContinue({ status: "error", error: { code: "scenario-cleanup-barrier-error" } })).toBe(true);
    expect(bg3ResultAllowsSessionToContinue({ status: "error", error: { code: "session-state-lost" } })).toBe(false);
    expect(bg3ResultAllowsSessionToContinue({ status: "error", error: { code: "test-save-start-timeout" } })).toBe(false);
    expect(bg3ResultAllowsSessionToContinue({ status: "error" })).toBe(false);
  });

  it("rejects a repeated switch before touching the platform", async () => {
    const fake = fakePlatform();
    expect(await run(["--scenarios", "core.runtime-smoke", "--continue-after-fail", "--continue-after-fail"], fake)).toBe(2);
    expect(fake.calls).toEqual([]);
  });

  // Measured launches took up to 154 seconds, more than the whole budget of many scenarios.
  it("gives the time of the launch to the run that starts BG3 and to no other", async () => {
    const fake = fakePlatform();
    expect(await run(["--scenarios", "core.runtime-smoke,example.runtime-mechanic"], fake)).toBe(0);
    expect(fake.arms.map((arm) => arm.timeoutMs)).toEqual([360_000 + 180_000]);
    expect(fake.sessionArms.map((arm) => arm.timeoutMs)).toEqual([360_000]);
  });

  it("leaves the budget of a creation scenario as it is, because it counts its launch", async () => {
    const fake = fakePlatform();
    await run(["--scenarios", "example.background-discard"], fake);
    expect(fake.arms.map((arm) => arm.timeoutMs)).toEqual([600_000]);
  });
});

describe("bg3:test --campaign-sessions", () => {
  const ids = ["example.background-discard", "example.campaign-two", "example.campaign-three"];
  const three = ["--scenarios", ids.join(","), "--campaign-sessions"];
  const launches = (fake: ReturnType<typeof fakePlatform>) => fake.calls.filter((call) => call.startsWith("launch:"));

  it("plays three campaigns in one BG3 and returns to the menu before each later one", async () => {
    const fake = fakePlatform();
    expect(await run([...three, "--fast-intro"], fake)).toBe(0);
    expect(fake.calls).toEqual([
      "cleanup:run-1",
      "arm:run-1",
      // The main menu reads the command, so every campaign has it before its menu exists.
      "command:run-1",
      "launch:run-1:new:character-creation:headless",
      "mods:run-1",
      "client-ready:run-1",
      "result:run-1",
      "release:run-1",
      "arm-session:run-2",
      "reload:run-2",
      "mods:run-2",
      "client-ready:run-2",
      "result:run-2",
      "release:run-2",
      "arm-session:run-3",
      "reload:run-3",
      "mods:run-3",
      "client-ready:run-3",
      "result:run-3",
      "terminate",
      "archive:run-3",
      "cleanup:run-3",
    ]);
    const arms = [...fake.arms, ...fake.sessionArms];
    expect(arms.map((arm) => [arm.runId, arm.scenarioId, arm.session])).toEqual([
      ["run-1", ids[0], { sessionId: "session-run-1", position: 1, launchRunId: "run-1" }],
      ["run-2", ids[1], { sessionId: "session-run-1", position: 2, launchRunId: "run-1", previousRunId: "run-1" }],
      ["run-3", ids[2], { sessionId: "session-run-1", position: 3, launchRunId: "run-1", previousRunId: "run-2" }],
    ]);
    for (const [index, arm] of arms.entries()) {
      expect(arm).toMatchObject({
        mode: "character-creation", savePolicy: "discard-campaign", saveId: "__new_campaign__", fastIntro: true,
        // Each clock starts with its own position and not with the launch.
        timeoutMs: 600_000, expiresAtEpochMs: arm.createdAtEpochMs + 600_000,
      });
      if (index > 0) expect(arm.createdAtEpochMs).toBeGreaterThan(arms[index - 1]!.createdAtEpochMs);
      expect(fake.commands[index]).toMatchObject({
        runId: arm.runId, scenarioId: arm.scenarioId, expiresAtEpochMs: arm.expiresAtEpochMs,
      });
      const command = fake.commands[index]!;
      expect(command.timeoutMs).toBe(command.expiresAtEpochMs - command.createdAtEpochMs);
    }
    expect(fake.output.filter((line) => /^(PLAN|SESSION|PASS (example|menu)|SUMMARY)/.test(line)).map((line) => line.replace(/\d+ ms$/, "N ms")))
      .toEqual([
        "PLAN 3 scenarios in 1 launches",
        `SESSION session-run-1 1/3 ${ids[0]} run-1`,
        `PASS ${ids[0]}`,
        `SESSION session-run-1 2/3 ${ids[1]} run-2`,
        "PASS menu-returned: the same BG3 reached the main menu for position 2 in N ms",
        `PASS ${ids[1]}`,
        `SESSION session-run-1 3/3 ${ids[2]} run-3`,
        "PASS menu-returned: the same BG3 reached the main menu for position 3 in N ms",
        `PASS ${ids[2]}`,
        "SESSION-END session-run-1: completed",
        "SUMMARY passed=3 failed=0 error=0 not-run=0",
      ]);
    expect(fake.records).toHaveLength(1);
    expect(fake.records[0]).toMatchObject({ saveId: "__new_campaign__", endReason: "completed" });
    expect(fake.records[0]).not.toHaveProperty("fixtureId");
    expect(fake.shared).toMatchObject({ lockAcquisitions: 1, steamCloudPreparations: 1, steamCloudRestores: 1, liveGame: false });
  });

  it("changes nothing without the flag", async () => {
    const fake = fakePlatform();
    expect(await run(["--scenarios", ids.join(",")], fake)).toBe(0);
    expect(launches(fake)).toHaveLength(3);
    expect(fake.sessionArms).toEqual([]);
    expect(fake.arms.some((arm) => arm.session !== undefined)).toBe(false);
  });

  it("keeps saving, other mods and runtime scenarios out of a campaign session", () => {
    const get = (id: string) => sessionCatalog.get(id)!;
    const scenarios = [
      ids[0]!, "example.campaign-saving", "core.runtime-smoke", "example.campaign-saving-two", ids[1]!,
      "example.campaign-other-mods", "example.campaign-saving-two", ids[2]!, "example.runtime-mechanic", "example.campaign-four",
    ].map(get);
    const plan = (max: number) => planBg3SessionUnits(scenarios, max, true).map((unit) => unit.kind === "single"
      ? `single:${unit.entry.scenario.id}`
      : `${unit.start.kind}:${unit.entries.map((entry) => entry.scenario.id).join("+")}`);
    expect(plan(3)).toEqual([
      `new-campaign:${ids.join("+")}`,
      "single:example.campaign-saving",
      "fixture:core.runtime-smoke+example.runtime-mechanic",
      "single:example.campaign-saving-two",
      "new-campaign:example.campaign-other-mods",
      "single:example.campaign-saving-two",
      "new-campaign:example.campaign-four",
    ]);
  });

  it("lets the campaigns of each list of mods share a launch with each other only", () => {
    const scenarios = [
      "example.campaign-other-mods", ids[0]!, "example.campaign-other-order", "example.campaign-other-mods-two", ids[1]!,
    ].map((id) => sessionCatalog.get(id)!);
    const units = planBg3SessionUnits(scenarios, 20, true);
    expect(units.map((unit) => unit.kind === "session" ? unit.entries.map((entry) => entry.scenario.id) : unit.kind)).toEqual([
      ["example.campaign-other-mods", "example.campaign-other-mods-two"],
      [ids[0], ids[1]],
      ["example.campaign-other-order"],
    ]);
  });

  it("starts another campaign after one that failed cleanly", async () => {
    const fake = fakePlatform({ outcomes: { 1: "failed", 2: "error" } });
    expect(await run([...three, "--continue-after-fail"], fake)).toBe(1);
    expect(launches(fake)).toHaveLength(1);
    expect(fake.output).toContain(`CONTINUE ${ids[0]}: failed ended cleanly; the next position starts another campaign`);
    expect(fake.output.at(-1)).toBe("SUMMARY passed=1 failed=1 error=1 not-run=0");
  });

  // Every way the return can fail: the owned process is closed once and the rest starts again, each scenario once.
  it.each([
    ["the return times out", new Bg3TestTimeoutError("Timed out waiting for the main menu"), "timeout"],
    ["another dialog opens", new Error("In-game menu return failed for run-2: message-box-unexpected"), "runtime"],
    ["BG3 exits", new Error("BG3 exited during the return to the main menu"), "runtime"],
    ["an answer is malformed", new Bg3TestProtocolError("Session reload acknowledgement does not match"), "invalid-protocol"],
    ["the autosave guard is lost", new Error("In-game menu return failed for run-2: autosave-guard-lost"), "runtime"],
  ])("relaunches for the rest when %s", async (_label, error, endReason) => {
    const fake = fakePlatform({ reloadThrows: { 2: error } });
    expect(await run([...three, "--relaunch-after-crash"], fake)).toBe(0);
    expect(fake.calls.slice(fake.calls.indexOf("reload:run-2") + 1, fake.calls.indexOf("arm:run-3"))).toEqual([
      "terminate", "archive:run-2", "cleanup:run-2", "cleanup:run-3",
    ]);
    expect(launches(fake)).toEqual([
      "launch:run-1:new:character-creation:headless", "launch:run-3:new:character-creation:headless",
    ]);
    expect(fake.output).toContain(`RELAUNCH 1/3: 2 scenarios after ${endReason}`);
    expect(fake.records.map((record) => record.runs.map((entry) => [entry.scenarioId, entry.status]))).toEqual([
      [[ids[0], "passed"], [ids[1], "not-run"], [ids[2], "not-run"]],
      [[ids[1], "passed"], [ids[2], "passed"]],
    ]);
    expect(fake.output.filter((line) => /^PASS example\./.test(line))).toEqual(ids.map((id) => `PASS ${id}`));
    expect(fake.output.at(-1)).toBe("SUMMARY passed=3 failed=0 error=0 not-run=0");
    expect(fake.shared).toMatchObject({ lockAcquisitions: 2, steamCloudRestores: 2, liveGame: false });

    const plain = fakePlatform({ reloadThrows: { 2: error } });
    expect(await run(three, plain)).toBe(1);
    expect(launches(plain)).toHaveLength(1);
    expect(plain.output.filter((line) => line.startsWith("NOT-RUN "))).toEqual([
      `NOT-RUN ${ids[1]}: an earlier run ended the batch`, `NOT-RUN ${ids[2]}: an earlier run ended the batch`,
    ]);
    expect(plain.output.at(-1)).toBe("SUMMARY passed=1 failed=0 error=0 not-run=2");
  });

  it("gives a campaign that never answered from the menu its turn again and counts one that did", async () => {
    const early = fakePlatform({ clientReadyThrows: { 2: new Bg3TestTimeoutError("no client") } });
    expect(await run([...three, "--relaunch-after-crash"], early)).toBe(0);
    expect(early.output.at(-1)).toBe("SUMMARY passed=3 failed=0 error=0 not-run=0");
    expect(early.output).toContain("RELAUNCH 1/3: 2 scenarios after campaign-client-not-ready");
    const late = fakePlatform({ readResultThrows: { 2: new Error("BG3 exited before the Server result was available") } });
    expect(await run([...three, "--relaunch-after-crash"], late)).toBe(1);
    expect(late.records.map((record) => record.runs.map((entry) => entry.status))).toEqual([
      ["passed", "error", "not-run"], ["passed"],
    ]);
    expect(late.output.at(-1)).toBe("SUMMARY passed=2 failed=0 error=1 not-run=0");
  });

  // A campaign that never started has not judged its scenario.
  const NEVER_STARTED = ["campaign-start-message-box", "campaign-start-stalled", "movie-skip-timeout", "ui-defer-stalled"];
  const verdicts = (fake: ReturnType<typeof fakePlatform>) =>
    fake.output.filter((line) => /^(PASS|FAIL|WORLD) example\./.test(line)).map((line) => line.split(":")[0]);

  it.each(NEVER_STARTED)("relaunches BG3 and repeats a scenario whose campaign ended with %s", async (code) => {
    const fake = fakePlatform({ outcomes: { 2: "error" }, errorCodes: { 2: code } });
    expect(await run([...three, "--continue-after-fail", "--relaunch-after-crash"], fake)).toBe(0);
    expect(launches(fake)).toHaveLength(2);
    expect(fake.calls.slice(fake.calls.indexOf("result:run-2") + 1, fake.calls.indexOf("arm:run-3"))).toEqual([
      "terminate", "archive:run-2", "cleanup:run-2", "cleanup:run-3",
    ]);
    expect(fake.output).toContain(
      `RETRY ${ids[1]}: its campaign never started (${code}); the scenario was not judged and may go once more in another launch`,
    );
    expect(fake.output).toContain(`RELAUNCH 1/3: 2 scenarios after ${code}`);
    expect(verdicts(fake)).toEqual(ids.flatMap((id) => [`WORLD ${id}`, `PASS ${id}`]));
    expect(fake.records.map((record) => record.runs.map((entry) => [entry.scenarioId, entry.status, entry.retried ?? false]))).toEqual([
      [[ids[0], "passed", false], [ids[1], "error", true], [ids[1], "not-run", false], [ids[2], "not-run", false]],
      [[ids[1], "passed", false], [ids[2], "passed", false]],
    ]);
    expect(fake.output.at(-1)).toBe("SUMMARY passed=3 failed=0 error=0 not-run=0");
  });

  it("counts a second campaign that never started as an error of the run and goes on with the list", async () => {
    const box = "campaign-start-message-box";
    const mixed = fakePlatform({
      outcomes: { 2: "error" }, errorCodes: { 2: box }, clientReadyThrows: { 3: new Bg3TestTimeoutError("no client") },
    });
    const repeated = fakePlatform({ outcomes: { 2: "error", 3: "error" }, errorCodes: { 2: box, 3: box } });
    for (const [fake, code] of [[repeated, box], [mixed, "campaign-client-not-ready"]] as const) {
      expect(await run([...three, "--continue-after-fail", "--relaunch-after-crash"], fake)).toBe(1);
      expect(launches(fake)).toHaveLength(3);
      expect(verdicts(fake)).toEqual([ids[0], ids[2]].flatMap((id) => [`WORLD ${id}`, `PASS ${id}`]));
      expect(fake.output).toContain(`ERROR ${code}: the campaign of ${ids[1]} did not start in 2 launches; the scenario was not judged`);
      expect(fake.output.at(-1)).toBe("SUMMARY passed=2 failed=0 error=1 not-run=0");
      expect(fake.shared).toMatchObject({ lockAcquisitions: 3, steamCloudRestores: 3, liveGame: false });
    }
  });

  it("goes to the next unit when the last campaign of a session never starts", async () => {
    const code = "campaign-start-stalled";
    const fake = fakePlatform({ outcomes: { 1: "error", 2: "error" }, errorCodes: { 1: code, 2: code } });
    expect(await run([
      "--scenarios", `${ids[0]},core.runtime-smoke`, "--campaign-sessions", "--relaunch-after-crash",
    ], fake)).toBe(1);
    expect(fake.output).toContain("PASS core.runtime-smoke");
    expect(fake.output.at(-1)).toBe("SUMMARY passed=1 failed=0 error=1 not-run=0");
  });

  it("keeps the relaunch budget when no campaign starts", async () => {
    const outcomes = Object.fromEntries(Array.from({ length: 9 }, (_, index) => [index + 1, "error" as const]));
    const errorCodes = Object.fromEntries(Array.from({ length: 9 }, (_, index) => [index + 1, "campaign-start-stalled"]));
    const fake = fakePlatform({ outcomes, errorCodes });
    expect(await run([...three, "--relaunch-after-crash"], fake)).toBe(1);
    expect(launches(fake)).toHaveLength(4);
    expect(fake.output.some((line) => line.startsWith("ERROR relaunch-limit: 3 relaunches in a row without a verdict"))).toBe(true);
    expect(fake.output.at(-1)).toBe("SUMMARY passed=0 failed=0 error=2 not-run=1");
  });

  const crash = (levelMapRace: boolean) => new Bg3NativeCrashError(
    "BG3 exited before the Server result was available", { dump: "CrashDump - a.dmp", levelMapRace },
  );

  it("repeats a campaign that BG3 closed in its own race and keeps any other crash as an error", async () => {
    const code = "campaign-level-map-race";
    const race = fakePlatform({ readResultThrows: { 2: crash(true) } });
    expect(await run([...three, "--continue-after-fail", "--relaunch-after-crash"], race)).toBe(0);
    expect(race.output).toContain(`ERROR ${code}: BG3 exited before the Server result was available: CrashDump - a.dmp`);
    expect(race.output).toContain(`RELAUNCH 1/3: 2 scenarios after ${code}`);
    expect(race.records.map((record) => record.runs.map((entry) => [entry.scenarioId, entry.status, entry.retried ?? false]))).toEqual([
      [[ids[0], "passed", false], [ids[1], "error", true], [ids[1], "not-run", false], [ids[2], "not-run", false]],
      [[ids[1], "passed", false], [ids[2], "passed", false]],
    ]);
    expect(race.output.at(-1)).toBe("SUMMARY passed=3 failed=0 error=0 not-run=0");

    const twice = fakePlatform({ readResultThrows: { 2: crash(true), 3: crash(true) } });
    expect(await run([...three, "--relaunch-after-crash"], twice)).toBe(1);
    expect(twice.output).toContain(`ERROR ${code}: the campaign of ${ids[1]} did not start in 2 launches; the scenario was not judged`);
    expect(twice.output.at(-1)).toBe("SUMMARY passed=2 failed=0 error=1 not-run=0");

    const other = fakePlatform({ readResultThrows: { 2: crash(false) } });
    expect(await run([...three, "--relaunch-after-crash"], other)).toBe(1);
    expect(other.output.some((line) => line.startsWith("RETRY "))).toBe(false);
    expect(other.output.at(-1)).toBe("SUMMARY passed=2 failed=0 error=1 not-run=0");

    const fixture = fakePlatform({ readResultThrows: { 1: crash(true) } });
    expect(await run(["--scenarios", "core.runtime-smoke", "--relaunch-after-crash"], fixture)).toBe(1);
    expect(fixture.output.some((line) => line.startsWith("RETRY "))).toBe(false);
  });

  it("repeats once a single campaign that BG3 closed in its own race", async () => {
    const single = "example.campaign-saving";
    const fake = fakePlatform({ readResultThrows: { 1: crash(true) } });
    await run(["--scenarios", single, "--relaunch-after-crash"], fake);
    expect(fake.output.filter((line) => line === `SINGLE ${single}`)).toHaveLength(2);
    expect(fake.output.some((line) => line.startsWith(`NOT-STARTED ${single}: campaign-level-map-race`))).toBe(true);
    expect(fake.calls).toContain("archive:run-1");
  });

  it("reports a campaign that never started as not run without --relaunch-after-crash", async () => {
    const fake = fakePlatform({ outcomes: { 2: "error" }, errorCodes: { 2: "campaign-start-message-box" } });
    expect(await run([...three, "--continue-after-fail"], fake)).toBe(1);
    expect(launches(fake)).toHaveLength(1);
    expect(verdicts(fake)).toEqual([`WORLD ${ids[0]}`, `PASS ${ids[0]}`]);
    expect(fake.output.at(-1)).toBe("SUMMARY passed=1 failed=0 error=0 not-run=2");
  });

  it("keeps the verdict of a scenario that failed after its campaign started", async () => {
    for (const code of ["character-creation-timeout", "class-not-found"]) {
      const fake = fakePlatform({ outcomes: { 2: "error" }, errorCodes: { 2: code } });
      expect(await run([...three, "--continue-after-fail", "--relaunch-after-crash"], fake)).toBe(1);
      expect(fake.output).toContain(`FAIL ${ids[1]}`);
      expect(fake.output.some((line) => line.startsWith("RETRY "))).toBe(false);
      expect(fake.output.at(-1)).toBe("SUMMARY passed=2 failed=0 error=1 not-run=0");
    }
  });

  it("repeats once a single launch whose campaign never started", async () => {
    const single = "example.campaign-saving";
    const list = ["--scenarios", `${single},core.runtime-smoke`, "--relaunch-after-crash"];
    const code = "campaign-start-message-box";
    const again = fakePlatform({ clientReadyThrows: { 1: new Bg3TestTimeoutError("no client") } });
    await run(list, again);
    expect(again.output.filter((line) => line === `SINGLE ${single}`)).toHaveLength(2);
    expect(again.output.some((line) => line.startsWith(`FAIL ${single}`))).toBe(false);

    const twice = fakePlatform({ outcomes: { 1: "error", 2: "error" }, errorCodes: { 1: code, 2: code } });
    expect(await run(list, twice)).toBe(1);
    expect(twice.output).toContain(`NOT-STARTED ${single}: ${code}; the scenario was not judged`);
    expect(twice.output.some((line) => line.startsWith(`FAIL ${single}`))).toBe(false);
    expect(twice.output).toContain("PASS core.runtime-smoke");
    expect(twice.output.at(-1)).toBe("SUMMARY passed=1 failed=0 error=1 not-run=0");

    const plain = fakePlatform({ outcomes: { 1: "error" }, errorCodes: { 1: code } });
    expect(await run(list.slice(0, 2), plain)).toBe(1);
    expect(launches(plain)).toHaveLength(1);
    expect(plain.output.at(-1)).toBe("SUMMARY passed=0 failed=0 error=0 not-run=2");
  });

  it("never waits longer for the client of the main menu than a healthy start needs", async () => {
    const fake = fakePlatform();
    const waits: number[] = [];
    fake.platform.waitForClientReady = async (_runId, _scenarioId, timeoutMs) => { waits.push(timeoutMs); };
    expect(await run([...three.slice(0, 1), `${ids[0]},${ids[1]},example.campaign-saving-two`, "--campaign-sessions"], fake)).toBe(0);
    expect(waits).toEqual([90_000, 90_000, 90_000]);
  });

  it("never takes the result of the previous position for the next one", async () => {
    const fake = fakePlatform({ staleResultOf: { 2: "run-1" } });
    expect(await run([...three, "--continue-after-fail", "--relaunch-after-crash"], fake)).toBe(1);
    expect(fake.output.some((line) => line.startsWith("ERROR invalid-result:"))).toBe(true);
    expect(fake.output.filter((line) => line === `PASS ${ids[1]}`)).toEqual([]);
    expect(launches(fake)).toHaveLength(2);
    expect(fake.output.at(-1)).toBe("SUMMARY passed=2 failed=0 error=1 not-run=0");
  });

  it.each([
    ["a save appeared", { armSessionThrows: { 2: new Bg3UnsafeStateError("1 .lsv identities changed between session runs") } }],
    ["a save was loaded", { reloadThrows: { 2: new Bg3UnsafeStateError("BG3 requested unexpected save ProtectedSave__AutoSave_0") } }],
  ])("stops the whole batch when %s", async (_label, options) => {
    const fake = fakePlatform(options);
    expect(await run([...three, "--continue-after-fail", "--relaunch-after-crash"], fake)).toBe(1);
    expect(launches(fake)).toHaveLength(1);
    expect(fake.calls.filter((call) => call === "terminate")).toHaveLength(1);
    expect(fake.output.at(-1)).toBe("SUMMARY passed=1 failed=0 error=0 not-run=2");
  });

  it("closes only its own BG3 and exits 130 when SIGINT arrives in the middle of a return", async () => {
    const controller = new AbortController();
    const fake = fakePlatform({ abortDuringReload: { run: 2, controller } });
    expect(await run([...three, "--continue-after-fail", "--relaunch-after-crash"], fake, controller.signal)).toBe(130);
    expect(fake.calls.slice(-4)).toEqual(["reload:run-2", "terminate", "archive:run-2", "cleanup:run-2"]);
    expect(launches(fake)).toHaveLength(1);
    expect(fake.output).toContain("ERROR interrupted: BG3 test interrupted by SIGINT");
    expect(fake.records[0]?.runs.map((entry) => entry.status)).toEqual(["passed", "not-run", "not-run"]);
    expect(fake.output.at(-1)).toBe("SUMMARY passed=1 failed=0 error=0 not-run=2");
    expect(fake.shared).toMatchObject({ lockHeldBy: undefined, steamCloudRestores: 1, liveGame: false });
  });
});

describe("bg3:test --reuse-world", () => {
  const RUNTIME = ["core.runtime-smoke", "example.runtime-mechanic"];
  const ids = (count: number) => Array.from({ length: count }, (_, index) => RUNTIME[index % 2]).join(",");
  const worlds = (calls: string[]) => calls.filter((call) => /^(launch|reuse|reload):/.test(call)).map((call) => call.split(":").slice(0, 2).join(":"));
  const verdicts = (output: string[]) => output.filter((line) => /^(PASS|FAIL) (core|example)\.[a-z-]+$/.test(line));
  const retries = (output: string[]) => output.filter((line) => line.startsWith("RETRY"));

  it("goes on in the loaded world after a pass, with one arm, command, result and line per scenario", async () => {
    const fake = fakePlatform();
    expect(await run(["--scenarios", ids(3), "--reuse-world"], fake)).toBe(0);
    expect(fake.calls).toEqual([
      "cleanup:run-1", "arm:run-1", `launch:run-1:${FIXTURE_SAVE_ID}:runtime:headless`,
      "mods:run-1", `loaded:${FIXTURE_SAVE_ID}`, "command:run-1", "result:run-1",
      "release:run-1", "arm-session:run-2:after-1", "reuse:run-2", "mods:run-2", "command:run-2", "result:run-2",
      "release:run-2", "arm-session:run-3:after-2", "reuse:run-3", "mods:run-3", "command:run-3", "result:run-3",
      "terminate", "archive:run-3", "cleanup:run-3",
    ]);
    expect([...fake.arms, ...fake.sessionArms].map((arm) => arm.session)).toEqual([
      { sessionId: "session-run-1", position: 1, launchRunId: "run-1", reuseWorld: true },
      { sessionId: "session-run-1", position: 2, launchRunId: "run-1", previousRunId: "run-1", reuseWorld: true },
      { sessionId: "session-run-1", position: 3, launchRunId: "run-1", previousRunId: "run-2", reuseWorld: true },
    ]);
    expect(fake.output).toContain("PASS world-reused: position 2 continues the loaded save (1 since the load)");
    expect(fake.output).toContain("PASS world-reused: position 3 continues the loaded save (2 since the load)");
    expect(verdicts(fake.output)).toEqual(["PASS core.runtime-smoke", "PASS example.runtime-mechanic", "PASS core.runtime-smoke"]);
    expect(fake.records[0]?.runs).toEqual([
      { position: 1, scenarioId: "core.runtime-smoke", status: "passed", runId: "run-1" },
      { position: 2, scenarioId: "example.runtime-mechanic", status: "passed", runId: "run-2", reused: true, scenariosSinceLoad: 1 },
      { position: 3, scenarioId: "core.runtime-smoke", status: "passed", runId: "run-3", reused: true, scenariosSinceLoad: 2 },
    ]);
  });

  it("reloads as before without the flag, and never reuses a campaign", async () => {
    const plain = fakePlatform();
    expect(await run(["--scenarios", ids(3)], plain)).toBe(0);
    expect(worlds(plain.calls)).toEqual(["launch:run-1", "reload:run-2", "reload:run-3"]);
    expect(plain.sessionArms.every((arm) => arm.session?.reuseWorld === undefined)).toBe(true);
    const campaigns = fakePlatform();
    expect(await run([
      "--scenarios", "example.campaign-two,example.campaign-three", "--campaign-sessions", "--reuse-world",
    ], campaigns)).toBe(0);
    expect(worlds(campaigns.calls)).toEqual(["launch:run-1", "reload:run-2"]);
    expect(campaigns.arms[0]?.session?.reuseWorld).toBeUndefined();
  });

  it("reloads after a refusal, which is neither an error nor a verdict", async () => {
    const fake = fakePlatform({ refuses: { 2: "host hp: 10 at the load, 9 now" } });
    expect(await run(["--scenarios", ids(3), "--reuse-world"], fake)).toBe(0);
    expect(worlds(fake.calls)).toEqual(["launch:run-1", "reuse:run-2", "reload:run-2", "reuse:run-3"]);
    expect(fake.output).toContain("REFUSED world-reuse: position 2 reloads the fixture: host hp: 10 at the load, 9 now");
    expect(fake.output).toContain(`PASS fixture-reloaded: ${FIXTURE_SAVE_ID} reloaded in game for position 2`);
    // The count starts again at the new load, and the refused run ran on a fresh world.
    expect(fake.output).toContain("PASS world-reused: position 3 continues the loaded save (1 since the load)");
    expect(fake.records[0]?.runs.map((entry) => entry.reused)).toEqual([undefined, undefined, true]);
    expect(fake.output.some((line) => line.startsWith("ERROR"))).toBe(false);
  });

  it("runs at most ten scenarios on one load", async () => {
    const fake = fakePlatform();
    expect(await run(["--scenarios", ids(12), "--reuse-world"], fake)).toBe(0);
    expect(worlds(fake.calls)).toEqual([
      "launch:run-1", ...[2, 3, 4, 5, 6, 7, 8, 9, 10].map((number) => `reuse:run-${number}`), "reload:run-11", "reuse:run-12",
    ]);
    expect(fake.output).toContain("PASS world-reused: position 10 continues the loaded save (9 since the load)");
  });

  it.each(["failed", "error"] as const)("repeats a scenario that %s on a reused world after a reload and counts only that result", async (status) => {
    const fake = fakePlatform({ outcomes: { 2: status } });
    // Without --continue-after-fail: a run that is no verdict does not end the batch.
    expect(await run(["--scenarios", ids(3), "--reuse-world"], fake)).toBe(0);
    expect(worlds(fake.calls)).toEqual(["launch:run-1", "reuse:run-2", "reload:run-3", "reuse:run-4"]);
    expect(fake.sessionArms.map((arm) => [arm.scenarioId, arm.session?.position, arm.session?.previousRunId])).toEqual([
      ["example.runtime-mechanic", 2, "run-1"], ["example.runtime-mechanic", 3, "run-2"], ["core.runtime-smoke", 4, "run-3"],
    ]);
    expect(retries(fake.output)).toEqual([`RETRY example.runtime-mechanic: ${status} on a reused world; repeats after a reload`]);
    expect(verdicts(fake.output)).toEqual(["PASS core.runtime-smoke", "PASS example.runtime-mechanic", "PASS core.runtime-smoke"]);
    expect(fake.output).toContain("SUMMARY passed=3 failed=0 error=0 not-run=0");
    expect(fake.records[0]?.runs[1]).toEqual({
      position: 2, scenarioId: "example.runtime-mechanic", status, runId: "run-2",
      ...(status === "error" ? { errorCode: "scenario-timeout" } : {}),
      reused: true, scenariosSinceLoad: 1, retried: true,
    });
    expect(fake.records[0]?.runs[2]).toEqual({ position: 3, scenarioId: "example.runtime-mechanic", status: "passed", runId: "run-3" });
  });

  it("gives the verdict of the fresh world when the scenario fails there too", async () => {
    const fake = fakePlatform({ outcomes: { 2: "failed", 3: "failed" } });
    expect(await run(["--scenarios", ids(3), "--reuse-world", "--continue-after-fail"], fake)).toBe(1);
    // The failure on the fresh world ended cleanly, so its world is asked for like any other.
    expect(worlds(fake.calls)).toEqual(["launch:run-1", "reuse:run-2", "reload:run-3", "reuse:run-4"]);
    expect(fake.output).toContain("CONTINUE example.runtime-mechanic: failed ended cleanly; the next position asks for this world");
    expect(retries(fake.output)).toHaveLength(1);
    expect(verdicts(fake.output)).toEqual(["PASS core.runtime-smoke", "FAIL example.runtime-mechanic", "PASS core.runtime-smoke"]);
    expect(fake.output).toContain("SUMMARY passed=2 failed=1 error=0 not-run=0");
  });

  it("says in which world every counted result was taken, and what was undone in it", async () => {
    const fake = fakePlatform({
      outcomes: { 3: "failed", 4: "failed" }, restores: { 2: "item LOOT_Gold_A x2", 5: "surface Blood (Ground) x3" }, refuses: { 5: "gold" },
    });
    expect(await run(["--scenarios", ids(4), "--reuse-world", "--continue-after-fail"], fake)).toBe(1);
    expect(worlds(fake.calls)).toEqual(["launch:run-1", "reuse:run-2", "reuse:run-3", "reload:run-4", "reuse:run-5", "reload:run-5"]);
    expect(fake.output.filter((line) => /^(WORLD|RESTORED|(PASS|FAIL) (core|example)\.[a-z-]+$)/.test(line))).toEqual([
      "WORLD core.runtime-smoke: fresh load", "PASS core.runtime-smoke",
      "RESTORED world: position 2, before the last comparison: item LOOT_Gold_A x2",
      "WORLD example.runtime-mechanic: reused after 1 since the load, restored item LOOT_Gold_A x2", "PASS example.runtime-mechanic",
      "WORLD core.runtime-smoke: fresh load", "FAIL core.runtime-smoke",
      // What was undone before a refusal is no part of the world that the reload brought.
      "RESTORED world: position 5, before the last comparison: surface Blood (Ground) x3",
      "WORLD example.runtime-mechanic: fresh load", "PASS example.runtime-mechanic",
    ]);
    expect(fake.records[0]?.runs.map((entry) => entry.restored)).toEqual([undefined, "item LOOT_Gold_A x2", undefined, undefined, undefined]);
  });

  it("asks for the world of a failure that ended cleanly, and leaves the session after any other", async () => {
    const clean = fakePlatform({ outcomes: { 1: "failed" } });
    expect(await run(["--scenarios", ids(2), "--reuse-world", "--continue-after-fail"], clean)).toBe(1);
    expect(worlds(clean.calls)).toEqual(["launch:run-1", "reuse:run-2"]);
    const unsafe = fakePlatform({ outcomes: { 1: "error" }, errorCodes: { 1: "autosave-guard-lost" } });
    expect(await run(["--scenarios", ids(2), "--reuse-world", "--continue-after-fail", "--relaunch-after-crash"], unsafe)).toBe(1);
    expect(worlds(unsafe.calls)).toEqual(["launch:run-1", "launch:run-2"]);
  });

  it("counts the loads of a launch and not its scenarios", async () => {
    // Twenty scenarios fit on two loads, ten on each.
    const fake = fakePlatform();
    expect(await run(["--scenarios", ids(25), "--reuse-world", "--max-session-runs", "2"], fake)).toBe(0);
    expect(fake.output).toContain("PLAN 25 scenarios in at least 1 launches");
    expect(worlds(fake.calls).filter((call) => !call.startsWith("reuse:"))).toEqual(["launch:run-1", "reload:run-11", "launch:run-21"]);
    expect(fake.output).toContain("NEXT-LAUNCH: 5 scenarios are left and this launch used its 2 loads");
    expect(fake.records.map((record) => [record.endReason, record.runs.filter((entry) => entry.status === "passed").length]))
      .toEqual([["max-session-runs", 20], ["completed", 5]]);

    // Refusals cost a load each. The question at the limit may pass it by one, and no more.
    const dirty = fakePlatform({ refuses: { 2: "gold", 3: "gold", 4: "gold" } });
    expect(await run(["--scenarios", ids(5), "--reuse-world", "--max-session-runs", "2"], dirty)).toBe(0);
    expect(worlds(dirty.calls)).toEqual([
      "launch:run-1", "reuse:run-2", "reload:run-2", "reuse:run-3", "reload:run-3", "launch:run-4", "reuse:run-5",
    ]);
  });

  it("holds at most the positions that the server accepts, however few loads they took", async () => {
    const fake = fakePlatform();
    const many = Array.from({ length: 300 }, () => "core.runtime-smoke").join(",");
    expect(await run(["--scenarios", many, "--reuse-world", "--max-session-runs", "200"], fake)).toBe(0);
    expect(fake.records.map((record) => record.runs.filter((entry) => entry.status === "passed").length)).toEqual([256, 44]);
  });

  it("gives the retry that no load is left for its own launch", async () => {
    const fake = fakePlatform({ outcomes: { 2: "failed" } });
    expect(await run(["--scenarios", ids(3), "--reuse-world", "--max-session-runs", "1"], fake)).toBe(0);
    expect(worlds(fake.calls)).toEqual(["launch:run-1", "reuse:run-2", "launch:run-3", "reuse:run-4"]);
    expect(fake.output).toContain("NEXT-LAUNCH: 2 scenarios are left and this launch used its 1 loads");
    expect(fake.output.some((line) => line.startsWith("RELAUNCH"))).toBe(false);
    expect(fake.records.map((record) => [record.endReason, record.runs.map((entry) => entry.status)])).toEqual([
      ["max-session-runs", ["passed", "failed", "not-run", "not-run"]],
      ["completed", ["passed", "passed"]],
    ]);
    expect(fake.arms[1]).toMatchObject({ scenarioId: "example.runtime-mechanic", session: { position: 1 } });
    expect(verdicts(fake.output)).toHaveLength(3);
  });

  it("repeats a scenario that died with BG3 on a reused world in the next launch", async () => {
    const fake = fakePlatform({ readResultThrows: { 2: new Error("BG3 exited before the result") } });
    expect(await run(["--scenarios", ids(3), "--reuse-world", "--relaunch-after-crash"], fake)).toBe(0);
    expect(worlds(fake.calls)).toEqual(["launch:run-1", "reuse:run-2", "launch:run-3", "reuse:run-4"]);
    expect(retries(fake.output)).toEqual(["RETRY example.runtime-mechanic: error on a reused world; repeats after a reload"]);
    expect(verdicts(fake.output)).toEqual(["PASS core.runtime-smoke", "PASS example.runtime-mechanic", "PASS core.runtime-smoke"]);
    expect(fake.records[0]?.runs[1]).toMatchObject({ status: "error", errorCode: "runtime", reused: true, retried: true });
    expect(fake.shared.steamCloudRestores).toBe(2);
  });

  it("does not relaunch by itself after that crash, and reports the scenario as not run", async () => {
    const fake = fakePlatform({ readResultThrows: { 2: new Error("BG3 exited before the result") } });
    expect(await run(["--scenarios", ids(3), "--reuse-world"], fake)).toBe(1);
    expect(fake.output).toContain("NOT-RUN example.runtime-mechanic: an earlier run ended the batch");
    expect(fake.output).toContain("SUMMARY passed=1 failed=0 error=0 not-run=2");
  });

  it("leaves the session after an unsafe error or an invalid result on a reused world, without a verdict", async () => {
    const unsafe = fakePlatform({ outcomes: { 2: "error" }, errorCodes: { 2: "command-timeout" } });
    expect(await run(["--scenarios", ids(3), "--reuse-world", "--relaunch-after-crash"], unsafe)).toBe(0);
    expect(worlds(unsafe.calls)).toEqual(["launch:run-1", "reuse:run-2", "launch:run-3", "reuse:run-4"]);
    expect(unsafe.records[0]?.endReason).toBe("retry-error:command-timeout");
    const stale = fakePlatform({ staleResultOf: { 2: "run-1" } });
    expect(await run(["--scenarios", ids(3), "--reuse-world", "--relaunch-after-crash"], stale)).toBe(0);
    expect(stale.records[0]?.endReason).toBe("retry-error:invalid-result");
    expect(verdicts(stale.output)).toHaveLength(3);
  });

  it("gives a scenario whose reuse handshake failed its turn in another launch", async () => {
    const fake = fakePlatform({ reuseThrows: { 2: new Bg3TestTimeoutError("no answer") } });
    expect(await run(["--scenarios", ids(2), "--reuse-world", "--relaunch-after-crash"], fake)).toBe(0);
    expect(worlds(fake.calls)).toEqual(["launch:run-1", "reuse:run-2", "launch:run-3"]);
    expect(retries(fake.output)).toEqual([]);
    expect(fake.records[0]?.runs[1]).toEqual({ position: 2, scenarioId: "example.runtime-mechanic", status: "not-run" });
  });

  it("ends the batch when a save was loaded during the reuse", async () => {
    const fake = fakePlatform({ reuseThrows: { 2: new Bg3UnsafeStateError("BG3 recorded 2 save load requests") } });
    expect(await run(["--scenarios", ids(3), "--reuse-world", "--relaunch-after-crash", "--continue-after-fail"], fake)).toBe(1);
    expect(fake.calls.filter((call) => call.startsWith("launch:"))).toHaveLength(1);
    expect(fake.output).toContain("SUMMARY passed=1 failed=0 error=0 not-run=2");
  });

  it("exits 130 without a verdict when interrupted in a reuse or on a reused world", async () => {
    const waiting = fakePlatform({ reuseThrows: { 2: new Bg3TestInterruptedError("BG3 test interrupted by SIGINT") } });
    expect(await run(["--scenarios", ids(3), "--reuse-world", "--relaunch-after-crash"], waiting)).toBe(130);
    const playing = fakePlatform({ readResultThrows: { 2: new Bg3TestInterruptedError("BG3 test interrupted by SIGINT") } });
    expect(await run(["--scenarios", ids(3), "--reuse-world", "--relaunch-after-crash"], playing)).toBe(130);
    for (const fake of [waiting, playing]) {
      expect(fake.calls.slice(-3)).toEqual(["terminate", "archive:run-2", "cleanup:run-2"]);
      expect(fake.output).toContain("SUMMARY passed=1 failed=0 error=0 not-run=2");
      expect(retries(fake.output)).toEqual([]);
    }
    expect(playing.records[0]?.runs[1]).toMatchObject({ status: "error", errorCode: "interrupted", reused: true });
  });
});
