#!/usr/bin/env node
import assert from "node:assert/strict";
import { mkdirSync, readFileSync } from "node:fs";
import { resolve } from "node:path";
import { evalWithArgs } from "../../../scripts/lib/evalArgs.mjs";
import { launchWithReactNative as launch, sleep } from "../../../scripts/lib/instance.mjs";
import { listSyncFiles } from "./e2e-files.mjs";

const [app, scratch, mode] = process.argv.slice(2);
const fallback = mode === "fallback";
if (!app || !scratch || !["legacy", "native", "fallback"].includes(mode)) {
  throw new Error("Usage: native-handover-e2e.mjs <Debug app> <fresh scratch directory> <legacy|native|fallback>");
}
const startsNative = mode !== "legacy";
const folder = resolve(scratch, "folder");
const data = resolve(scratch, "data");
const host = "https://sync-handover.invalid";
mkdirSync(folder, { recursive: true });

let running;
const start = async (bundle, flag) => {
  running = await launch(resolve(bundle), {
    data,
    probe: true,
    env: { SOLARA_NATIVE_SYNC: flag, SOLARA_SYNC_DEFAULT_FOLDER: folder, SOLARA_TEST_REAUTH: "granted" },
    ready: { timeout: 90_000, test: 'return !!globalThis.acSync && Object.keys(ac.store.getState().windows).length > 0 && !!ac.store.getState().bookmarksReady.default' },
  });
};
const evaluate = (body) => running.eval(body, { timeout: 20_000 });
const poll = async (test, label) => {
  const end = Date.now() + 45_000;
  do {
    if (await evaluate(test)) return;
    await sleep(300);
  } while (Date.now() < end);
  throw new Error(label);
};
const ownership = 'return Promise.resolve(expo.modules.SolaraSyncAdapter.nativeSyncOwnership?.()).then((swift) => ({ js: acSync.ownership?.(), entries: acSync.replicaEntries?.(), swift }));';
const updated = 'return acSync.syncNow().then(() => acSync.useSync.getState().status === "updated");';
const files = () => listSyncFiles(folder).sort();
const metadata = () => JSON.parse(readFileSync(resolve(data, "sync.json"), "utf8"));
const added = (title) => evalWithArgs((title) =>
  Object.values(ac.store.getState().bookmarks.nodes).some((node) => node.title === title), title);
async function assertSelection(label, expected) {
  const selection = await evaluate("return { js: acSync.nativeReplicaSelected(), swift: acSync.native.nativeSyncEnabled() };");
  assert.deepEqual(selection, { js: expected, swift: expected }, `${label} sync selection`);
  console.log(`PASS ${label} selected ${expected ? "Swift" : "JS"} in JS and Swift`);
}

async function edit(title) {
  const before = files().length;
  await evaluate(evalWithArgs((url, title) =>
    ac.bookmarks.addBookmark({ profileId: "default", url, title }).then(() => true), `${host}/${title}`, title));
  const end = Date.now() + 45_000;
  while (Date.now() < end) {
    await evaluate(updated);
    if (files().length > before) return;
    await sleep(300);
  }
  throw new Error("Local edit never published");
}

