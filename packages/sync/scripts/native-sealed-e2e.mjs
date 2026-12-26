#!/usr/bin/env node
import assert from "node:assert/strict";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { launch, sleep } from "../../../scripts/lib/instance.mjs";
import { syncProbe, syncReady } from "./sync-probe.mjs";

const [app, scratch] = process.argv.slice(2);
if (!app || !scratch) throw new Error("Usage: native-sealed-e2e.mjs <Debug app> <fresh scratch directory>");
const folder = resolve(scratch, "folder");
const data = resolve(scratch, "data");
const ledgerPath = resolve(data, "sync-pw-ledger.json");
const count = 8;
const origin = (index) => `https://held-${index}.invalid`;
const username = "fixture";
const password = "ledger-fixture-secret";
const keys = Array.from({ length: count }, (_, index) => `pw:${origin(index)}\n${username}`);
let running;
mkdirSync(folder, { recursive: true });

const driver = () => syncProbe(running);
const localCount = async () => (await driver().run("passwordCount")).count;
const held = async () => (await driver().state()).heldPasswords?.find(({ profileId }) => profileId === "default")?.count ?? 0;
const requestCycle = () => driver().sync();
const readLedger = () => JSON.parse(readFileSync(ledgerPath, "utf8"));
const legacyDigest = (site) => {
  const text = `${site}\0${username}\0${password}`;
  let hash = 0x811c9dc5;
  for (const ch of text) hash = Math.imul(hash ^ ch.charCodeAt(0), 0x01000193);
  return `${text.length}.${(hash >>> 0).toString(36)}`;
};
async function until(label, check, timeout = 35000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline && running?.alive) {
    if (await check()) return;
    await requestCycle();
    await sleep(300);
  }
  throw new Error(`${label}: not reached before deadline`);
}
async function start() {
  running = await launch(resolve(app), {
    data, keepData: true, probe: true,
    env: { SOLARA_NATIVE_SYNC: process.env.SOLARA_NATIVE_SYNC ?? "1", SOLARA_SYNC_REDESIGN: "1", SOLARA_SYNC_DEFAULT_FOLDER: folder },
    ready: false,
  });
  await syncReady(running, async (sync) => (await sync.run("bookmarkCount", { title: "sync-ready" })).ready);
  assert.equal((await driver().run("sealed")).sealed, true, "native sealed mode is active");
}
async function quit() {
  assert.equal((await running.quit({ timeout: 20000 })).how, "quit");
  running = null;
}
async function removeAll() {
  await driver().sleep(true);
  await until("no cycle is in flight before the mass edit", async () => {
    const state = await driver().ownership();
    return state.sleeping && !state.inFlight;
  });
  for (let i = 0; i < count; i++) {
    assert.equal((await driver().run("deletePassword", { origin: origin(i), username })).ok, true, "fixture deletion succeeds");
  }
  await driver().sleep(false);
}
const publishedKeys = async (removed) => {
  const listing = await driver().evidence("default");
  return new Set(listing.files.flatMap(({ operations }) => operations)
    .filter((op) => op.deleted === removed && keys.includes(op.key)).map((op) => op.key)).size;
};
const publishedRemovals = () => publishedKeys(true);


try {
  await start();
  assert.equal((await driver().create()).ok, true);
  for (let i = 0; i < count; i++) {
    assert.equal((await driver().run("savePassword", { origin: origin(i), username, secret: password })).ok, true, "fixture save succeeds");
  }
  await until("sealed entries recorded", () => {
    try { return Object.keys(readLedger().profiles[""].keys).length === count; }
    catch (error) { if (error.code === "ENOENT" || error instanceof TypeError) return false; throw error; }
  });
  await until("all sealed entries published", async () => await publishedKeys(false) === count);
  await quit();

  const legacy = readLedger();
  legacy.v = 1;
  for (let i = 0; i < count; i++) legacy.profiles[""].keys[keys[i]].d = [legacyDigest(origin(i))];
  const admitted = JSON.stringify(legacy);
  const malformed = `${admitted} false`;
  writeFileSync(ledgerPath, malformed);

  await start();
  await until("malformed legacy ledger pauses local recovery", async () => {
    const state = await driver().state();
    return state.enabled === true && state.status === "unavailable" &&
      state.error === "Solara couldn’t read this Mac’s saved sync data. Sync is paused and the original data is still on this Mac.";
  });
  assert.ok(readFileSync(ledgerPath, "utf8") === malformed, "malformed legacy bytes are preserved");
  assert.equal(await localCount(), count);
  await quit();

  writeFileSync(ledgerPath, admitted);
  await start();
  await until("Swift migrates the admitted legacy ledger", () => readLedger().v === 2);
  const migrated = readLedger();
  assert.ok(keys.every((key) => {
    const digest = migrated.profiles[""].keys[key]?.d[0];
    return typeof digest === "string" && digest !== "v1:unmatched" && digest !== legacy.profiles[""].keys[key].d[0];
  }), "the legacy digests were resealed");
  assert.equal(await localCount(), count);
  await until("ledger and SQLite agree before the mass edit", () => {
    const saved = readLedger().profiles[""];
    return driver().run("passwords", { username, secret: password })
      .then(({ mark }) => mark === `${saved.L}@${saved.t}` && /^[0-9]+@[0-9]+$/.test(mark));
  });
  console.log("PASS Swift migrates a live v1 sealed ledger and preserves a malformed ledger byte for byte");

  await removeAll();
  await until("Settings reports the held deletions", async () => await held() === count);
  assert.equal(await publishedRemovals(), 0);
  await driver().run("resolveHeld", { restore: true });
  await until("Settings Restore restores every login", async () => await localCount() === count && await held() === 0);
  assert.equal(await publishedRemovals(), 0);
  console.log("PASS Settings Restore resolves the native owner's held deletions without publishing them");

  await removeAll();
  await until("Settings reports the second held deletion", async () => await held() === count);
  await driver().run("resolveHeld", { restore: false });
  await until("Settings confirmation publishes every deletion", async () => await publishedRemovals() === count && await held() === 0);
  assert.equal(await localCount(), 0);
  console.log("PASS Settings confirmation publishes the native owner's held deletions");
} finally {
  await running?.quit({ timeout: 20000 });
}
