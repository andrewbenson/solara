#!/usr/bin/env node
import assert from "node:assert/strict";
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { launchWithReactNative as launch, sleep } from "../../../scripts/lib/instance.mjs";

const [app, scratch, ...args] = process.argv.slice(2);
const unflushed = args.includes("--unflushed");
const stableArg = args.find((arg) => arg.startsWith("--stable-app="));
const stableApp = stableArg?.slice("--stable-app=".length);
const only = args.filter((arg) => arg !== "--unflushed" && arg !== stableArg);
if (!app || !scratch || stableApp === "") {
  throw new Error("Usage: native-recovery-e2e.mjs <Debug app> <fresh scratch directory> [--stable-app=<app run with SOLARA_NATIVE_SYNC=0>] [--unflushed] [boundary ...]");
}
const boundaries = [
  "journalStaged", "journalPublished", "prepared", "stateWritten", "metadataWritten", "checkpointFinished",
  "beforeJournalPrune", "journalPruned",
];
assert.ok(only.every((step) => boundaries.includes(step)));
const selected = only.length ? only : boundaries;
const folder = resolve(scratch, "folder");
const data = resolve(scratch, "data");
const marker = resolve(data, "sync-test-reached");
const arm = resolve(data, "sync-test-arm");
const chromiumBookmarks = resolve(data, "Chromium", "Default", "Bookmarks");
let running;
mkdirSync(folder, { recursive: true });
const evaluate = (body, timeout = 5000) => running.eval(body, { timeout });
const status = () => evaluate("return acSync.native.nativeSyncOwnership()");
const sync = () => evaluate("void acSync.syncNow(); return true;");
const sleepState = (asleep) => evaluate(`return acSync.native.simulateNativeSyncSleep(${asleep}).then(() => true)`);
const titleFor = (step) => `recovery-fixture-${step}`;

async function until(label, condition, timeout = 22000, alive = true) {
  const deadline = Date.now() + timeout;
  do {
    if (alive && !running?.alive) throw new Error(`${label}: test process exited`);
    if (await condition()) return;
    await sleep(150);
  } while (Date.now() < deadline);
  throw new Error(`${label}: deadline`);
}
async function start(boundary, stable = false) {
  const bundle = resolve(stable ? stableApp : app);
  const bundled = existsSync(resolve(bundle, "Contents/Resources/main.jsbundle"));
  running = await launch(bundle, {
    data, keepData: true, probe: true,
    ...(bundled ? { js: "none" } : {}),
    env: {
      TMPDIR: process.env.TMPDIR,
      SOLARA_NATIVE_SYNC: stable ? "0" : stableApp ? null : process.env.SOLARA_NATIVE_SYNC ?? "1",
      SOLARA_SYNC_DEFAULT_FOLDER: folder,
      SOLARA_SYNC_TEST_BOUNDARY: boundary ?? null,
    },
    ready: { timeout: 45000, test: 'return !!globalThis.acSync && !!ac.store.getState().bookmarksReady.default' },
  });
  if (stableApp) {
    const selection = await evaluate("return [acSync.nativeReplicaSelected(), acSync.native.nativeSyncEnabled()];");
    assert.deepEqual(selection, [!stable, !stable], stable ? "SOLARA_NATIVE_SYNC=0 selects JS" : "an unset SOLARA_NATIVE_SYNC selects Swift");
  }
  if (!stable) {
    assert.equal(await evaluate('return typeof acSync.native.simulateNativeSyncSleep === "function"'), true, "sleep and boundary probes are available");
  }
}
const containsLocalEdit = (title) => evaluate(`
  const snapshot = expo.modules.SolaraSettings.bookmarkWriterSnapshot("default");
  return snapshot.ready && Object.values(JSON.parse(snapshot.document).nodes).filter((n) => n.title === ${JSON.stringify(title)}).length === 1;
`);
const countPublications = (title) => evaluate(`
  const doc = acSync.doc();
  const id = doc.profiles.default?.syncId;
  if (!id) return 0;
  return acSync.native.read(doc.folder, "p:" + id, []).then(({ files }) => {
    const ops = files.flatMap(({ payload }) => JSON.parse(payload).ops ?? []).filter((op) => op.k.startsWith("bm:"));
    const keys = new Set(ops.filter((op) => op.v?.t === ${JSON.stringify(title)}).map((op) => op.k));
    return ops.filter((op) => keys.has(op.k)).length;
  });
`);
async function edited(step) {
  const title = titleFor(step);
  await evaluate(`return ac.bookmarks.addBookmark({ profileId: "default", url: "https://recovery.invalid/${step}", title: ${JSON.stringify(title)} }).then(() => true);`);
  assert.equal(await containsLocalEdit(title), true);
  return title;
}

