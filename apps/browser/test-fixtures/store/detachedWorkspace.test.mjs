import assert from "node:assert/strict";
import { test } from "node:test";

let frozen = false;
const commands = [];
globalThis.acTestNativeModules = {
  SolaraStoreAdapter: {
    status: () => ({ active: true, frozen }),
    freeze: () => { frozen = true; return true; },
    readWorkspaceProjection: (keys) => JSON.stringify(Object.fromEntries(keys.map((key) => [key, {}]))),
    readTabProjection: (id) => JSON.stringify({ tab: { id }, live: null, engine: "chromium" }),
    dispatchCommand: (request) => {
      commands.push(JSON.parse(request));
      return JSON.stringify({ rev: commands.length, result: true });
    },
  },
};
const { nativeOwnsWorkspace, nativeWrite, startNativeStore, standDown } = await import("./nativeStore.ts");
const { readWorkspace, readWorkspaceTab } = await import("./workspaceReads.ts");
const { pageReport } = await import("@solara/store");

test("workspace reads and page reports go straight to the native store", () => {
  assert.equal(startNativeStore().active, true);
  assert.deepEqual(readWorkspace("tabs"), { tabs: {} });
  assert.deepEqual(readWorkspaceTab("a"), { id: "a" });
  assert.equal(pageReport("a", { type: "gone", generation: "page" }).result, true);
  assert.deepEqual(commands, [{ name: "pageReport", args: ["a", { type: "gone", generation: "page" }] }]);
  standDown();
  assert.equal(nativeOwnsWorkspace(), false);
  assert.equal(nativeWrite({ name: "createWindow", args: [] }), null);
  assert.equal(commands.length, 1);
});
