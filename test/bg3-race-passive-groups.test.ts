import { describe, expect, it } from "vitest";
import {
  createBg3TestScenarioCatalog,
  isValidBg3RacePassiveGroups,
} from "../src/scenario-catalog.js";
import { testCatalogDefinition, testCatalog } from "./fixtures.js";

// A race may offer several passives at once, for example eight traits from one selector.
// racePassiveGroups names each multi-choice selector by its capacity and the exact ids
// it must hold; racePassiveId keeps the single choice unchanged.
const race = "ce4b7923-bcdd-495c-b2e5-3810bf6dd9b5";
const eight = ["EX_A", "EX_B", "EX_C", "EX_D", "EX_E", "EX_F", "EX_G", "EX_H"];

function catalogWith(extra: Record<string, unknown>) {
  const base = testCatalog.get("example.background-creation")!;
  if (base.launch.kind !== "character-creation") throw new Error("Missing creation fixture");
  const plan = { ...base.launch.creationPlan, ...extra };
  const catalog = createBg3TestScenarioCatalog({ ...testCatalogDefinition, scenarios: [{
    ...base, savePolicy: "create-test-fixture", launch: { kind: "character-creation", creationPlan: plan as never },
  }] });
  return { base, plan, catalog };
}

describe("race passive groups in a creation plan", () => {
  it("accepts one eight-slot group and a second single-slot group, and freezes a deep copy", () => {
    const groups = [{ capacity: 8, passiveIds: [...eight] }, { capacity: 1, passiveIds: ["EX_Extra"] }];
    const { base, catalog } = catalogWith({ raceUuid: race, racePassiveGroups: groups });
    groups[0]!.passiveIds[0] = "changed";
    groups[1]!.capacity = 2;
    const result = catalog.get(base.id)!;
    if (result.launch.kind !== "character-creation") throw new Error("Changed launch kind");
    const copied = result.launch.creationPlan.racePassiveGroups!;
    expect(copied).toEqual([{ capacity: 8, passiveIds: eight }, { capacity: 1, passiveIds: ["EX_Extra"] }]);
    expect(Object.isFrozen(copied)).toBe(true);
    expect(Object.isFrozen(copied[0])).toBe(true);
    expect(Object.isFrozen(copied[0]!.passiveIds)).toBe(true);
  });

  it.each([
    ["no race", { racePassiveGroups: [{ capacity: 8, passiveIds: eight }] }],
    ["empty list", { raceUuid: race, racePassiveGroups: [] }],
    ["three groups", { raceUuid: race, racePassiveGroups: [{ capacity: 1, passiveIds: ["EX_A"] }, { capacity: 2, passiveIds: ["EX_B", "EX_C"] }, { capacity: 3, passiveIds: ["EX_D", "EX_E", "EX_F"] }] }],
    ["short group", { raceUuid: race, racePassiveGroups: [{ capacity: 8, passiveIds: eight.slice(1) }] }],
    ["capacity ten", { raceUuid: race, racePassiveGroups: [{ capacity: 10, passiveIds: [...eight, "EX_I", "EX_J"] }] }],
    ["capacity zero", { raceUuid: race, racePassiveGroups: [{ capacity: 0, passiveIds: [] }] }],
    ["fractional capacity", { raceUuid: race, racePassiveGroups: [{ capacity: 1.5, passiveIds: ["EX_A"] }] }],
    ["duplicate id", { raceUuid: race, racePassiveGroups: [{ capacity: 2, passiveIds: ["EX_A", "EX_A"] }] }],
    ["invalid id", { raceUuid: race, racePassiveGroups: [{ capacity: 1, passiveIds: ["EX-A"] }] }],
    ["same capacity twice", { raceUuid: race, racePassiveGroups: [{ capacity: 1, passiveIds: ["EX_A"] }, { capacity: 1, passiveIds: ["EX_B"] }] }],
    ["id in both groups", { raceUuid: race, racePassiveGroups: [{ capacity: 2, passiveIds: ["EX_A", "EX_B"] }, { capacity: 1, passiveIds: ["EX_A"] }] }],
    ["unknown key", { raceUuid: race, racePassiveGroups: [{ capacity: 1, passiveIds: ["EX_A"], order: 1 }] }],
    ["single and groups together", { raceUuid: race, racePassiveId: "EX_Z", racePassiveGroups: [{ capacity: 1, passiveIds: ["EX_A"] }] }],
  ])("rejects %s", (_label, extra) => {
    expect(() => catalogWith(extra)).toThrow("invalid creation plan");
  });

  it("exposes the same validator the runner uses", () => {
    expect(isValidBg3RacePassiveGroups([{ capacity: 8, passiveIds: eight }])).toBe(true);
    expect(isValidBg3RacePassiveGroups([{ capacity: 8, passiveIds: eight.slice(0, 7) }])).toBe(false);
    expect(isValidBg3RacePassiveGroups("EX_A")).toBe(false);
  });
});