try {
  await start(selected[0]);
  assert.equal(await evaluate(`return acSync.turnOnSync(${JSON.stringify(folder)}).then((result) => result.ok === true)`, 20000), true);
  await until("initial checkpoint", async () => (await status()).completed > 0);
  for (const [index, boundary] of selected.entries()) {
    await sleepState(true);
    await until("sleep quiesces the owner", async () => {
      const state = await status();
      return state.sleeping && !state.inFlight;
    });
    const cycles = (await status()).cycles;
    const title = await edited(boundary);
    if (!unflushed) {
      await until("Chromium saves the source bookmark", () => {
        try { return readFileSync(chromiumBookmarks, "utf8").includes(title); }
        catch (error) { if (error.code === "ENOENT") return false; throw error; }
      });
    }
    await sync();
    await sleep(900);
    assert.equal((await status()).cycles, cycles, "Sync Now must not start a cycle during sleep");
    assert.equal(await countPublications(title), 0, "the folder must not receive the edit during sleep");
    if (index === 0) console.log("PASS simulated sleep holds sync and the local edit");

    rmSync(marker, { force: true });
    writeFileSync(arm, "");
    void sleepState(false).catch(() => {});
    await until(boundary, () => existsSync(marker) && readFileSync(marker, "utf8") === boundary);
    running.kill("SIGKILL");
    await until("killed process exits", () => !running.alive, 5000, false);
    await running.quit({ timeout: 1000 });
    running = null;

    if (stableApp) {
      await start(undefined, true);
      const legacyCycles = () => evaluate("return acSync.replicaEntries().ordinaryCycles;");
      await until(`${boundary} recovered with JS sync`, async () => {
        await sync();
        return await legacyCycles() > 0 && await containsLocalEdit(title) && await countPublications(title) > 0;
      });
      const syncedAt = () => evaluate("return acSync.doc().lastSyncedAt ?? 0;");
      const before = await syncedAt();
      await until("second JS cycle", async () => {
        await sync();
        return await syncedAt() > before && await evaluate('return acSync.useSync.getState().status === "updated";');
      });
      assert.equal(await containsLocalEdit(title), true);
      assert.equal(await countPublications(title), 1, "JS preserved exactly one folder publication");
      assert.equal(existsSync(resolve(data, "sync-checkpoint.nns")), false);
      assert.equal((await running.quit({ timeout: 20_000 })).how, "quit");
      running = null;
      console.log(`PASS ${boundary}: SIGKILL then stable JS retained one local edit and one publication`);
      if (selected[index + 1]) await start(selected[index + 1]);
      continue;
    }

    await start(selected[index + 1]);
    await until(`${boundary} recovered and checkpointed`, async () => (await status()).completed > 0 && await countPublications(title) > 0);
    await until("the native bookmark view restores the edit", () => containsLocalEdit(title));
    const before = (await status()).completed;
    await sync();
    await until("second checkpoint", async () => (await status()).completed > before);
    assert.equal(await countPublications(title), 1, "the edit has exactly one folder publication");
    assert.equal(existsSync(resolve(data, "sync-checkpoint.nns")), false);
    console.log(`PASS ${boundary}: SIGKILL and relaunch retained the local edit and one publication`);
  }
} finally {
  await running?.quit({ timeout: 20000 });
}
