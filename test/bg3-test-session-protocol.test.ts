import { describe, expect, it } from "vitest";
import {
  parseBg3SessionReloadAck,
  parseBg3SessionReloadError,
  validateBg3SessionTarget,
  type Bg3TestArm,
} from "../src/protocol.js";

const CREATED = 1_800_000_000_000;

function arm(session: Bg3TestArm["session"], overrides: Record<string, unknown> = {}): Bg3TestArm {
  return {
    schemaVersion: 2,
    runId: "run-2",
    scenarioId: "core.runtime-smoke",
    mode: "runtime",
    saveId: "harness-fixture__AutoSave_0",
    savePolicy: "never",
    requiredAssertionIds: [],
    createdAt: new Date(CREATED).toISOString(),
    expiresAt: new Date(CREATED + 1_000).toISOString(),
    createdAtEpochMs: CREATED,
    expiresAtEpochMs: CREATED + 1_000,
    timeoutMs: 1_000,
    ...(session === undefined ? {} : { session }),
    ...overrides,
  } as Bg3TestArm;
}

describe("session target", () => {
  it("accepts a launch run and a later run that follows another run", () => {
    expect(() => validateBg3SessionTarget(arm({ sessionId: "session-run-2", position: 1, launchRunId: "run-2" }))).not.toThrow();
    expect(() => validateBg3SessionTarget(arm({ sessionId: "session-run-1", position: 2, launchRunId: "run-1", previousRunId: "run-1" }))).not.toThrow();
    expect(() => validateBg3SessionTarget(arm(undefined))).not.toThrow();
  });

  it.each([
    ["a launch run that names another launch", { sessionId: "s", position: 1, launchRunId: "run-1" }],
    ["a launch run with a predecessor", { sessionId: "s", position: 1, launchRunId: "run-2", previousRunId: "run-1" }],
    ["a later run without a predecessor", { sessionId: "s", position: 2, launchRunId: "run-1" }],
    ["a later run that follows itself", { sessionId: "s", position: 2, launchRunId: "run-1", previousRunId: "run-2" }],
    ["a later run that claims to be the launch", { sessionId: "s", position: 2, launchRunId: "run-2", previousRunId: "run-1" }],
    ["position zero", { sessionId: "s", position: 0, launchRunId: "run-2" }],
    ["a position past the maximum", { sessionId: "s", position: 257, launchRunId: "run-1", previousRunId: "run-0" }],
    ["a fractional position", { sessionId: "s", position: 1.5, launchRunId: "run-1", previousRunId: "run-0" }],
    ["an unsafe session id", { sessionId: "../x", position: 1, launchRunId: "run-2" }],
  ])("refuses %s", (_label, session) => {
    expect(() => validateBg3SessionTarget(arm(session as Bg3TestArm["session"]))).toThrow();
  });

  it("lets only a runtime arm ask for the reuse of its loaded world", () => {
    const session = { sessionId: "s", position: 1, launchRunId: "run-2" };
    expect(() => validateBg3SessionTarget(arm({ ...session, reuseWorld: true }))).not.toThrow();
    expect(() => validateBg3SessionTarget(arm({ ...session, reuseWorld: false } as never))).toThrow("Only runtime arms");
    expect(() => validateBg3SessionTarget(arm({ ...session, reuseWorld: true }, {
      mode: "character-creation", savePolicy: "discard-campaign", saveId: "__new_campaign__",
    }))).toThrow("Only runtime arms");
  });

  it("accepts a discarded campaign and refuses one that saves or probes the menu return", () => {
    const creation = (overrides: Record<string, unknown>) => arm(
      { sessionId: "s", position: 1, launchRunId: "run-2" },
      { mode: "character-creation", savePolicy: "discard-campaign", saveId: "__new_campaign__", ...overrides },
    );
    expect(() => validateBg3SessionTarget(creation({}))).not.toThrow();
    expect(() => validateBg3SessionTarget(creation({ savePolicy: "create-test-fixture" }))).toThrow("Only arms that never save");
    expect(() => validateBg3SessionTarget(creation({ menuReturnProbe: true }))).toThrow("Only arms that never save");
  });
});

describe("session reload artifacts", () => {
  const expected = {
    runId: "run-2",
    scenarioId: "core.runtime-smoke",
    createdAtEpochMs: CREATED,
    expiresAtEpochMs: CREATED + 1_000,
    sessionId: "session-run-1",
    previousRunId: "run-1",
    saveId: "harness-fixture__AutoSave_0",
  };
  const ack = {
    schemaVersion: 2,
    runId: "run-2",
    scenarioId: "core.runtime-smoke",
    sessionId: "session-run-1",
    previousRunId: "run-1",
    saveId: "harness-fixture__AutoSave_0",
    status: "reloading",
    acknowledgedAtEpochMs: CREATED + 10,
  };

  it("parses a matching acknowledgement", () => {
    expect(parseBg3SessionReloadAck(JSON.stringify(ack), expected).acknowledgedAtEpochMs).toBe(CREATED + 10);
  });

  it.each([
    ["another save", { saveId: "Other__AutoSave_0" }],
    ["another predecessor", { previousRunId: "run-0" }],
    ["another session", { sessionId: "session-run-9" }],
    ["another status", { status: "done" }],
    ["a time before the arm", { acknowledgedAtEpochMs: CREATED - 1 }],
    ["an extra field", { extra: true }],
  ])("refuses an acknowledgement with %s", (_label, overrides) => {
    expect(() => parseBg3SessionReloadAck(JSON.stringify({ ...ack, ...overrides }), expected)).toThrow();
  });

  it("parses a structured reload error", () => {
    expect(parseBg3SessionReloadError(JSON.stringify({
      schemaVersion: 2, runId: "run-2", scenarioId: "core.runtime-smoke", status: "error",
      error: { code: "reload-call-failed", message: "LoadGame failed" },
    }), expected).error).toEqual({ code: "reload-call-failed", message: "LoadGame failed" });
  });
});
