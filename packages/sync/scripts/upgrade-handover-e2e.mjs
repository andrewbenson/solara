#!/usr/bin/env node
import assert from "node:assert/strict";
import { chmodSync, mkdirSync, readFileSync, readdirSync, renameSync, rmSync, statSync, unlinkSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { join, resolve } from "node:path";
import { misnamedFixtureBatch } from "./local-sync-fixture.mjs";
import { credential, syncSuiteReady } from "./sync-suite.mjs";
import { launch, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const options = args.filter((arg) => arg.startsWith("--"));
const [sourceApp, upgradedApp, scratch] = args.filter((arg) => !arg.startsWith("--"));
const passwords = !options.includes("--no-passwords");
const sealedRepair = options.includes("--sealed-repair");
const refusedDowngrade = options.includes("--expect-downgrade-refused");
if (!sourceApp || !upgradedApp || !scratch || options.some((option) => !["--no-passwords", "--expect-downgrade-refused", "--sealed-repair"].includes(option))) {
  console.log(`usage: upgrade-handover-e2e.mjs <source Debug app> <upgraded Debug app> <fresh scratch directory> [--no-passwords] [--expect-downgrade-refused] [--sealed-repair]

Two hidden Swift peers share a scratch folder. A quits with unpublished edits while the folder is read-only.
The upgraded app takes ownership of A's durable journal, publishes each pending edit once and merges B's edits.
The test also exercises the other peer's upgrade, bidirectional edits, and recovery from absent local state and authenticated misnamed batches.
Use --expect-downgrade-refused with the segmented build first and the older build second.`);
  process.exit(args.includes("--help") ? 0 : 2);
}
mkdirSync(scratch);
const folder = resolve(scratch, "folder");
mkdirSync(folder);
const peer = {};
const server = createServer((req, res) => {
  res.writeHead(200, { "Content-Type": "text/html" }).end("<title>Handover fixture</title>");
});
const listen = Promise.withResolvers();
server.once("error", listen.reject);
server.listen(0, "127.0.0.1", listen.resolve);
await listen.promise;

const local = `http://127.0.0.1:${server.address().port}`;
const openURL = (name) => `${local}/open-${name}`;
const pinURL = `${local}/pinned`;
const historyURLs = [`${local}/history`];
const login = { origin: "https://handover.invalid", username: "synthetic-user", password: "synthetic-password" };
const theme = {
  stops: [
    { x: 0.2, y: 0.3, color: { r: 0.3, g: 0.75, b: 0.45, a: 1 } },
    { x: 0.8, y: 0.7, color: { r: 0.85, g: 0.3, b: 0.65, a: 1 } },
  ],
  intensity: 0.8, mode: "auto", grain: 0.4, texture: "grain", translucency: 1,
};
const js = JSON.stringify;
const drivers = {};
const client = (name) => drivers[name];
const title = (mark) => `Handover fixture ${mark}`;
const bookmarkURL = (mark) => `${local}/bookmark/${encodeURIComponent(mark)}`;
const bookmarks = new Map();
const repairBookmarks = ["after-damage", "pending-before-state-damage", "after-repair"];
const repairParents = new Map();
const expected = { profileName: null, appearance: null, intensity: theme.intensity };

async function start(name, app, env = {}) {
  peer[name] = await launch(resolve(app), {
    data: resolve(scratch, name), keepData: true, probe: true, onboarded: true, ready: false,
    env: { SOLARA_SYNC_DEFAULT_FOLDER: folder, SOLARA_TEST_REAUTH: "granted", ...(sealedRepair ? { SOLARA_SYNC_REDESIGN: "1" } : {}), ...env },
  });
  drivers[name] = await syncSuiteReady(peer[name]);
  assert.equal((await peer[name].probe("storeUnavailable.state")).reactNativeStarted, false);
}

const engine = async (name) => (await peer[name].probe("sync.status")).engine;
const currentDevice = (state) => state.sync.devices?.find(({ current }) => current)?.id;

async function quit(name) {
  assert.equal((await peer[name].quit({ timeout: 20000 })).how, "quit");
  delete peer[name];
  delete drivers[name];
}

async function until(label, condition, sync = true, timeout = 60000) {
  const end = Date.now() + timeout;
  do {
    if (Object.values(peer).some((app) => !app.alive)) throw new Error(`${label}: an app exited`);
    if (sync) await Promise.all(Object.keys(peer).map((name) => client(name).sync()));
    if (await condition()) return;
    await sleep(250);
  } while (Date.now() < end);
  throw new Error(`${label}: deadline`);
}

async function addBookmark(name, mark) {
  bookmarks.set(mark, title(mark));
  return client(name).addBookmark(title(mark), bookmarkURL(mark), repairParents.get(mark));
}

async function nodeId(name, mark) {
  const { nodes } = JSON.parse((await client(name).view()).bookmarks);
  const id = Object.values(nodes).find(({ url }) => url === bookmarkURL(mark))?.id;
  assert.ok(id, `${name} has the fixture bookmark ${mark}`);
  return id;
}

async function renameBookmark(name, mark, next) {
  bookmarks.set(mark, next);
  return client(name).bookmark("updateBookmark", await nodeId(name, mark), { title: next });
}

async function removeBookmark(name, mark) {
  bookmarks.delete(mark);
  return client(name).bookmark("removeBookmark", await nodeId(name, mark));
}

async function visit(name, url) {
  historyURLs.push(url);
  const tab = await client(name).open(url);
  await until(`${name} records the visit to ${url}`, async () => (await client(name).history()).some(({ u }) => u === url), false);
  await client(name).command("closeTab", tab);
}

const loginMatches = async (name) => {
  const values = await client(name).passwords();
  const wanted = credential(login.origin, login.username, login.password);
  return values.length === 1 && values.some(({ origin, username, digest }) => `${origin} ${username} ${digest}` === wanted);
};

const expectedFixture = async (name) => {
  const state = await client(name).view();
  const { nodes } = JSON.parse(state.bookmarks);
  const actual = Object.values(nodes).filter((n) => n.url?.startsWith(local + "/bookmark/"))
    .map(({ title, url }) => `${title} ${url}`).sort();
  const wanted = [...bookmarks].map(([mark, name]) => `${name} ${bookmarkURL(mark)}`).sort();
  const palette = state.profile.theme;
  const near = (left, right) => Math.abs(left - right) < 0.000001;
  const other = name === "A" ? "B" : "A";
  const remote = (state.sync.remoteTabRecords?.default ?? []).filter(({ deviceId }) => deviceId !== currentDevice(state));
  const countURL = (items, url) => items.filter((item) => (item.url ?? item.u) === url).length;
  return {
    status: state.sync.status === "updated" && !state.sync.error,
    bookmarks: js(actual) === js(wanted),
    pins: state.tabs.filter((tab) => tab.pinned && (tab.pinnedUrl || tab.url) === pinURL).length === 1,
    localTabs: countURL(state.tabs.filter(({ pinned }) => !pinned), openURL(name)) === 1,
    remoteTabs: countURL(remote.flatMap(({ tabs }) => tabs), openURL(other)) === 1,
    profileName: expected.profileName === null || state.profile.name === expected.profileName,
    appearance: expected.appearance === null || state.settings.appearance === expected.appearance,
    theme: palette?.mode === theme.mode && palette.texture === theme.texture &&
      ["grain", "translucency"].every((key) => near(palette[key], theme[key])) &&
      near(palette.intensity, expected.intensity) && palette.stops?.length === theme.stops.length &&
      palette.stops.every((stop, index) => {
        const wanted = theme.stops[index];
        return near(stop.x, wanted.x) && near(stop.y, wanted.y) &&
          ["r", "g", "b", "a"].every((key) => near(stop.color[key], wanted.color[key]));
      }),
  };
};

const historyMatches = async (name) => {
  const entries = await client(name).history();
  return historyURLs.every((url) => entries.filter(({ u, v }) => u === url && v?.length === 1).length === 1);
};

const folderBatches = async (name) => (await Promise.all(["app", "default"].map(async (scope) =>
  (await client(name).folderEvidence(scope)).batches))).flat();

function assertNoDuplicateBatches(label, batches) {
  const seen = new Map();
  for (const batch of batches) {
    const id = `${batch.scope} ${batch.device} ${batch.seq}`;
    const body = batch.digest;
    if (seen.has(id)) assert.equal(seen.get(id), body, `${label}: ${id} carries two different batches`);
    seen.set(id, body);
  }
  const bodies = new Map();
  for (const [id, body] of seen) {
    const [scope, device] = id.split(" ");
    const key = `${scope} ${device} ${body}`;
    assert.ok(!bodies.has(key), `${label}: one batch published twice (${bodies.get(key)} and ${id})`);
    bodies.set(key, id);
  }
}

async function verify(label) {
  let missing = [];
  await until(label, async () => {
    missing = (await Promise.all(Object.keys(peer).map(async (name) => {
      const checks = { ...await expectedFixture(name), visits: await historyMatches(name), ...(passwords ? { login: await loginMatches(name) } : {}) };
      return Object.keys(checks).filter((key) => !checks[key]).map((key) => `${name} ${key}`);
    }))).flat();
    return missing.length === 0;
  }).catch((error) => {
    throw new Error(`${error.message}${missing.length ? ` (${missing.join(", ")})` : ""}`);
  });
  assertNoDuplicateBatches(label, await folderBatches(Object.keys(peer)[0]));
  console.log(`PASS ${label}`);
}

function setWritable(path, writable) {
  for (const entry of readdirSync(path, { withFileTypes: true })) {
    if (entry.isDirectory()) setWritable(join(path, entry.name), writable);
  }
  const mode = statSync(path).mode & 0o777;
  chmodSync(path, writable ? mode | 0o200 : mode & ~0o222);
}

const pendingBatches = (name) => readdirSync(resolve(scratch, name)).filter((file) => file.startsWith("sync-journal-b-"));
const pendingScopes = (name) => new Set(pendingBatches(name).map((file) => file.match(/^sync-journal-b-([0-9a-f]+)-/)?.[1])).size;

function checkpointFiles(name) {
  const directory = resolve(scratch, name);
  return Object.fromEntries(readdirSync(directory)
    .filter((file) => /^(?:sync\.json|sync-(?:state|journal|checkpoint).*\.nns)$/.test(file))
    .map((file) => [file, readFileSync(resolve(directory, file))]));
}

async function verifyDowngradeRefused(installation) {
  const checkpoint = checkpointFiles("A");
  const metadata = JSON.parse(checkpoint["sync.json"].toString("utf8"));
  assert.equal(metadata.checkpointFormat, 1);
  assert.equal(metadata.v, 3);
  assert.equal(metadata.types.extensions, false);
  const parts = Object.entries(checkpoint).filter(([file]) => file.startsWith("sync-checkpoint-part-"));
  assert.ok(parts.length > 0);
  assert.ok(parts.every(([, bytes]) => (bytes.length - 32) % 1024 === 0 && !bytes.includes(login.password)),
    "local checkpoint parts are padded and contain no plaintext fixture password");
  const batches = (await folderBatches("B")).filter((batch) => batch.device === installation);
  await start("A", upgradedApp);
  await until("older A refuses the newer checkpoint", async () => (await client("A").view()).sync.status === "unavailable", false);
  await client("A").sync();
  assert.equal((await client("A").view()).sync.status, "unavailable");
  await quit("A");
  assert.deepEqual(checkpointFiles("A"), checkpoint, "the older build preserves metadata, checkpoint parts and pending journal bytes");
  assert.deepEqual((await folderBatches("B")).filter((batch) => batch.device === installation), batches, "the older build does not publish to the shared folder");
  console.log("PASS nightly.6 refused the segmented checkpoint and preserved its pending work");

  await start("A", sourceApp);
  await verify("restoring the segmented build publishes the held work and converges");
  assert.equal(currentDevice(await client("A").view()), installation);
  const ops = (await folderBatches("B")).filter((batch) => batch.device === installation).flatMap((batch) => batch.operations);
  assert.equal(ops.filter((op) => op.value?.u === bookmarkURL("added-while-pending")).length, 1);
  console.log("PASS the segmented build resumed the same installation and published the pending bookmark once");
}

async function verifySealedPartRepair() {
  await start("A", sourceApp);
  await start("B", sourceApp);
  await client("A").changePassword(login.origin, login.username, login.password);
  assert.equal((await client("A").create()).ok, true);
  assert.equal((await client("B").recover((await client("A").words()).join(" "))).ok, true);
  await until("password sync converges", async () => await loginMatches("B"));
  const directory = resolve(scratch, "A");
  const ledger = resolve(directory, "sync-pw-ledger.json");
  const metadata = () => JSON.parse(readFileSync(resolve(directory, "sync.json"), "utf8"));
  await until("sealed checkpoint and ledger saved", () => metadata().v === 3 && readdirSync(directory).includes("sync-pw-ledger.json"));
  assert.equal((await peer.A.probe("sync.driver", { action: "sealed" })).sealed, true);
  const device = metadata().deviceId;
  const removePart = () => {
    const part = readdirSync(directory).find((name) => name.startsWith("sync-checkpoint-part-"));
    assert.ok(part);
    unlinkSync(resolve(directory, part));
  };

  setWritable(folder, false);
  try {
    await addBookmark("A", "sealed-pending");
    await until("sealed installation journals the held edit", () => pendingBatches("A").length > 0);
    await quit("A");
  } finally {
    setWritable(folder, true);
  }
  removePart();
  const healthyLedger = readFileSync(ledger);
  const pending = () => pendingBatches("A").sort().map((file) => [file, readFileSync(resolve(directory, file))]);
  const held = pending();
  assert.ok(held.length);
  const ownBatches = async () => (await folderBatches("B")).filter((batch) => batch.device === device);
  const before = await ownBatches();
  const unreadableLedger = Buffer.from("synthetic unreadable ledger");
  writeFileSync(ledger, unreadableLedger);
  await start("A", upgradedApp, { SOLARA_NATIVE_SYNC: "0" });
  await until("the damaged installation selects its engine", async () => await engine("A") !== "undecided", false);
  assert.equal(await engine("A"), "swift", "the fallback override keeps the migrated installation on Swift");
  await until("unreadable ledger pauses repair", async () => {
    const status = await peer.A.probe("sync.status");
    return status.swiftRepair === "refused" && status.status === "unavailable";
  }, false);
  await quit("A");
  assert.deepEqual(readFileSync(ledger), unreadableLedger);
  assert.deepEqual(pending(), held);
  assert.deepEqual(await ownBatches(), before);
  assert.equal(metadata().deviceId, device);
  assert.equal(metadata().enabled, true);
  console.log("PASS unreadable ledger paused repair without losing or publishing pending edits");
  writeFileSync(ledger, healthyLedger);
  await start("A", upgradedApp);
  await until("sealed missing part rebuilds", async () => (await peer.A.probe("sync.status")).swiftRepair === "repaired");
  await until("sealed repair publishes the pending edit", async () => Object.values(JSON.parse((await client("B").view()).bookmarks).nodes)
    .some(({ url }) => url === bookmarkURL("sealed-pending")));
  assert.equal(metadata().deviceId, device);
  assert.equal(metadata().v, 3);
  assert.equal(await loginMatches("A"), true);
  const operations = (await folderBatches("B")).filter((batch) => batch.device === device).flatMap((batch) => batch.operations);
  assert.equal(operations.filter((op) => op.value?.u === bookmarkURL("sealed-pending")).length, 1);
  console.log("PASS sealed part repair preserved the installation after ledger restoration and published the held edit once");

  await quit("A");
  removePart();
  const ledgerBeforeStop = readFileSync(ledger);
  const offlineFolder = resolve(scratch, "offline-for-stop");
  renameSync(folder, offlineFolder);
  try {
    await start("A", upgradedApp);
    await until("the second repair is still pending with the folder offline", async () =>
      (await peer.A.probe("sync.status")).swiftRepair === "pending", false);
    assert.equal((await client("A").stop()).ok, true);
    assert.equal(metadata().enabled, false);
    await until("Stop removes checkpoint parts", () =>
      !readdirSync(directory).some((name) => name.startsWith("sync-checkpoint-part-")), false);
    assert.deepEqual(readFileSync(ledger), ledgerBeforeStop);
  } finally {
    renameSync(offlineFolder, folder);
  }
  console.log("PASS Stop from damaged segmented state preserved the local password ledger and removed checkpoint parts");
}

async function testHandover() {
  await start("A", sourceApp);
  await start("B", sourceApp);
  for (const mark of ["baseline", "renamed-while-pending", "deleted-while-pending"]) await addBookmark("A", mark);
  for (const mark of repairBookmarks) {
    const parent = await client("A").addFolder(title(mark));
    assert.ok(parent, "the bookmark repair fixture has a dedicated folder");
    repairParents.set(mark, parent);
  }
  await client("A").profile({ theme });
  await client("A").settings({ appearance: "dark" });
  await client("A").command("pinTabs", [await client("A").open(pinURL)], true);
  expected.appearance = "dark";
  for (const name of ["A", "B"]) await client(name).open(openURL(name));
  await visit("A", historyURLs.shift());
  if (passwords) await client("A").changePassword(login.origin, login.username, login.password);
  assert.equal((await client("A").create()).ok, true);
  const phrase = (await client("A").words()).join(" ");
  assert.equal((await client("B").recover(phrase)).ok, true);
  await verify("both peers converge before the upgrade");
  const installation = currentDevice(await client("A").view());
  assert.ok(installation, "the source device has a Sync identity");
  assert.deepEqual(pendingBatches("A"), [], "nothing pending before the read-only folder");
  if (refusedDowngrade) {
    await until("A saves its extension sync preference after migration", async () => (
      await peer.A.probe("sync.driver", { action: "setType", type: "extensions", enabled: false })
    ).ok === true, false);
    const preferences = JSON.parse(readFileSync(resolve(scratch, "A", "sync.json"), "utf8"));
    assert.equal(preferences.v, 3);
    assert.equal(preferences.types.extensions, false);
    assert.equal((await client("A").view()).sync.enabled, true);
    assert.equal(await engine("A"), "swift");
    console.log("PASS the settings toggle preserved the segmented sync installation");
  }

  setWritable(folder, false);
  try {
    await renameBookmark("A", "renamed-while-pending", "Renamed while the folder refused writes");
    await removeBookmark("A", "deleted-while-pending");
    await addBookmark("A", "added-while-pending");
    expected.profileName = "Profile renamed while pending";
    expected.appearance = "light";
    expected.intensity = 0.35;
    await client("A").profile({ name: expected.profileName, theme: { ...theme, intensity: expected.intensity } });
    await client("A").settings({ appearance: "light" });
    await visit("A", `${local}/history-while-pending`);
    await until("A journals a pending batch", async () => (await client("A").sync()) && pendingScopes("A") >= 1, false);
    await client("B").sync();
    const nodes = Object.values(JSON.parse((await client("B").view()).bookmarks).nodes);
    const stale = nodes.some((n) => n.url === bookmarkURL("renamed-while-pending") && n.title === title("renamed-while-pending")) &&
      nodes.some((n) => n.url === bookmarkURL("deleted-while-pending")) &&
      !nodes.some((n) => n.url === bookmarkURL("added-while-pending"));
    assert.equal(stale, true, "B saw none of A's pending edits while the folder refused writes");
    console.log(`PASS A holds pending batches it could not publish: ${pendingBatches("A").join(", ")}`);
    await quit("A");
    assert.ok(pendingScopes("A") >= 1, "the pending batch survives A's quit");
  } finally {
    setWritable(folder, true);
  }

  if (refusedDowngrade) return verifyDowngradeRefused(installation);

  await addBookmark("B", "B-while-A-updates");
  await start("A", upgradedApp);
  await until("the upgraded A takes ownership in Swift", async () => await engine("A") === "swift");
  await verify("upgraded A converges with B after taking over the pending batches");
  assert.equal(currentDevice(await client("A").view()), installation, "installation identity survived the upgrade");
  await until("Swift prunes the published pending batches", () => pendingBatches("A").length === 0);
  const published = (await folderBatches("B")).filter((batch) => batch.device === installation).flatMap((batch) => batch.operations);
  const deleted = published.filter((op) => op.key.startsWith("bm:") && op.value === null);
  assert.equal(deleted.length, 1, "the pending bookmark deletion was published once");
  assert.equal(published.filter((op) => op.value?.t === "Renamed while the folder refused writes").length, 1, "the pending rename was published once");
  assert.equal(published.filter((op) => op.value?.u === bookmarkURL("added-while-pending")).length, 1, "the pending add was published once");
  assert.equal(published.filter((op) => op.key.startsWith("prof:") && op.value?.n === expected.profileName).length, 1, "the pending profile rename was published once");
  console.log("PASS each pending edit has exactly one publication from A's device");
  await quit("B");
  await start("B", sourceApp);
  await verify("a relaunched B keeps the deletion deleted");

  for (const [label, name] of [["A relaunches", "A"], ["B starts the upgraded app", "B"]]) {
    await quit(name);
    await start(name, upgradedApp);
    await until(`${label} settles its owner`, async () => await engine(name) === "swift");
    await verify(label);
    for (const editor of ["A", "B"]) await addBookmark(editor, `${label}-${editor}`);
    const other = [...bookmarks.keys()].find((mark) => mark.startsWith("B-while") || mark.endsWith("-B"));
    if (other) await removeBookmark("A", other);
    const renamed = [...bookmarks.keys()].find((mark) => mark.endsWith("-A") || mark === "baseline");
    await renameBookmark("B", renamed, `${title(renamed)} renamed in ${label}`);
    await verify(`${label}: edits, a rename and a delete both ways`);
  }

  const repaired = (label) => until(label, async () => (await peer.A.probe("sync.status")).swiftRepair === "repaired");
  await quit("A");
  const damaged = misnamedFixtureBatch(resolve(scratch, "A"), 99);
  await start("A", upgradedApp);
  await repaired("Swift repairs the damaged batch in the launch that finds it");
  assert.equal(await engine("A"), "swift", "the repair launch keeps Swift sync");
  assert.ok(!readdirSync(resolve(scratch, "A")).includes(damaged.split("/").at(-1)), "Swift removed the damaged batch file, as JS does");
  await addBookmark("A", "after-damage");
  await verify("A repairs a damaged batch in Swift and publishes its edit");
  console.log("PASS a launch that finds a damaged batch repairs it in Swift and publishes");

  setWritable(folder, false);
  try {
    await addBookmark("A", "pending-before-state-damage");
    const deadline = Date.now() + 60000;
    while (pendingBatches("A").length === 0) {
      if (Date.now() > deadline) throw new Error("A journalled no pending batch before the state was damaged");
      await client("A").sync();
      await sleep(500);
    }
    await quit("A");
  } finally {
    setWritable(folder, true);
  }
  rmSync(resolve(scratch, "A", "sync-state.nns"));
  await start("A", upgradedApp);
  await repaired("Swift rebuilds from a missing state in the launch that finds it");
  assert.equal(await engine("A"), "swift");
  await verify("A rebuilt from a missing state publishes its pending batch and converges");
  await until("Swift prunes the pending batch once the rebuild settles", () => pendingBatches("A").length === 0);
  console.log("PASS a missing state is rebuilt in Swift with its pending batch kept and published");

  await quit("A");
  await start("A", upgradedApp);
  await until("the next launch takes ownership in Swift", async () => await engine("A") === "swift");
  assert.equal(await engine("A"), "swift");
  assert.equal((await peer.A.probe("sync.status")).swiftRepair, "none", "the launch after the repair needs no repair");
  await addBookmark("A", "after-repair");
  await verify("the launch after the repair runs Swift and converges");
  const ops = (await folderBatches("B")).filter((batch) => batch.device === installation).flatMap((batch) => batch.operations);
  for (const mark of repairBookmarks) {
    assert.equal(ops.filter((op) => op.value?.u === bookmarkURL(mark)).length, 1, `${mark} was published once`);
  }
  console.log("PASS the repairs and the subsequent launch published each edit once");
}

try {
  if (sealedRepair) await verifySealedPartRepair();
  else await testHandover();
} finally {
  await Promise.allSettled(Object.keys(peer).map(quit));
  server.close();
}
