#!/usr/bin/env node
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { hash } from "node:crypto";
import fs from "node:fs";
import { resolve } from "node:path";
import { launch, sleep } from "../../../scripts/lib/instance.mjs";
import { listSyncFiles } from "./e2e-files.mjs";
import { syncProbe } from "./sync-probe.mjs";
import { syncSuiteReady } from "./sync-suite.mjs";

const HELP = `password-replace-e2e: a password changed on one Mac updates that site's saved login in place on the other.

  node packages/sync/scripts/password-replace-e2e.mjs <Debug app> <fresh scratch dir> [--sealed]

Two hidden instances, each with its own notes on three logins; two of them, www and apex, show as one group.
--sealed runs both with SOLARA_SYNC_REDESIGN=1 and checks the password ledger too.`;
const [binary, scratch] = process.argv.slice(2).filter((arg) => !arg.startsWith("-"));
if (!binary || !scratch) {
  console.log(HELP);
  process.exit(process.argv.includes("--help") || process.argv.includes("-h") ? 0 : 1);
}
const sealed = process.argv.includes("--sealed");
const app = resolve(binary);
assert.equal(execFileSync("/usr/libexec/PlistBuddy", ["-c", "Print CFBundleIdentifier", resolve(app, "Contents/Info.plist")],
  { encoding: "utf8", timeout: 5000 }).trim(), "network.benson.solara.dev");
