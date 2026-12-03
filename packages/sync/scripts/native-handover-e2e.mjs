#!/usr/bin/env node
import assert from "node:assert/strict";
import { mkdirSync, readFileSync } from "node:fs";
import { resolve } from "node:path";
import { launch, sleep } from "../../../scripts/lib/instance.mjs";
import { listSyncFiles } from "./e2e-files.mjs";

const [app, scratch, mode] = process.argv.slice(2);
if (!app || !scratch || !["legacy", "native"].includes(mode)) {
  throw new Error("Usage: native-handover-e2e.mjs <Debug app> <fresh scratch directory> <legacy|native>");
}
const folder = resolve(scratch, "folder");
const data = resolve(scratch, "data");
const host = "https://sync-handover.invalid";
mkdirSync(folder, { recursive: true });

let running;
const start = async (flag) => {
  running = await launch(resolve(app), {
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
const ownership = 'return Promise.resolve(expo.modules.SolaraSyncAdapter.nativeSyncOwnership?.()).then((swift) => ({ js: acSync.ownership?.(), swift }));';
const updated = 'return acSync.syncNow().then(() => acSync.useSync.getState().status === "updated");';
const files = () => listSyncFiles(folder).sort();
const metadata = () => JSON.parse(readFileSync(resolve(data, "sync.json"), "utf8"));
const added = (title) => `return Object.values(ac.store.getState().bookmarks.nodes).some((n) => n.title === ${JSON.stringify(title)})`;
async function edit(title) {
  const before = files().length;
  await evaluate(`return ac.bookmarks.addBookmark({ profileId: "default", url: "${host}/${title}", title: "${title}" }).then(() => true);`);
  const end = Date.now() + 45_000;
  while (Date.now() < end) {
    await evaluate(updated);
    if (files().length > before) return;
    await sleep(300);
  }
  throw new Error("Local edit never published");
}

try {
  await start(mode === "native" ? "1" : "0");
  assert.equal(await evaluate(`return acSync.turnOnSync(${JSON.stringify(folder)}).then((result) => result.ok === true)`), true);
  await poll(updated, "Initial sync did not finish");
  if (mode === "native") {
    await poll('return expo.modules.SolaraSyncAdapter.nativeSyncOwnership().then((state) => state.completed > 0)', "Swift received no cycle completion");
    await evaluate('return Promise.all(Array.from({length: 12}, () => acSync.syncNow())).then(() => true)');
    const state = await evaluate(ownership);
    assert.deepEqual(state.js, { owner: "native", legacyCycles: 0, timerArmed: false });
    assert.equal(state.swift.claimed, 1);
    assert.ok(state.swift.completed > 0);
    console.log("PASS Swift claimed once and ran cycles with the JS scheduler disarmed");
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
  if (mode === "native") {
    await poll('return expo.modules.SolaraSyncAdapter.nativeSyncOwnership().then((state) => state.checkpoints > 0)', "Swift did not persist a checkpoint");
    console.log("PASS native cycle persisted a checkpoint in the live data folder");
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
  }
  const exit = await running.quit({ timeout: 20_000 });
  running = null;
  assert.equal(exit.how, "quit");
  const before = files();
  const saved = metadata();
  assert.equal(saved.enabled, true);

  await start("0");
  await poll(updated, "Legacy owner did not settle after relaunch");
  assert.equal(await evaluate(added("published-before-relaunch")), true);
  const state = await evaluate(ownership);
  if (state.js) {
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
} finally {
  await running?.quit({ timeout: 20_000 });
}
