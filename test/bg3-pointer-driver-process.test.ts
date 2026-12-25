import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { afterEach, describe, expect, it } from "vitest";
import { createBg3PointerDriver } from "../src/pointer-driver.js";
import type { Bg3PointerRequest } from "../src/pointer.js";

const roots: string[] = [];
afterEach(() => { for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true }); });

/** The driver starts <root>/pointer/bg3-pointer.py, here a real process with the given body. */
function driverOf(body: string) {
  const root = mkdtempSync(path.join(tmpdir(), "harness-pointer-"));
  roots.push(root);
  mkdirSync(path.join(root, "pointer"));
  writeFileSync(path.join(root, "pointer/bg3-pointer.py"), `import json, os, signal, sys, time
def say(text): print(text, file=sys.stderr, flush=True)
${body}
`);
  return createBg3PointerDriver({ packageRoot: root, runDirectory: root,
    processIdentity: { pid: 1, startTimeTicks: "1" }, saveId: "harness-fixture__AutoSave_0",
    scenarioId: "example.pointer-preview",
    policy: { operation: "cast-target", spellId: "Target_Example_Spell", steps: ["example-cast"] } });
}
const request = (budgetMs: number): Bg3PointerRequest => ({
  schemaVersion: 2, runId: "run-example", scenarioId: "example.pointer-preview", stepId: "example-cast",
  sequence: 1, operation: "cast-target", casterUuid: "a", targetUuid: "b", spellId: "Target_Example_Spell",
  castGuid: "c", phase: "hover", targetLabel: "HNXABCDEFGH", viewport: [2560, 1440],
  observedAtEpochMs: Date.now(), expiresAtEpochMs: Date.now() + budgetMs, entries: [],
});
const alive = (pid: number) => { try { process.kill(pid, 0); return true; } catch { return false; } };

describe("native pointer helper process", () => {
  it("ends a helper that ignores its termination and names where it stopped", async () => {
    const driver = driverOf(`signal.signal(signal.SIGTERM, signal.SIG_IGN)
sys.stdin.readline()
say(f"stuck in {os.getpid()}")
while True: time.sleep(1)`);
    const error = String(await driver.move(request(1500)).catch((reason: unknown) => reason));
    expect(error).toMatch(/no answer to example-cast hover in \d+ ms; last stage: stuck in \d+/);
    const pid = Number(/stuck in (\d+)/.exec(error)?.[1]);
    expect(alive(pid)).toBe(true);
    await driver.close();
    expect(alive(pid)).toBe(false);
  }, 15_000);

  it("reports the cause that the helper answers before its deadline", async () => {
    const driver = driverOf(`message = json.loads(sys.stdin.readline())
time.sleep(max(0, message["deadlineEpochMs"] / 1000 - time.time()))
print(json.dumps({"id": message["id"], "ok": False, "error": "Target label was not read in 9 frames"}), flush=True)`);
    await expect(driver.move(request(1500))).rejects.toThrow("Target label was not read in 9 frames");
    await driver.close();
  }, 15_000);
});
