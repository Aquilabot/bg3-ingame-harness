import { describe, expect, it } from "vitest";
import { Bg3TestTimeoutError, Bg3UnsafeStateError } from "../src/platform.js";
import type { Bg3SaveLoadCount } from "../src/network-log.js";
import type { Bg3SessionReloadRequest, Bg3TestArm, Bg3TestCommand } from "../src/protocol.js";
import {
  armBg3SessionRunInPlace,
  waitForBg3CampaignClient,
  waitForBg3SessionReload,
  waitForBg3SessionReuse,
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
  start: {
    kind: "fixture", mode: "runtime", savePolicy: "never",
    fixtureId: "baseline", saveId: SAVE_ID, expectedLsvSha256: "a".repeat(64),
  },
  loads: 2,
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
    writeCommand: async (command) => { calls.push(`command:${command.runId}`); },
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

describe("session arm after a reused world", () => {
  it("expects the loads of the launch, not one for each position", async () => {
    const reused: Bg3SessionCursor = { ...cursor, position: 7, loads: 2 };
    const fake = ports();
    await armBg3SessionRunInPlace(nextArm({ position: 8 }), reused, CREATED + 500_000, CREATED + 10, fake.ports);
    expect(fake.calls.at(-1)).toBe("request:run-3");
    const late = ports({ countLoads: async () => settled(3) });
    await expect(armBg3SessionRunInPlace(nextArm({ position: 8 }), reused, CREATED + 500_000, CREATED + 10, late.ports))
      .rejects.toBeInstanceOf(Bg3UnsafeStateError);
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
    start: cursor.start,
    loads: cursor.loads,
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

describe("world reuse wait", () => {
  const answer = (overrides: Record<string, unknown> = {}) => JSON.stringify(withoutUndefined({
    schemaVersion: 2, runId: "run-3", scenarioId: "core.runtime-smoke", sessionId: "session-run-1",
    previousRunId: "run-2", saveId: SAVE_ID, status: "reused", scenariosSinceLoad: 1,
    answeredAtEpochMs: CREATED + 2_000, ...overrides,
  }));
  function reuse(script: {
    answer?: (poll: number) => string | undefined;
    error?: string;
    result?: string;
    loads?: (poll: number) => Bg3SaveLoadCount;
    alive?: (poll: number) => void;
  }, arm = nextArm({ reuseWorld: true })) {
    let poll = 0;
    const requests: number[] = [];
    const base = reloadOptions({ loads: script.loads ?? (() => settled(2)), ...(script.alive === undefined ? {} : { alive: script.alive }) });
    const wait = waitForBg3SessionReuse({
      ...base, arm, scenariosSinceLoad: 1, timeoutMs: 5_000,
      sleep: async (ms) => { poll += 1; await base.sleep(ms); },
      readArtifact: async (name) => name === "reuse-answer.json" ? script.answer?.(poll)
        : name === "reload-error.json" ? script.error : name === "result.json" ? script.result : undefined,
      requestReload: async () => { requests.push(poll); },
    });
    return { wait, requests };
  }

  it("returns the acceptance without asking for a reload", async () => {
    const run = reuse({ answer: (poll) => (poll >= 2 ? answer() : undefined) });
    await expect(run.wait).resolves.toMatchObject({ status: "reused", scenariosSinceLoad: 1 });
    expect(run.requests).toEqual([]);
  });

  it("asks once for the reload after a refusal and returns its difference", async () => {
    const run = reuse({ answer: () => answer({ status: "refused", difference: "host hp: 10 before, 9 now" }) });
    await expect(run.wait).resolves.toMatchObject({ status: "refused", difference: "host hp: 10 before, 9 now" });
    expect(run.requests).toEqual([0]);
  });

  it("returns what the game undid, with an acceptance and with a refusal", async () => {
    const restored = "item LOOT_Gold_A x2";
    await expect(reuse({ answer: () => answer({ restored }) }).wait).resolves.toMatchObject({ status: "reused", restored });
    await expect(reuse({ answer: () => answer({ status: "refused", difference: "gold", restored }) }).wait)
      .resolves.toMatchObject({ status: "refused", restored });
  });

  it.each([
    ["another predecessor", { previousRunId: "run-1" }],
    ["another session", { sessionId: "session-run-9" }],
    ["another save", { saveId: "Other__AutoSave_0" }],
    ["another run", { runId: "run-2" }],
    ["another count of scenarios", { scenariosSinceLoad: 2 }],
    ["another status", { status: "reloading" }],
    ["a refusal without its difference", { status: "refused" }],
    ["an acceptance with a difference", { difference: "x" }],
    ["a time before the arm", { answeredAtEpochMs: CREATED - 1 }],
    ["an empty restore", { restored: "" }],
    ["an extra field", { extra: 1 }],
  ])("refuses an answer with %s", async (_label, overrides) => {
    const run = reuse({ answer: () => answer(overrides) });
    await expect(run.wait).rejects.toThrow();
    expect(run.requests).toEqual([]);
  });

  it("stops as unsafe when a save was loaded, even with an acceptance", async () => {
    for (const count of [settled(3), { ...settled(2), unexpectedSaveId: "ProtectedSave__AutoSave_0" }]) {
      await expect(reuse({ answer: () => answer(), loads: () => count }).wait).rejects.toBeInstanceOf(Bg3UnsafeStateError);
    }
  });

  it("fails on an in-game error, an early result, an exit and no answer", async () => {
    const error = JSON.stringify({
      schemaVersion: 2, runId: "run-3", scenarioId: "core.runtime-smoke", status: "error",
      error: { code: "autosave-guard-lost", message: "Autosaves are enabled" },
    });
    await expect(reuse({ error }).wait).rejects.toThrow("autosave-guard-lost: Autosaves are enabled");
    const result = JSON.stringify({
      schemaVersion: 2, runId: "run-3", scenarioId: "core.runtime-smoke", status: "error",
      startedAtEpochMs: CREATED + 1_000, completedAtEpochMs: CREATED + 1_000, assertions: [],
      error: { code: "command-timeout", message: "late" },
    });
    await expect(reuse({ result }).wait).rejects.toThrow("before its command was sent: command-timeout");
    await expect(reuse({ alive: () => { throw new Error("BG3 exited during the world reuse"); } }).wait)
      .rejects.toThrow("BG3 exited during the world reuse");
    await expect(reuse({}).wait).rejects.toBeInstanceOf(Bg3TestTimeoutError);
  });

  it("refuses an arm that never asked for a reuse", async () => {
    await expect(reuse({ answer: () => answer() }, nextArm()).wait).rejects.toThrow("cannot go on in a loaded world");
  });
});

const CAMPAIGN = {
  mode: "character-creation",
  savePolicy: "discard-campaign",
  saveId: "__new_campaign__",
  creationPlan: {
    kind: "background",
    backgroundUuid: "56c19b4a-f7b7-4aba-ba1f-0ade44a98560",
    backgroundName: "Example Background",
    requiredTransitionModUuid: "bdb30fae-00c7-4cdb-99d3-7c3e00b4380c",
  },
};
const campaignCursor: Bg3SessionCursor = {
  ...cursor,
  start: { kind: "new-campaign", mode: "character-creation", savePolicy: "discard-campaign", saveId: "__new_campaign__" },
  loads: 0,
};
const NO_LOADS: Bg3SaveLoadCount = { requests: 0, completed: 0, lastCompleted: false };

describe("campaign session arm transaction", () => {
  const command = { runId: "run-3" } as Bg3TestCommand;
  const armCampaign = (fake: ReturnType<typeof ports>, arm = nextArm({}, CAMPAIGN), own: Bg3TestCommand | undefined = command) =>
    armBg3SessionRunInPlace(arm, campaignCursor, CREATED + 500_000, CREATED + 10, fake.ports, own);
  const noLoads = async () => NO_LOADS;

  it("puts the command and the arm in place before it asks for the return, and touches no fixture", async () => {
    const fake = ports({ countLoads: noLoads });
    await armCampaign(fake);
    expect(fake.calls).toEqual([
      "alive", "only-game", "saves", `lock:${CREATED + 500_000}`, "display:run-3",
      "channel:run-3", "command:run-3", "arm:run-3", "alive", "request:run-3",
    ]);
    expect(fake.requests[0]).toMatchObject({ runId: "run-3", previousRunId: "run-2", saveId: "__new_campaign__" });
  });

  it.each([
    ["a fixture run", nextArm(), undefined],
    ["a campaign that saves", nextArm({}, { ...CAMPAIGN, savePolicy: "create-test-fixture" }), command],
    ["a campaign without its command", nextArm({}, CAMPAIGN), undefined],
    ["the command of the previous run", nextArm({}, CAMPAIGN), { runId: "run-2" } as Bg3TestCommand],
  ])("refuses %s without touching any port", async (_label, arm, own) => {
    const fake = ports({ countLoads: noLoads });
    await expect(armBg3SessionRunInPlace(arm, campaignCursor, CREATED + 500_000, CREATED + 10, fake.ports, own))
      .rejects.toThrow(/Refusing to arm|never save/);
    expect(fake.calls).toEqual([]);
  });

  it("refuses a command for a fixture run", async () => {
    const fake = ports();
    await expect(armBg3SessionRunInPlace(nextArm(), cursor, CREATED + 500_000, CREATED + 10, fake.ports, command))
      .rejects.toThrow("only a campaign takes its own command");
    expect(fake.calls).toEqual([]);
  });

  it("stops as unsafe when the finished campaign loaded any save", async () => {
    for (const count of [settled(1), { ...settled(1), unexpectedSaveId: "ProtectedSave__AutoSave_0" }]) {
      const fake = ports({ countLoads: async () => count });
      await expect(armCampaign(fake)).rejects.toBeInstanceOf(Bg3UnsafeStateError);
      expect(fake.calls.some((call) => /^(channel|command|arm|request):/.test(call))).toBe(false);
    }
  });

  it("removes the arm and the channel with its command when the request cannot be written", async () => {
    const fake = ports({ countLoads: noLoads, writeReloadRequest: async () => { throw new Error("disk full"); } });
    await expect(armCampaign(fake)).rejects.toThrow("disk full");
    expect(fake.calls.slice(-2)).toEqual(["remove-arm:run-3", "remove-channel:run-3"]);
  });
});

describe("end of a campaign", () => {
  const close = (artifact: (name: string, poll: number) => string | undefined, alive: () => void = () => {}) => {
    let poll = 0;
    return waitForBg3CampaignClient({
      runId: "run-2", timeoutMs: 5_000, pollMs: 1_000, now: () => poll * 1_000,
      sleep: async () => { poll += 1; }, assertGameAlive: async () => alive(),
      readArtifact: async (name) => artifact(name, poll),
    }).then(() => poll);
  };

  it("keeps the channel until the client closed or reported its error", async () => {
    expect(await close((name, poll) => (name === "client-closed.json" && poll >= 2 ? "{}" : undefined))).toBe(2);
    expect(await close((name) => (name === "client-error.json" ? "{}" : undefined))).toBe(0);
  });

  it("gives up on a client that never closes and on a BG3 that exited", async () => {
    await expect(close((name) => (name === "result.json" ? "{}" : undefined))).rejects.toBeInstanceOf(Bg3TestTimeoutError);
    await expect(close(() => undefined, () => { throw new Error("BG3 exited after the finished campaign"); }))
      .rejects.toThrow("BG3 exited after the finished campaign");
  });
});

describe("menu return wait", () => {
  const campaignAck = ack.replace(SAVE_ID, "__new_campaign__");
  const guard = JSON.stringify({
    schemaVersion: 2, runId: "run-3", scenarioId: "core.runtime-smoke", status: "suppressed",
    suppressedAtEpochMs: CREATED + 3_000,
  });
  const failure = (code: string) => JSON.stringify({
    schemaVersion: 2, runId: "run-3", scenarioId: "core.runtime-smoke", status: "error",
    error: { code, message: "The campaign did not return to the main menu" },
  });
  function returnOptions(
    script: Partial<Record<"reload-requested.json" | "autosave-guard.json" | "reload-error.json" | "startup-error.json" | "result.json",
      (poll: number) => string | undefined>> & { loads?: (poll: number) => Bg3SaveLoadCount; alive?: (poll: number) => void },
    timing: { timeoutMs?: number; acknowledgementTimeoutMs?: number } = {},
  ) {
    let poll = 0;
    const base = reloadOptions({ loads: script.loads ?? (() => NO_LOADS), ...(script.alive === undefined ? {} : { alive: script.alive }) }, timing);
    return {
      ...base,
      arm: nextArm({}, CAMPAIGN),
      start: campaignCursor.start,
      loads: campaignCursor.loads,
      sleep: async (ms: number) => { poll += 1; await base.sleep(ms); },
      readArtifact: async (name: string) => (script as Record<string, ((poll: number) => string | undefined) | undefined>)[name]?.(poll),
    };
  }
  const acknowledged = { "reload-requested.json": () => campaignAck };

  it("returns once the acknowledged return reached a menu that closed the autosaves for this run", async () => {
    let reads = 0;
    await expect(waitForBg3SessionReload(returnOptions({
      "reload-requested.json": (poll) => (poll >= 1 ? campaignAck : undefined),
      "autosave-guard.json": (poll) => { reads = poll; return poll >= 4 ? guard : undefined; },
    }))).resolves.toBeUndefined();
    expect(reads).toBe(4);
  });

  it.each(["menu-return-timeout", "message-box-unexpected", "autosave-guard-lost"])("fails on the game's own answer %s", async (code) => {
    await expect(waitForBg3SessionReload(returnOptions({ ...acknowledged, "reload-error.json": () => failure(code) })))
      .rejects.toThrow(`In-game menu return failed for run-3: ${code}`);
  });

  it("fails when the new menu could not close the autosaves", async () => {
    const startup = JSON.stringify({
      schemaVersion: 2, runId: "run-3", scenarioId: "core.runtime-smoke", status: "error",
      startedAtEpochMs: CREATED + 1_000, completedAtEpochMs: CREATED + 1_000, assertions: [],
      error: { code: "autosave-guard-unavailable", message: "Startup bridge could not disable engine autosaves" },
    });
    await expect(waitForBg3SessionReload(returnOptions({ ...acknowledged, "startup-error.json": () => startup })))
      .rejects.toThrow("autosave-guard-unavailable");
  });

  it.each([
    ["a load of any save", { requests: 1, completed: 0, lastCompleted: false }],
    ["a load of a protected save", { requests: 1, completed: 0, lastCompleted: false, unexpectedSaveId: "ProtectedSave__AutoSave_0" }],
  ])("stops as unsafe on %s", async (_label, count) => {
    await expect(waitForBg3SessionReload(returnOptions({ ...acknowledged, "autosave-guard.json": () => guard, loads: () => count })))
      .rejects.toBeInstanceOf(Bg3UnsafeStateError);
  });

  it("refuses a menu that nobody acknowledged and evidence of another run", async () => {
    await expect(waitForBg3SessionReload(returnOptions({ "autosave-guard.json": () => guard })))
      .rejects.toThrow("before the return was acknowledged");
    const stale = guard.replace("run-3", "run-2");
    await expect(waitForBg3SessionReload(returnOptions({ ...acknowledged, "autosave-guard.json": () => stale })))
      .rejects.toThrow("does not match");
    const staleResult = JSON.stringify({
      schemaVersion: 2, runId: "run-2", scenarioId: "core.runtime-smoke", status: "passed",
      startedAtEpochMs: CREATED + 1_000, completedAtEpochMs: CREATED + 1_000, assertions: [],
    });
    await expect(waitForBg3SessionReload(returnOptions({ ...acknowledged, "result.json": () => staleResult }))).rejects.toThrow("does not match");
  });

  it("times out without an answer and without a menu, and fails when BG3 exits", async () => {
    await expect(waitForBg3SessionReload(returnOptions({}, { acknowledgementTimeoutMs: 5_000 })))
      .rejects.toThrow("did not acknowledge the reload for run-3 within 5000 ms");
    await expect(waitForBg3SessionReload(returnOptions(acknowledged, { timeoutMs: 10_000 })))
      .rejects.toThrow("waiting for the main menu for run-3");
    await expect(waitForBg3SessionReload(returnOptions({
      ...acknowledged, alive: (poll) => { if (poll === 2) throw new Error("BG3 exited during the return to the main menu"); },
    }))).rejects.toThrow("BG3 exited during the return to the main menu");
  });
});
