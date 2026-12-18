#!/usr/bin/env node
import assert from "node:assert/strict";
import { mkdirSync, readFileSync } from "node:fs";
import { resolve } from "node:path";
import { launch, sleep } from "../../../scripts/lib/instance.mjs";
import { listSyncFiles } from "./e2e-files.mjs";
import { syncProbe, syncReady } from "./sync-probe.mjs";

const [app, scratch, mode = "native"] = process.argv.slice(2);
if (!app || !scratch || mode !== "native") throw new Error("Usage: native-handover-e2e.mjs <Debug app> <fresh scratch directory> [native]");
const folder = resolve(scratch, "folder");
const data = resolve(scratch, "data");
mkdirSync(folder, { recursive: true });
let instance;
const driver = () => syncProbe(instance);
const files = () => listSyncFiles(folder).sort();
const metadata = () => JSON.parse(readFileSync(resolve(data, "sync.json"), "utf8"));

async function until(label, predicate) {
  const deadline = Date.now() + 45000;
  do {
    if (!instance?.alive) throw new Error(`${label}: instance exited`);
    if (await predicate()) return;
    await sleep(250);
  } while (Date.now() < deadline);
  throw new Error(`${label}: timed out`);
}

async function start() {
  instance = await launch(resolve(app), {
    data, probe: true, ready: false, keepData: true, onboarded: true,
    env: { SOLARA_SYNC_DEFAULT_FOLDER: folder, SOLARA_TEST_REAUTH: "granted" },
  });
  await syncReady(instance, async (sync) => (await sync.run("bookmarkCount", { title: "sync-ready" })).ready);
}

async function edit(title) {
  const before = files().length;
  await driver().run("bookmark", { title, url: `https://sync-handover.invalid/${title}` });
  await until("local edit published", async () => {
    await driver().sync();
    return files().length > before;
  });
}

try {
  await start();
  assert.equal((await driver().create()).ok, true);
  await until("Swift completes the initial cycle", async () => (await driver().ownership()).completed > 0);
  await Promise.all(Array.from({ length: 12 }, () => driver().sync()));
  assert.equal((await driver().ownership()).claimed, 1);
  assert.equal((await instance.probe("storeUnavailable.state")).reactNative.factories, 0, "no JS scheduler was created");
  console.log("PASS Swift claimed once and completed cycles without React Native");
  const title = "published-before-relaunch";
  await edit(title);
  await until("Swift persists a checkpoint", async () => (await driver().ownership()).checkpoints > 0);
  console.log("PASS native cycle persisted a checkpoint in the live data folder");

  assert.equal((await driver().run("holdFolderStatus")).ok, true);
  void driver().sync().catch(() => {});
  await until("a cycle waiting on folder status", async () => (await driver().ownership()).folderStatusHeld);
  assert.equal((await driver().run("holdRetirement")).ok, true);
  void driver().run("stop").catch(() => {});
  await until("retirement waiting on the folder", async () => (await driver().ownership()).retirementHeld);
  assert.equal(metadata().enabled, false, "Off commits before the cloud retirement");
  assert.equal((await driver().ownership()).folderStatusHeld, true, "Stop did not wait for the cycle");
  const retiring = instance;
  const quitApproved = async () => {
    const deadline = Date.now() + 4000;
    while (Date.now() < deadline) {
      if (retiring.output().includes("ACIsolation: released isolated pasteboards")) return true;
      await sleep(50);
    }
    return false;
  };
  const [exit, approved] = await Promise.all([retiring.quit({ timeout: 20000 }), quitApproved()]);
  instance = null;
  assert.equal(approved, true, "AppKit began termination before the sync quit deadline");
  assert.equal(exit.how, "quit");
  console.log("PASS quit completes with native retirement waiting on the folder");

  const before = files();
  await start();
  assert.equal(metadata().enabled, false);
  assert.equal((await driver().run("bookmarkCount", { title })).count, 1);
  assert.deepEqual(files(), before, "relaunch does not publish while Off");
  console.log("PASS native relaunch retained Off and the local bookmark");
} finally {
  await instance?.quit({ timeout: 20000 });
}
