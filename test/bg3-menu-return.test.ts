import { describe, expect, it } from "vitest";
import { followMenuReturn } from "../src/menu-return.js";
import { Bg3TestTimeoutError, Bg3UnsafeStateError } from "../src/platform.js";
import { Bg3TestProtocolError } from "../src/protocol.js";

const arm = { runId: "run-return", scenarioId: "example.background-discard" };
const written = (status: string, details: Record<string, unknown> = {}) =>
  JSON.stringify({ schemaVersion: 2, ...arm, status, observedAtEpochMs: 1500, details });

/** Each frame is what the game has on disk between two polls of the runner. */
function follow(frames: Record<string, string>[], options: { exitsAt?: number; timeoutMs?: number } = {}) {
  const stages: string[] = [];
  let frame = 0;
  const done = followMenuReturn(arm, {
    read: async (name) => frames[Math.min(frame, frames.length - 1)]![name.replace(/^menu-return-|\.json$/g, "")],
    assertRunning: async (message) => {
      if (options.exitsAt !== undefined && frame >= options.exitsAt) throw new Bg3UnsafeStateError(message);
    },
    wait: async () => { frame += 1; },
    now: () => frame * 100,
  }, options.timeoutMs ?? 1_000, ({ stage }) => stages.push(stage));
  return { done, stages };
}

const confirming = { confirming: written("confirming") };
const menu = { ...confirming, menu: written("menu") };

describe("menu return probe", () => {
  it("reports each stage once and in order", async () => {
    const run = follow([{}, confirming, confirming, menu, { ...menu, creation: written("creation") }]);
    await run.done;
    expect(run.stages).toEqual(["confirming", "menu", "creation"]);
  });

  it("waits for a file the game is still writing and refuses one that stays broken", async () => {
    const whole = follow([{ confirming: "" }, { confirming: '{"schema' }, { ...menu, creation: written("creation") }]);
    await whole.done;
    expect(whole.stages).toHaveLength(3);
    await expect(follow([{ confirming: '{"schema' }]).done).rejects.toThrow(Bg3TestProtocolError);
  });

  it("stops at the game's own error, even when a later stage exists", async () => {
    const run = follow([confirming, { ...menu, error: written("error", { code: "autosave-guard-lost" }) }]);
    await expect(run.done).rejects.toThrow('Menu return failed before menu: {"code":"autosave-guard-lost"}');
    expect(run.stages).toEqual(["confirming"]);
  });

  it("fails on the deadline and on a closed game", async () => {
    await expect(follow([confirming]).done).rejects.toThrow(Bg3TestTimeoutError);
    await expect(follow([confirming], { exitsAt: 2 }).done).rejects.toThrow("BG3 exited before the menu return stage menu");
  });
});
