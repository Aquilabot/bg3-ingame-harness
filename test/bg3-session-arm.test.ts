import { describe, expect, it } from "vitest";
import { Bg3TestTimeoutError } from "../src/platform.js";
import type { Bg3SaveLoadCount } from "../src/network-log.js";
import type { Bg3SessionReloadRequest, Bg3TestArm } from "../src/protocol.js";
import {
  armBg3SessionRunInPlace,
  waitForBg3SessionReload,
  type Bg3SessionArmPorts,
  type Bg3SessionCursor,
} from "../src/session.js";

const SAVE_ID = "harness-fixture__AutoSave_0";
const CREATED = 1_800_000_000_000;

// Overrides set to undefined remove the field, so refusals can drop it.
function withoutUndefined(value: Record<string, unknown>): Record<string, unknown> {
  return Object.fromEntries(Object.entries(value).filter(([, entry]) => entry !== undefined));
}

function nextArm(
  overrides: Record<string, unknown> = {},
  armOverrides: Record<string, unknown> = {},
): Bg3TestArm {
  return withoutUndefined({
    schemaVersion: 2,
    runId: "run-3",
    scenarioId: "core.runtime-smoke",
    mode: "runtime",
    saveId: SAVE_ID,
    savePolicy: "never",
    requiredAssertionIds: ["host-entity"],
    createdAt: new Date(CREATED).toISOString(),
    expiresAt: new Date(CREATED + 360_000).toISOString(),
    createdAtEpochMs: CREATED,
    expiresAtEpochMs: CREATED + 360_000,
    timeoutMs: 360_000,
    session: withoutUndefined({
      sessionId: "session-run-1",
      position: 3,
      launchRunId: "run-1",
      previousRunId: "run-2",
      ...overrides,
    }),
    ...armOverrides,
  }) as unknown as Bg3TestArm;
}

const cursor: Bg3SessionCursor = {
  sessionId: "session-run-1",
  launchRunId: "run-1",
  runId: "run-2",
  position: 2,
  saveId: SAVE_ID,
};

function settled(loads: number): Bg3SaveLoadCount {
  return { requests: loads, completed: loads, lastCompleted: true };
}

function ports(overrides: Partial<Bg3SessionArmPorts> = {}) {
  const calls: string[] = [];
  const requests: Bg3SessionReloadRequest[] = [];
  const base: Bg3SessionArmPorts = {
    assertGameAlive: async () => { calls.push("alive"); },
    assertOnlyOwnedGame: async () => { calls.push("only-game"); },
    assertSavesUnchanged: async () => { calls.push("saves"); },
    assertFixtureHash: async () => { calls.push("hash"); },
    countLoads: async () => { calls.push("loads"); return settled(2); },
    extendLock: async (until) => { calls.push(`lock:${until}`); },
    renewDisplay: async (arm) => { calls.push(`display:${arm.runId}`); },
    createChannel: async (runId) => { calls.push(`channel:${runId}`); },
    writeArm: async (arm) => { calls.push(`arm:${arm.runId}`); },
    writeReloadRequest: async (request) => { calls.push(`request:${request.runId}`); requests.push(request); },
    removeArm: async (runId) => { calls.push(`remove-arm:${runId}`); },
    removeChannel: async (runId) => { calls.push(`remove-channel:${runId}`); },
  };
  return { calls, requests, ports: { ...base, ...overrides } };
}