try {
  await start(app, fallback ? null : startsNative ? "1" : "0");
  if (fallback) await assertSelection("SOLARA_NATIVE_SYNC unset", true);
  assert.equal(await evaluate(`return acSync.turnOnSync(${JSON.stringify(folder)}).then((result) => result.ok === true)`), true);
  await poll(updated, "Initial sync did not finish");
  const swiftReplica = await evaluate('return typeof acSync.native.nativeSyncStarted === "function";');
  if (startsNative) {
    await poll('return expo.modules.SolaraSyncAdapter.nativeSyncOwnership().then((state) => state.completed > 0)', "Swift received no cycle completion");
    await evaluate('return Promise.all(Array.from({length: 12}, () => acSync.syncNow())).then(() => true)');
    const state = await evaluate(ownership);
    assert.deepEqual(state.js, { owner: "native", legacyCycles: 0, timerArmed: false });
    assert.equal(state.swift.claimed, 1);
    assert.ok(state.swift.completed > 0);
    console.log("PASS Swift claimed once and ran cycles with the JS scheduler disarmed");
    if (swiftReplica) {
      assert.deepEqual(state.entries, { ordinaryCycles: 0, bootstrapCycles: 0, baselineExtractions: 0 });
      console.log(`PASS JS replica entries under Swift ownership: ${JSON.stringify(state.entries)}`);
    }
  } else {
    const state = await evaluate(ownership);
    if (state.js) {
      assert.equal(state.js.owner, "legacy");
      assert.ok(state.js.legacyCycles > 0);
      assert.equal(state.swift.claimed, 0);
    }
    console.log("PASS legacy owner completed an ordinary cycle");
  }
  await edit("published-before-relaunch");
  await poll(updated, "Sync failed before relaunch");
  if (startsNative) {
    await poll('return expo.modules.SolaraSyncAdapter.nativeSyncOwnership().then((state) => state.checkpoints > 0)', "Swift did not persist a checkpoint");
    console.log("PASS native cycle persisted a checkpoint in the live data folder");
  }
  if (mode === "native") {
    await evaluate("globalThis.__syncHandoverReload = true; ac.reload(); return true;");
    const end = Date.now() + 35_000;
    let reloaded = false;
    while (Date.now() < end && running.alive) {
      reloaded = await running.eval("return globalThis.__syncHandoverReload === undefined && !!globalThis.acSync;", { timeout: 1000 }).catch(() => false);
      if (reloaded) break;
      await sleep(200);
    }
    assert.equal(reloaded, true, "RN did not replace its runtime");
    await poll(updated, "Native sync did not settle after RN reload");
    const rebound = await evaluate(ownership);
    assert.deepEqual(rebound.js, { owner: "native", legacyCycles: 0, timerArmed: false });
    assert.equal(rebound.swift.claimed, 1);
    assert.ok(rebound.swift.completed > 0);
    console.log("PASS RN reload rebound the native owner and completed a cycle");
    if (swiftReplica) {
      await evaluate("return acSync.native.holdNativeSyncRetirement().then(() => { void acSync.stopSync(); return true; });");
      await poll("return acSync.native.nativeSyncOwnership().then((state) => state.retirementHeld);", "Stop did not reach the native folder check");
    } else {
      assert.equal(await evaluate(`
      const native = acSync.native;
      const waitForQuit = () => {
        globalThis.__syncHandoverStopWaiting = true;
        return new Promise((resolve) => setTimeout(() => resolve("ok"), 6500));
      };
      native.chainStatus = waitForQuit;
      if (native.chainStatus !== waitForQuit) return false;
      void acSync.stopSync();
      return true;
    `), true, "The driver could not hold the Stop folder check");
      await poll("return globalThis.__syncHandoverStopWaiting === true;", "Stop did not reach its folder check");
    }
  }
  const quitDeadline = Date.now() + 4_000;
  const quitApproved = async () => {
    if (mode !== "native") return true;
    while (Date.now() < quitDeadline) {
      if (running.output().includes("ACIsolation: released isolated pasteboards")) return true;
      await sleep(50);
    }
    return false;
  };
  const [exit, approved] = await Promise.all([running.quit({ timeout: 20_000 }), quitApproved()]);
  running = null;
  assert.equal(approved, true, "AppKit did not begin termination before the sync quit deadline");
  assert.equal(exit.how, "quit");
  if (mode === "native") console.log("PASS quit completes with Stop waiting on the folder");
  const before = files();
  const saved = metadata();
  assert.equal(saved.enabled, true);

  await start(app, "0");
  if (fallback) await assertSelection("SOLARA_NATIVE_SYNC=0", false);
  await poll(updated, "Legacy owner did not settle after relaunch");
  assert.equal(await evaluate(added("published-before-relaunch")), true);
  const state = await evaluate(ownership);
  if (fallback || state.js) {
    assert.equal(state.js.owner, "legacy");
    assert.ok(state.js.legacyCycles > 0);
    assert.equal(state.swift.claimed, 0);
  }
  await poll(updated, "Second legacy cycle did not finish");
  assert.ok(JSON.stringify(files()) === JSON.stringify(before), "Switch-off relaunch changed the folder file set");
  assert.ok(metadata().deviceId === saved.deviceId, "Relaunch changed the installation");
  console.log("PASS switch-off relaunch retained the installation and bookmark without adding a folder file");
  await edit("published-after-relaunch");
  console.log("PASS legacy owner published a new edit after relaunch");
  if (fallback) {
    assert.equal((await running.quit({ timeout: 20_000 })).how, "quit");
    running = null;
    await start(app, null);
    await assertSelection("SOLARA_NATIVE_SYNC unset again", true);
    await poll(updated, "Swift owner did not settle on its return");
    const returned = await evaluate(ownership);
    assert.deepEqual(returned.js, { owner: "native", legacyCycles: 0, timerArmed: false });
    assert.deepEqual(returned.entries, { ordinaryCycles: 0, bootstrapCycles: 0, baselineExtractions: 0 });
    assert.equal(returned.swift.claimed, 1);
    assert.ok(returned.swift.completed > 0);
    assert.equal(metadata().deviceId, saved.deviceId);
    assert.equal(await evaluate(added("published-before-relaunch")), true);
    assert.equal(await evaluate(added("published-after-relaunch")), true);
    await edit("published-back-on-swift");
    console.log("PASS the return to Swift retained the installation and both bookmarks and published a new edit");
  }
} finally {
  await running?.quit({ timeout: 20_000 });
}
