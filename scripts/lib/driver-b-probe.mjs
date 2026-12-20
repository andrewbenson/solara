import { readFileSync, unlinkSync } from "node:fs";
import { join } from "node:path";
import { sleep } from "./instance.mjs";
import { windowFixture } from "./window-fixture.mjs";

export function driverProbe(app, windowId = "w1") {
  const call = (action, args = {}, options) => app.probe("driver.b", { action, windowId, ...args }, options);
  const mouse = (phase, x, y, count) => call("windowMouse", { phase, x, y, ...(count === undefined ? {} : { count }) });
  const pointer = (x, y) => call("pointer", { x, y });
  return {
    call,
    mouse,
    pointer,
    hit: async (x, y) => (await call("hit", { x, y })).hit,
    state: (options) => app.probe("settings.workspace", { action: "state" }, options),
    switchProfile: (profileId) => app.probe("settings.workspace", { action: "switchProfile", windowId, profileId }),
    window: windowFixture(app, windowId),
    async click(x, y, count = 1) {
      await mouse("down", x, y, count);
      await sleep(30);
      await mouse("up", x, y, count);
      await sleep(60);
    },
    async move(x, y) {
      await pointer(x, y);
      await mouse("moved", x, y);
    },
  };
}

export async function fixtureProbe(app, args, options) {
  const large = ["workspaceSnapshot", "workspaceChanges", "bookmarkProjection", "bookmarkMutations", "bookmarkWriter", "bookmarkTree", "libraryViews",
    "historyQuery", "historyPage", "engineFixture", "fixturePage", "bookmarkFault", "pageDetails"].includes(args.action);
  const result = await app.probe("driver.b", large ? { ...args, largeResult: true } : args, options);
  if (!result.resultFile) return result;
  if (!/^[a-f0-9-]{36}$/i.test(result.resultFile)) throw new Error("Invalid probe response file");
  const path = join(app.data, `probe-result-${result.resultFile}.json`);
  try { return JSON.parse(readFileSync(path, "utf8")); }
  finally { unlinkSync(path); }
}