fs.mkdirSync(resolve(scratch));
const root = fs.realpathSync(scratch);
const folder = resolve(root, "folder");
fs.mkdirSync(folder);
const peers = ["A", "B"];
const running = {}, suite = {}, driver = {}, notes = {};
const data = name => resolve(root, name);
const ledger = name => resolve(data(name), "sync-pw-ledger.json");
const gate = resolve(data("B"), "hold-replacement");
const username = "fixture";
const single = "https://solo.example", apex = "https://paired.example", www = "https://www.paired.example";
const sites = [single, apex, www];
const initial = origin => origin === single ? "solo-initial" : "shared-initial";
const note = (name, origin) => "local-note-" + name + "-" + sites.indexOf(origin);
const digest = bytes => hash("sha256", bytes, "hex");
const sql = (name, query, write = false) => {
  if (write) assert.ok(!running[name]);
  const live = resolve(data(name), "Chromium/Default/Login Data");
  if (write || !running[name]) return execFileSync("/usr/bin/sqlite3", [live, query], { encoding: "utf8", timeout: 5000 }).trim();
  const copy = fs.mkdtempSync(resolve(root, "read-"));
  for (const suffix of ["", "-journal", "-wal"]) {
    if (fs.existsSync(live + suffix)) fs.copyFileSync(live + suffix, resolve(copy, "logins" + suffix));
  }
  return execFileSync("/usr/bin/sqlite3", [resolve(copy, "logins"), query], { encoding: "utf8", timeout: 5000 }).trim();
};
const rows = name => sql(name, "SELECT signon_realm,username_value,l.id,l.date_created,n.key,hex(n.value),n.date_created FROM logins l JOIN password_notes n ON l.id=n.parent_id ORDER BY signon_realm");
function checkNotes(name) {
  assert.equal(digest(rows(name)), notes[name], name + " retained every note on its original row");
  assert.equal(sql(name, "SELECT count(*) FROM logins"), "3");
}
async function start(name) {
  running[name] = await launch(app, {
    data: data(name), keepData: true, onboarded: true, ready: false, probe: true,
    env: { SOLARA_SYNC_DEFAULT_FOLDER: folder, SOLARA_TEST_REAUTH: "granted", SOLARA_SYNC_REPLACE_FIXTURE: "1",
      SOLARA_SYNC_REDESIGN: sealed ? "1" : null, SOLARA_REACT_NATIVE: null },
  });
  suite[name] = await syncSuiteReady(running[name]);
  driver[name] = syncProbe(running[name]);
}
async function stop(name) {
  assert.equal((await running[name].quit({ timeout: 20000 })).how, "quit");
  delete running[name];
}
async function until(label, test, sync = true, timeout = 90000) {
  const end = Date.now() + timeout;
  while (Date.now() < end && Object.values(running).every(p => p.alive)) {
    if (await test()) return;
    if (sync) for (const n of peers) await suite[n].sync();
    await sleep(200);
  }
  throw new Error(label);
}
async function edit(name, origin, expected, secret) {
  assert.ok((await suite[name].probe("replacePassword", { origin, username, expected, secret })).ok, name + " edit " + origin);
}
const matches = async (name, origin, secret) => (await driver[name].run("matchPassword", { origin, username, secret })).matches;
async function agree(origin, secret) {
  await until("copies disagree on " + origin, async () => await matches("A", origin, secret) && await matches("B", origin, secret));
  for (const n of peers) checkNotes(n);
}
async function pause(name) {
  assert.ok((await driver[name].sleep(true)).ok);
  await until("did not pause " + name, async () => {
    const state = await driver[name].ownership();
    return state.sleeping && !state.inFlight;
  }, false);
}
async function seed(name) {
  await start(name);
  for (const origin of sites) {
    assert.ok((await suite[name].probe("savePassword", { origin, username, secret: note(name, origin) })).ok);
  }
  await stop(name);
  sql(name, "INSERT INTO password_notes(parent_id,key,value,date_created,confidential) SELECT id,'',password_value,date_created,0 FROM logins", true);
  assert.equal(sql(name, "SELECT count(DISTINCT value) FROM password_notes"), "3");
  notes[name] = digest(rows(name));
  await start(name);
  for (const origin of sites) await edit(name, origin, note(name, origin), initial(origin));
  checkNotes(name);
  await until("www and apex did not group", async () => (await driver[name].run("passwordCount")).count === 2, false);
}
async function snapshot() {
  const saved = [];
  for (const name of peers) {
    checkNotes(name);
    const stored = digest(sql(name, "SELECT id,date_password_modified,hex(password_value) FROM logins ORDER BY id"));
    if (!sealed) {
      saved.push([stored]);
      continue;
    }
    const file = fs.readFileSync(ledger(name));
    const profile = JSON.parse(file).profiles[""];
    const mark = sql(name, "SELECT value FROM meta WHERE key='solara_sync_ledger'");
    assert.equal(mark, profile.L + "@" + profile.t);
    saved.push([mark, digest(file), fs.statSync(ledger(name)).mtimeMs, stored]);
  }
  return [saved, listSyncFiles(folder).sort().map(file => [file, fs.statSync(file).mtimeMs, digest(fs.readFileSync(file))])];
}
try {
  for (const n of peers) await seed(n);
  assert.ok((await suite.A.create()).ok);
  const phrase = (await suite.A.words()).join(" ");
  await suite.A.sync();
  assert.ok((await suite.B.recover(phrase)).ok);
  for (const origin of [single, apex]) await agree(origin, initial(origin));
  for (let i = 0; i < 3; ++i) for (const n of peers) await suite[n].sync();
  if (sealed) await until("initial ledger agreement", async () => peers.every(n => {
    if (!fs.existsSync(ledger(n))) return false;
    const keys = JSON.parse(fs.readFileSync(ledger(n))).profiles?.[""]?.keys;
    return sites.every(o => keys?.["pw:" + o + "\n" + username]);
  }));
  await edit("A", single, initial(single), "solo-next");
  await agree(single, "solo-next");
  assert.equal((await driver.B.run("passwordCount")).count, 2);
  await edit("A", www, initial(www), "www-next");
  await agree(www, "www-next");
  await agree(apex, initial(apex));
  console.log("PASS single and grouped replacements preserve local notes and the other realm");
  for (const n of peers) await pause(n);
  await edit("A", single, "solo-next", "concurrent-A");
  await sleep(1100);
  await edit("B", single, "solo-next", "concurrent-B");
  for (const n of peers) await driver[n].sleep(false);
  await agree(single, "concurrent-B");
  console.log("PASS later concurrent edit wins");
  await pause("B");
  fs.writeFileSync(gate, "");
  await edit("A", single, "concurrent-B", "incoming-A");
  await suite.A.sync();
  await driver.B.sleep(false);
  const cycle = suite.B.sync();
  try {
    await until("B did not enter replacement", () => fs.existsSync(gate + ".ready"), false, 30000);
    await edit("B", single, "concurrent-B", "intervening-B");
  } finally {
    fs.rmSync(gate, { force: true });
    await cycle;
  }
  await stop("B");
  await start("B");
  await agree(single, "intervening-B");
  await agree(www, "www-next");
  await agree(apex, initial(apex));
  console.log("PASS intervening edit survives immediate restart and converges");
  for (let i = 0; i < 3; ++i) for (const n of peers) await suite[n].sync();
  const before = await snapshot();
  await sleep(32000);
  for (const n of peers) await suite[n].sync();
  assert.deepEqual(await snapshot(), before);
  console.log("PASS idle stores, marks, ledgers and folder files stay unchanged");
} finally {
  fs.rmSync(gate, { force: true });
  await Promise.all(Object.values(running).map(instance => instance.quit()));
}
