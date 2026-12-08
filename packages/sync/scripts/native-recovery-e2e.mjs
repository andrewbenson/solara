#!/usr/bin/env node
import assert from "node:assert/strict";
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { launch, sleep } from "../../../scripts/lib/instance.mjs";
import { syncProbe, syncReady } from "./sync-probe.mjs";

const [app, scratch, ...args] = process.argv.slice(2);
const unflushed = args.includes("--unflushed");
const only = args.filter((arg) => arg !== "--unflushed");
if (!app || !scratch) {
  throw new Error("Usage: native-recovery-e2e.mjs <Debug app> <fresh scratch directory> [--unflushed] [boundary ...]");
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
const driver = () => syncProbe(running);
const status = () => driver().ownership();
const sync = () => driver().sync();
const sleepState = (sleeping) => driver().sleep(sleeping);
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
async function start(boundary) {
  running = await launch(resolve(app), {
    data, keepData: true, probe: true, ready: false,
    env: { SOLARA_SYNC_DEFAULT_FOLDER: folder, SOLARA_SYNC_TEST_BOUNDARY: boundary ?? null },
  });
  await syncReady(running, async (sync) => (await sync.run("bookmarkCount", { title: "sync-ready" })).ready);
  assert.ok(Number.isInteger((await status()).cycles), "sleep and boundary probes are available");
}
const containsLocalEdit = async (title) => (await driver().run("bookmarkCount", { title })).count === 1;
const countPublications = async (title) => {
  const { files } = await driver().evidence("default");
  const operations = files.flatMap(({ operations: ops }) => ops).filter(({ key }) => key.startsWith("bm:"));
  const keys = new Set(operations.filter((op) => op.title === title).map(({ key }) => key));
  return operations.filter(({ key }) => keys.has(key)).length;
};
async function edited(step) {
  const title = titleFor(step);
  await driver().run("bookmark", { url: `https://recovery.invalid/${step}`, title });
  assert.equal(await containsLocalEdit(title), true);
  return title;
}

try {
  await start(selected[0]);
  assert.equal((await driver().create()).ok, true);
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