describe("session arm transaction", () => {
  it("checks everything before writing and writes the reload request last", async () => {
    const fake = ports();
    await armBg3SessionRunInPlace(nextArm(), cursor, CREATED + 500_000, CREATED + 10, fake.ports);
    expect(fake.calls).toEqual([
      "alive", "only-game", "saves", "hash", "loads",
      `lock:${CREATED + 500_000}`, "display:run-3",
      "channel:run-3", "arm:run-3", "alive", "loads", "request:run-3",
    ]);
    expect(fake.requests).toEqual([{
      schemaVersion: 2,
      runId: "run-3",
      scenarioId: "core.runtime-smoke",
      sessionId: "session-run-1",
      previousRunId: "run-2",
      saveId: SAVE_ID,
      requestedAtEpochMs: CREATED + 10,
    }]);
  });

  it.each([
    ["a skipped position", nextArm({ position: 4 })],
    ["another predecessor", nextArm({ previousRunId: "run-1" })],
    ["another session", nextArm({ sessionId: "session-other" })],
    ["another launch run", nextArm({ launchRunId: "run-9" })],
    ["another save", nextArm({}, { saveId: "Other__AutoSave_0" })],
    ["a missing session block", nextArm({}, { session: undefined })],
    ["the previous run id", nextArm({}, { runId: "run-2" })],
  ])("refuses %s without touching any port", async (_label, arm) => {
    const fake = ports();
    await expect(armBg3SessionRunInPlace(arm, cursor, CREATED + 500_000, CREATED + 10, fake.ports)).rejects.toThrow();
    expect(fake.calls).toEqual([]);
  });

  it("refuses a request time outside the arm window", async () => {
    const fake = ports();
    await expect(armBg3SessionRunInPlace(nextArm(), cursor, CREATED + 500_000, CREATED - 1, fake.ports))
      .rejects.toThrow("outside its own window");
    expect(fake.calls).toEqual([]);
  });

  it.each([
    ["the owned game exited", { assertGameAlive: async () => { throw new Error("BG3 exited"); } }],
    ["another BG3 appeared", { assertOnlyOwnedGame: async () => { throw new Error("two BG3"); } }],
    ["a save changed", { assertSavesUnchanged: async () => { throw new Error("save changed"); } }],
    ["the fixture hash changed", { assertFixtureHash: async () => { throw new Error("hash"); } }],
    ["an extra load happened", { countLoads: async () => settled(3) }],
    ["the previous load is unfinished", { countLoads: async () => ({ requests: 2, completed: 1, lastCompleted: false }) }],
    ["another save was requested", { countLoads: async () => ({ ...settled(2), unexpectedSaveId: "AnotherSave__AutoSave_0" }) }],
    ["the lock cannot be extended", { extendLock: async () => { throw new Error("lock owner changed"); } }],
  ])("writes nothing when %s", async (_label, overrides) => {
    const fake = ports(overrides as Partial<Bg3SessionArmPorts>);
    await expect(armBg3SessionRunInPlace(nextArm(), cursor, CREATED + 500_000, CREATED + 10, fake.ports)).rejects.toThrow();
    expect(fake.calls.some((call) => /^(channel|arm|request):/.test(call))).toBe(false);
  });

  it("removes the arm and channel when a load appears after the arm was written", async () => {
    let count = 0;
    const fake = ports({ countLoads: async () => { count += 1; return settled(count === 1 ? 2 : 3); } });
    await expect(armBg3SessionRunInPlace(nextArm(), cursor, CREATED + 500_000, CREATED + 10, fake.ports))
      .rejects.toThrow("expected exactly 2");
    expect(fake.calls.slice(-2)).toEqual(["remove-arm:run-3", "remove-channel:run-3"]);
    expect(fake.requests).toEqual([]);
  });

  it("removes the arm and channel when the request cannot be written", async () => {
    const fake = ports({ writeReloadRequest: async () => { throw new Error("disk full"); } });
    await expect(armBg3SessionRunInPlace(nextArm(), cursor, CREATED + 500_000, CREATED + 10, fake.ports))
      .rejects.toThrow("disk full");
    expect(fake.calls.slice(-2)).toEqual(["remove-arm:run-3", "remove-channel:run-3"]);
  });

  it("only removes the channel when the arm itself was not written", async () => {
    const fake = ports({ writeArm: async () => { throw new Error("arm write failed"); } });
    await expect(armBg3SessionRunInPlace(nextArm(), cursor, CREATED + 500_000, CREATED + 10, fake.ports))
      .rejects.toThrow("arm write failed");
    expect(fake.calls.slice(-1)).toEqual(["remove-channel:run-3"]);
  });

  it("reports both the failure and a failed rollback", async () => {
    const fake = ports({
      writeReloadRequest: async () => { throw new Error("disk full"); },
      removeArm: async () => { throw new Error("arm changed"); },
    });
    await expect(armBg3SessionRunInPlace(nextArm(), cursor, CREATED + 500_000, CREATED + 10, fake.ports))
      .rejects.toBeInstanceOf(AggregateError);
  });
});

function reloadOptions(script: {
  ack?: (poll: number) => string | undefined;
  error?: (poll: number) => string | undefined;
  result?: (poll: number) => string | undefined;
  loads: (poll: number) => Bg3SaveLoadCount;
  alive?: (poll: number) => void;
}, timing: { timeoutMs?: number; acknowledgementTimeoutMs?: number } = {}) {
  let clock = CREATED + 1_000;
  let poll = 0;
  const arm = nextArm();
  return {
    arm,
    timeoutMs: timing.timeoutMs ?? 60_000,
    acknowledgementTimeoutMs: timing.acknowledgementTimeoutMs ?? 30_000,
    pollMs: 1_000,
    now: () => clock,
    sleep: async (ms: number) => { clock += ms; poll += 1; },
    assertGameAlive: async () => { script.alive?.(poll); },
    readArtifact: async (name: string) => {
      if (name === "reload-requested.json") return script.ack?.(poll);
      if (name === "reload-error.json") return script.error?.(poll);
      if (name === "result.json") return script.result?.(poll);
      return undefined;
    },
    countLoads: async () => script.loads(poll),
  };
}

