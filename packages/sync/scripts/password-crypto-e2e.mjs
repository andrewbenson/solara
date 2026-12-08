import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync } from "node:fs";
import { resolve } from "node:path";
import { launch, sleep } from "../../../scripts/lib/instance.mjs";
import { syncProbe, syncReady } from "./sync-probe.mjs";

const [app, scratch, format, previousApp] = process.argv.slice(2);
if (!app || !scratch || !["v10", "v11"].includes(format) || (previousApp && format !== "v10")) {
  throw new Error("usage: node packages/sync/scripts/password-crypto-e2e.mjs <Debug app> <fresh scratch> <v10|v11> [<157 Debug app>]");
}

const devIdentity = "network.benson.solara.dev";
for (const binary of [app, previousApp].filter(Boolean)) {
  const identity = execFileSync("/usr/libexec/PlistBuddy", ["-c", "Print CFBundleIdentifier", resolve(binary, "Contents/Info.plist")], { encoding: "utf8" }).trim();
  assert.equal(identity, devIdentity, "a Debug test app must use the dev bundle identifier");
}

const root = resolve(scratch);
mkdirSync(root);
const home = name => resolve(root, name);
const dataDirectory = name => format === "v10" ? resolve(home(name), "Library/Application Support", devIdentity) : home(name);
const data = dataDirectory("A");
const folder = resolve(root, "folder");
mkdirSync(folder);
const database = resolve(data, "Chromium/Default/Login Data");
const origin = "https://sync-crypto.example";
const username = "fixture";
const password = "Pässword 🔑";
const save = (instance, user, secret) => syncProbe(instance).run("savePassword", { origin, username: user, secret });
let launches = 0;
const start = async (name, binary) => {
  const instance = await launch(binary, {
    data: dataDirectory(name),
    log: resolve(root, `${name}-${++launches}.log`),
    keepData: true,
    probe: true,
    ready: false,
    env: {
      CFFIXED_USER_HOME: format === "v10" ? home(name) : undefined,
      TMPDIR: process.env.TMPDIR,
      SOLARA_SYNC_DEFAULT_FOLDER: folder,
      SOLARA_SYNC_REDESIGN: "0",
      SOLARA_TEST_REAUTH: "granted",
    },
  });
  try {
    await syncReady(instance, async (sync) => Number.isInteger((await sync.ownership()).cycles));
    return instance;
  } catch (error) {
    await instance.quit();
    throw error;
  }
};
const sql = (statement, readOnly = true) => execFileSync("sqlite3", [
  ...(readOnly ? ["-readonly"] : []), database, statement,
], { encoding: "utf8" }).trim();

const revealed = async (app) => (await syncProbe(app).run("matchPassword", { origin, username, secret: password })).matches;
const remotePasswords = async (app) => {
  const remote = await syncProbe(app).evidence("default");
  if (remote.pending || remote.damaged) throw new Error("remote password evidence is incomplete");
  return remote.files.filter(({ operations, recordKeys }) => [
    ...operations.map(({ key }) => key), ...recordKeys,
  ].some((key) => key.startsWith("pw:"))).map(({ id }) => id).sort();
};
let browser;
let peer;
try {
  browser = await start("A", previousApp ?? app);
  assert.equal((await save(browser, username, password)).ok, true, "Chromium saved the fixture");
  await browser.quit();
  browser = undefined;

  assert.equal(sql("SELECT CAST(substr(password_value, 1, 3) AS TEXT) FROM logins WHERE username_value = 'fixture'"), format);
  browser = await start("A", app);

  const local = syncProbe(browser);
  const read = await local.run("passwords", { username, secret: password });
  assert.equal(read.readable && read.matches, true, "the sync reader returns the exact Chromium password");
  assert.equal((await local.create()).ok, true, "source activates sync");
  const words = await local.words();
  peer = await start("B", app);
  assert.equal((await syncProbe(peer).recover(words.join(" "))).ok, true, "peer joins sync");
  const deadline = Date.now() + 30_000;
  let arrived = false;
  while (Date.now() < deadline && !arrived) {
    await syncProbe(browser).sync();
    await syncProbe(peer).sync();
    arrived = await revealed(peer);
    if (!arrived) await sleep(300);
  }
  assert.equal(arrived, true, "the peer receives the exact password");
  console.log(`PASS ${format} ${previousApp ? "upgraded" : "fresh"} password syncs to a peer`);

  const before = await remotePasswords(peer);
  assert.ok(before.length, "the synced password appears in the remote journal");
  await browser.quit();
  browser = undefined;

  sql("UPDATE logins SET password_value = X'756e7265616461626c65' WHERE username_value = 'fixture'", false);
  browser = await start("A", app);
  const failure = await syncProbe(browser).run("passwords", { username, secret: password });
  assert.equal(failure.readable, false, "the sync reader refuses an unreadable row");
  assert.equal(failure.mark, null, "the unreadable row has no readable mark");
  assert.equal((await save(browser, "pending-fixture", "NeverUploaded-Pässword")).ok, true, "Chromium saved a second, decryptable row");
  await syncProbe(browser).sync();
  await syncProbe(peer).sync();
  assert.equal(await revealed(peer), true, "an unreadable row leaves the peer's password intact");
  assert.deepEqual(await remotePasswords(peer), before, "no remote password files were added or removed");
  console.log("PASS an unreadable row pauses password sync without remote uploads or deletions");
} finally {
  await Promise.all([browser?.quit(), peer?.quit()]);
}
