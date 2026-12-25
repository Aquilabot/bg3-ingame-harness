import { describe, expect, it } from "vitest";
import { countBg3SaveLoads, inspectBg3SaveLoad } from "../src/network-log.js";

const saveId = "harness-fixture__AutoSave_0";

function completedLoad(requestedSaveId = saveId): string {
  return [
    `ServerLoadProtocol: Load savegame request: ${requestedSaveId}`,
    "ServerLoadProtocol: Level Starting",
    "SERVER STATE SWAP - from: Sync, to: Running",
    "CLIENT STATE SWAP - from: PrepareRunning, to: Running",
  ].join("\n");
}

describe("BG3 network log save verification", () => {
  it("accepts an ordered server and client transition for the exact save", () => {
    expect(inspectBg3SaveLoad(completedLoad(), saveId)).toEqual({
      loaded: true,
    });
  });

  it("waits for the client even after the server reaches Running", () => {
    const contents = completedLoad().replace(
      "CLIENT STATE SWAP - from: PrepareRunning, to: Running",
      "CLIENT STATE SWAP - from: StopLoading, to: PrepareRunning",
    );

    expect(inspectBg3SaveLoad(contents, saveId)).toEqual({
      loaded: false,
    });
  });

  it("does not reuse a client Running transition from before the save request", () => {
    const contents = [
      "CLIENT STATE SWAP - from: PrepareRunning, to: Running",
      `ServerLoadProtocol: Load savegame request: ${saveId}`,
      "ServerLoadProtocol: Level Starting",
      "SERVER STATE SWAP - from: Sync, to: Running",
    ].join("\n");

    expect(inspectBg3SaveLoad(contents, saveId)).toEqual({
      loaded: false,
    });
  });

  it("reports any request for a different save", () => {
    expect(inspectBg3SaveLoad(completedLoad("ProtectedSave"), saveId)).toEqual({
      loaded: false,
      unexpectedSaveId: "ProtectedSave",
    });
  });
});

describe("BG3 network log save load counting", () => {
  it("counts one completed load per in-process reload of the fixture", () => {
    const log = [completedLoad(), "noise", completedLoad(), completedLoad()].join("\n");
    expect(countBg3SaveLoads(log, saveId)).toEqual({ requests: 3, completed: 3, lastCompleted: true });
  });

  it("reports a reload still in progress", () => {
    const log = [completedLoad(), `ServerLoadProtocol: Load savegame request: ${saveId}`, "ServerLoadProtocol: Level Starting"].join("\n");
    expect(countBg3SaveLoads(log, saveId)).toEqual({ requests: 2, completed: 1, lastCompleted: false });
  });

  it("never counts a load that another request interrupted", () => {
    const log = [
      `ServerLoadProtocol: Load savegame request: ${saveId}`,
      "ServerLoadProtocol: Level Starting",
      completedLoad(),
    ].join("\n");
    expect(countBg3SaveLoads(log, saveId)).toEqual({ requests: 2, completed: 1, lastCompleted: true });
  });

  it("reports the first request for another save and does not count it", () => {
    const log = [completedLoad(), completedLoad("AnotherSave__AutoSave_0")].join("\n");
    expect(countBg3SaveLoads(log, saveId)).toEqual({
      requests: 2, completed: 1, lastCompleted: false, unexpectedSaveId: "AnotherSave__AutoSave_0",
    });
  });

  it("requires the client to reach Running after the server", () => {
    const log = [
      `ServerLoadProtocol: Load savegame request: ${saveId}`,
      "CLIENT STATE SWAP - from: PrepareRunning, to: Running",
      "ServerLoadProtocol: Level Starting",
      "SERVER STATE SWAP - from: Sync, to: Running",
    ].join("\n");
    expect(countBg3SaveLoads(log, saveId)).toEqual({ requests: 1, completed: 0, lastCompleted: false });
  });
});
