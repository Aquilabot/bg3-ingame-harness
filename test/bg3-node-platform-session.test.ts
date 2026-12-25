import { describe, expect, it } from "vitest";
import { mkdtemp, readFile, readdir } from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import { createNodeBg3TestPlatform } from "../src/node-platform.js";
import type { Bg3SessionRecord } from "../src/platform.js";
import type { Bg3TestArm } from "../src/protocol.js";
import { FIXTURE_SAVE_ID, testPlatformOptions } from "./fixtures.js";

const CREATED = Date.parse("2026-10-24T12:00:00.000Z");

function laterArm(): Bg3TestArm {
  return {
    schemaVersion: 2,
    runId: "run-2",
    scenarioId: "core.runtime-smoke",
    mode: "runtime",
    saveId: FIXTURE_SAVE_ID,
    savePolicy: "never",
    requiredAssertionIds: ["host-entity", "host-party-member"],
    createdAt: new Date(CREATED).toISOString(),
    expiresAt: new Date(CREATED + 360_000).toISOString(),
    createdAtEpochMs: CREATED,
    expiresAtEpochMs: CREATED + 360_000,
    timeoutMs: 360_000,
    session: { sessionId: "session-run-1", position: 2, launchRunId: "run-1", previousRunId: "run-1" },
  };
}

async function harnessFiles(userRoot: string): Promise<string[]> {
  const harnessRoot = path.join(
    userRoot, ".local", "share", "Steam", "steamapps", "compatdata", "1086940", "pfx", "drive_c",
    "users", "steamuser", "AppData", "Local", "Larian Studios", "Baldur's Gate 3",
    "Script Extender", "BG3InGameHarness", "TestHarness",
  );
  try {
    return await readdir(harnessRoot, { recursive: true });
  } catch {
    return [];
  }
}

describe("node platform session methods", () => {
  it("refuses session steps without a live session launch and leaves no arm or lock", async () => {
    const userRoot = await mkdtemp(path.join(os.tmpdir(), "bg3-harness-session-"));
    const platform = createNodeBg3TestPlatform({ ...testPlatformOptions, userRoot, workRoot: userRoot });
    await expect(platform.armSessionRun?.(laterArm())).rejects.toThrow("into the live BG3 session");
    await expect(platform.releaseSessionRun?.("run-1")).rejects.toThrow("not the finished run of the live BG3 session");
    await expect(platform.waitForSessionReload?.("run-2", 1_000)).rejects.toThrow("outside the live BG3 session");
    await expect(platform.waitForSessionReuse?.("run-2", 1_000)).rejects.toThrow("outside the live BG3 session");
    // Cleanup of a run this platform never armed owns nothing.
    await expect(platform.cleanupRun("run-2")).resolves.toBeUndefined();
    expect(await harnessFiles(userRoot)).toEqual([]);
  });

  it("refuses a session arm that does not start at position 1 before taking the lock", async () => {
    const userRoot = await mkdtemp(path.join(os.tmpdir(), "bg3-harness-session-"));
    const platform = createNodeBg3TestPlatform({ ...testPlatformOptions, userRoot, workRoot: userRoot });
    await expect(platform.armRun(laterArm())).rejects.toThrow("starts with exactly one launch run");
    expect(await harnessFiles(userRoot)).toEqual([]);
  });

  it("writes each session record once and never overwrites it", async () => {
    const workRoot = await mkdtemp(path.join(os.tmpdir(), "bg3-harness-session-record-"));
    const platform = createNodeBg3TestPlatform({ ...testPlatformOptions, userRoot: workRoot, workRoot });
    const record: Bg3SessionRecord = {
      schemaVersion: 1,
      sessionId: "session-run-1",
      fixtureId: "baseline",
      saveId: FIXTURE_SAVE_ID,
      display: "headless",
      launchRunId: "run-1",
      startedAt: new Date(CREATED).toISOString(),
      completedAt: new Date(CREATED + 1_000).toISOString(),
      endReason: "completed",
      runs: [{ position: 1, scenarioId: "core.runtime-smoke", status: "passed", runId: "run-1" }],
    };
    await platform.recordSession?.("session-run-1", record);
    const written = path.join(workRoot, ".cache", "bg3-test-sessions", "session-run-1.json");
    expect(JSON.parse(await readFile(written, "utf8"))).toEqual(record);
    await expect(platform.recordSession?.("session-run-1", record)).rejects.toThrow();
    await expect(platform.recordSession?.("../escape", record)).rejects.toThrow();
  });
});