const ack = JSON.stringify({
  schemaVersion: 2,
  runId: "run-3",
  scenarioId: "core.runtime-smoke",
  sessionId: "session-run-1",
  previousRunId: "run-2",
  saveId: SAVE_ID,
  status: "reloading",
  acknowledgedAtEpochMs: CREATED + 2_000,
});

describe("session reload wait", () => {
  it("returns once the acknowledged reload of the fixture reached a running client", async () => {
    await expect(waitForBg3SessionReload(reloadOptions({
      ack: (poll) => (poll >= 1 ? ack : undefined),
      loads: (poll) => poll < 2 ? settled(2) : poll < 4 ? { requests: 3, completed: 2, lastCompleted: false } : settled(3),
    }))).resolves.toBeUndefined();
  });

  it("fails on a reload error written by the server", async () => {
    const error = JSON.stringify({
      schemaVersion: 2, runId: "run-3", scenarioId: "core.runtime-smoke", status: "error",
      error: { code: "reload-call-failed", message: "Osiris LoadGame failed" },
    });
    await expect(waitForBg3SessionReload(reloadOptions({ error: () => error, loads: () => settled(2) })))
      .rejects.toThrow("reload-call-failed: Osiris LoadGame failed");
  });

  it("fails when the new server state refuses the run before any command", async () => {
    const result = JSON.stringify({
      schemaVersion: 2, runId: "run-3", scenarioId: "core.runtime-smoke", status: "error",
      startedAtEpochMs: CREATED + 1_000, completedAtEpochMs: CREATED + 1_000, assertions: [],
      error: { code: "session-reload-unverified", message: "No acknowledged in-game reload admits this session run" },
    });
    await expect(waitForBg3SessionReload(reloadOptions({ ack: () => ack, result: (poll) => (poll > 0 ? result : undefined), loads: () => settled(2) })))
      .rejects.toThrow("session-reload-unverified");
  });

  it("fails on a load of another save", async () => {
    await expect(waitForBg3SessionReload(reloadOptions({
      ack: () => ack,
      loads: () => ({ requests: 3, completed: 2, lastCompleted: false, unexpectedSaveId: "AnotherSave__AutoSave_0" }),
    }))).rejects.toThrow("unexpected save AnotherSave__AutoSave_0");
  });

  it("fails on a second reload", async () => {
    await expect(waitForBg3SessionReload(reloadOptions({ ack: () => ack, loads: () => settled(4) })))
      .rejects.toThrow("expected 3");
  });

  it("fails on a load that was never acknowledged", async () => {
    await expect(waitForBg3SessionReload(reloadOptions({ loads: () => settled(3) })))
      .rejects.toThrow("before the reload was acknowledged");
  });

  it("times out when the server never acknowledges the request", async () => {
    await expect(waitForBg3SessionReload(reloadOptions({ loads: () => settled(2) }, { acknowledgementTimeoutMs: 5_000 })))
      .rejects.toBeInstanceOf(Bg3TestTimeoutError);
  });

  it("times out when the acknowledged load never completes", async () => {
    await expect(waitForBg3SessionReload(reloadOptions({
      ack: () => ack,
      loads: () => ({ requests: 3, completed: 2, lastCompleted: false }),
    }, { timeoutMs: 10_000 }))).rejects.toThrow("Timed out after 10000 ms");
  });

  it("fails as soon as the owned game exits", async () => {
    await expect(waitForBg3SessionReload(reloadOptions({
      ack: () => ack,
      loads: () => settled(2),
      alive: (poll) => { if (poll === 2) throw new Error("BG3 exited during the in-game fixture reload"); },
    }))).rejects.toThrow("BG3 exited during the in-game fixture reload");
  });

  it("refuses an acknowledgement for another predecessor", async () => {
    const wrong = ack.replace('"previousRunId":"run-2"', '"previousRunId":"run-1"');
    await expect(waitForBg3SessionReload(reloadOptions({ ack: () => wrong, loads: () => settled(2) })))
      .rejects.toThrow("does not match the armed session run");
  });

  it("refuses to wait for the launch run", async () => {
    const options = reloadOptions({ loads: () => settled(1) });
    options.arm = nextArm({ position: 1, launchRunId: "run-3", previousRunId: undefined });
    await expect(waitForBg3SessionReload(options)).rejects.toThrow("not a reloaded session run");
  });
});
