#!/usr/bin/env node
import assert from "node:assert/strict";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { evalWithArgs } from "../../../scripts/lib/evalArgs.mjs";
import { launchWithReactNative as launch, sleep } from "../../../scripts/lib/instance.mjs";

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

const evaluate = (value) => running.eval(value, { timeout: 20000 });
const localCount = () => evaluate('return expo.modules.SolaraCEF.listPasswords("").then((result) => result.passwords?.length ?? -1)');
const held = () => evaluate("return acSync.useSync.getState().heldPasswords.default ?? 0");
const requestCycle = () => evaluate("void acSync.syncNow(); return true;");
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
    env: { SOLARA_NATIVE_SYNC: process.env.SOLARA_NATIVE_SYNC ?? "1", SOLARA_SYNC_TEST_SEALED: "1", SOLARA_SYNC_DEFAULT_FOLDER: folder },
    ready: { timeout: 45000, test: 'return !!globalThis.acSync && !!ac.store.getState().bookmarksReady.default' },
  });
  assert.equal(await evaluate("return acSync.sealing()"), true, "native sealed mode is active");
}
async function quit() {
  assert.equal((await running.quit({ timeout: 20000 })).how, "quit");
  running = null;
}
async function removeAll() {
  await evaluate("return acSync.native.simulateNativeSyncSleep(true)");
  await until("no cycle is in flight before the mass edit", () => evaluate("return acSync.native.nativeSyncOwnership().then((s) => s.sleeping && !s.inFlight)"));
  for (let i = 0; i < count; i++) {
    const args = JSON.stringify(["", origin(i), username]);
    assert.equal(await evaluate(`return expo.modules.SolaraCEF.deletePassword(...${args}).then((result) => result.ok === true)`), true, "fixture deletion succeeds");
  }
  await evaluate("return acSync.native.simulateNativeSyncSleep(false)");
}
const publishedKeys = (removed) => evaluate(`
  const doc = acSync.doc();
  return acSync.native.read(doc.folder, "p:" + doc.profiles.default.syncId, []).then((listing) =>
    new Set(listing.files.flatMap(({payload}) => JSON.parse(payload).ops ?? [])
      .filter((op) => (op.v === null) === ${removed} && ${JSON.stringify(keys)}.includes(op.k)).map((op) => op.k)).size);
`);
const publishedRemovals = () => publishedKeys(true);


try {
  await start();
  assert.equal(await evaluate(`return acSync.turnOnSync(${JSON.stringify(folder)}).then((result) => result.ok === true)`), true);
  for (let i = 0; i < count; i++) {
    const args = JSON.stringify(["", origin(i), username, password]);
    assert.equal(await evaluate(`return expo.modules.SolaraCEF.savePassword(...${args}).then((result) => result.ok === true)`), true, "fixture save succeeds");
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
  await until("strict admission rejects malformed legacy ledger", () => evaluate("return acSync.useSync.getState().passwordsError?.includes(\"can't read\") === true"));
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
    return evaluate(evalWithArgs((mark) => acSync.native.readPasswordsWithMark("")
      .then((read) => read?.mark === mark && /^[0-9]+@[0-9]+$/.test(read.mark)), `${saved.L}@${saved.t}`));
  });
  console.log("PASS Swift migrates a live v1 sealed ledger and preserves a malformed ledger byte for byte");

  await removeAll();
  await until("Settings reports the held deletions", async () => await held() === count);
  assert.equal(await publishedRemovals(), 0);
  await evaluate('acSync.resolveHeldPasswords("default", "restore"); return true;');
  await until("Settings Restore restores every login", async () => await localCount() === count && await held() === 0);
  assert.equal(await publishedRemovals(), 0);
  console.log("PASS Settings Restore resolves the native owner's held deletions without publishing them");

  await removeAll();
  await until("Settings reports the second held deletion", async () => await held() === count);
  await evaluate('acSync.resolveHeldPasswords("default", "confirm"); return true;');
  await until("Settings confirmation publishes every deletion", async () => await publishedRemovals() === count && await held() === 0);
  assert.equal(await localCount(), 0);
  console.log("PASS Settings confirmation publishes the native owner's held deletions");
} finally {
  await running?.quit({ timeout: 20000 });
}
