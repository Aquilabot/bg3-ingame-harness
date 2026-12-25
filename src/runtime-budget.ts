import type { Bg3TestScenario } from "./scenario-catalog.js";

// A run's clock starts before BG3 does, so the first run of a launch also pays for starting the
// game and loading the save. Fourteen launches measured on one PC took 82 to 154 seconds, which left a
// scenario of two minutes with nothing. The runners add this allowance to that run and only to
// it: a later run of the session only reloads the save, in about 32 seconds.
export const RUNTIME_LAUNCH_MS = 180_000;

/** The whole clock of the run that starts BG3. A creation scenario counts its launch itself. */
export function launchRunTimeoutMs(scenario: Pick<Bg3TestScenario, "timeoutMs" | "launch">): number {
  return scenario.launch.kind === "runtime" ? scenario.timeoutMs + RUNTIME_LAUNCH_MS : scenario.timeoutMs;
}
