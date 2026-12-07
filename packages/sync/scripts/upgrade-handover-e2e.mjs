#!/usr/bin/env node
import assert from "node:assert/strict";
import { chmodSync, mkdirSync, readdirSync, statSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { join, resolve } from "node:path";
import { evalWithArgs } from "../../../scripts/lib/evalArgs.mjs";
import { launchWithReactNative as launch, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const options = args.filter((arg) => arg.startsWith("--"));
const [legacyApp, upgradedApp, scratch] = args.filter((arg) => !arg.startsWith("--"));
const legacyFallback = options.includes("--legacy-fallback");
const passwords = !options.includes("--no-passwords");
if (!legacyApp || !upgradedApp || !scratch || options.some((option) => !["--legacy-fallback", "--no-passwords"].includes(option))) {
  console.log(`usage: upgrade-handover-e2e.mjs <legacy app> <upgraded app> <fresh scratch directory> [--legacy-fallback] [--no-passwords]

Two hidden instances, A and B, sync on the legacy app's JS engine through one scratch folder. A then makes edits while
the folder refuses writes and quits: the app scope's (settings, the profile) stay journalled and unpublished, and the
profile scope's (bookmarks, theme, a visit) unextracted, since JS stops its cycle at the first failed write; it relaunches on the upgraded app, which must select Swift sync with
SOLARA_NATIVE_SYNC unset, take over the pending batches and converge with B, still on JS, with one publication per
pending edit and nothing deleted coming back. Then A falls back to JS with SOLARA_NATIVE_SYNC=0, returns to Swift, and B
upgrades too. Last, a damaged batch file in A's data, then an unreadable state with a batch still pending, are
repaired by Swift in the launch that finds them (sync.status: swiftRepair "repaired"), the way JS's load repairs them,
and every edit, the pending one included, is published once. --legacy-fallback launches the legacy app with SOLARA_NATIVE_SYNC=0 (when it is the upgraded build itself);
otherwise it must select JS with the variable unset. --no-passwords leaves the synthetic login out.`);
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
const ev = (name, body) => peer[name].eval(body, { timeout: 15000 });
const title = (mark) => `Handover fixture ${mark}`;
const bookmarkURL = (mark) => `${local}/bookmark/${encodeURIComponent(mark)}`;
const bookmarks = new Map();
const expected = { profileName: null, appearance: null, intensity: theme.intensity };

async function start(name, app, mode) {
  const override = mode === "fallback" ? "0" : null;
  const native = mode === "swift";
  peer[name] = await launch(resolve(app), {
    data: resolve(scratch, name), keepData: true, probe: true,
    env: {
      TMPDIR: process.env.TMPDIR,
      SOLARA_NATIVE_SYNC: override,
      SOLARA_SYNC_DEFAULT_FOLDER: folder,
      SOLARA_TEST_REAUTH: "granted",
    },
    ready: { timeout: 90000, test: 'return !!globalThis.acSync && !!ac.store.getState().bookmarksReady.default && ac.store.getState().windowOrder.length > 0;' },
  });
  if (mode === "unchecked") return;
  const selection = await ev(name, "return [acSync.nativeReplicaSelected?.() ?? false, acSync.native.nativeSyncEnabled?.() ?? false];");
  assert.deepEqual(selection, [native, native], `${name} selects ${native ? "Swift" : "JS"} sync with SOLARA_NATIVE_SYNC ${override ?? "unset"}`);
}

const engine = async (name) => (await peer[name].probe("sync.status")).engine;

const legacyMode = legacyFallback ? "fallback" : "legacy";

async function quit(name) {
  assert.equal((await peer[name].quit({ timeout: 20000 })).how, "quit");
  delete peer[name];
}

async function until(label, condition, sync = true, timeout = 60000) {
  const end = Date.now() + timeout;
  do {
    if (Object.values(peer).some((app) => !app.alive)) throw new Error(`${label}: an app exited`);
    if (sync) await Promise.all(Object.keys(peer).map((name) => ev(name, "return acSync.syncNow().then(() => true);")));
    if (await condition()) return;
    await sleep(250);
  } while (Date.now() < end);
  throw new Error(`${label}: deadline`);
}

async function addBookmark(name, mark) {
  bookmarks.set(mark, title(mark));
  return ev(name, `return ac.bookmarks.addBookmark({ profileId: "default", title: ${js(title(mark))}, url: ${js(bookmarkURL(mark))} }).then(() => true);`);
}

async function renameBookmark(name, mark, next) {
  bookmarks.set(mark, next);
  return ev(name, evalWithArgs((url, title) => {
    const id = Object.values(ac.store.getState().bookmarks.nodes).find((node) => node.url === url)?.id;
    return ac.bookmarks.updateBookmark("default", id, { title }).then(() => true);
  }, bookmarkURL(mark), next));
}

async function removeBookmark(name, mark) {
  bookmarks.delete(mark);
  return ev(name, evalWithArgs((url) => {
    const id = Object.values(ac.store.getState().bookmarks.nodes).find((node) => node.url === url)?.id;
    return ac.bookmarks.removeBookmark("default", id).then(() => true);
  }, bookmarkURL(mark)));
}

async function visit(name, url) {
  historyURLs.push(url);
  const tab = await ev(name, evalWithArgs((url) => {
    const s = ac.store.getState();
    return s.newTab(s.windowOrder[0], { url });
  }, url));
  await until(`${name} records the visit to ${url}`, () => ev(name, evalWithArgs((url) => {
    const rows = ac.store.history ? ac.store.history("default") : ac.store.getState().history.default ?? [];
    return Promise.resolve(rows).then((entries) => entries.some((row) => row.url === url));
  }, url)), false);
  await ev(name, evalWithArgs((tab) => {
    ac.store.getState().closeTab(tab);
    return true;
  }, tab));
}

const loginMatches = (name) => ev(name, `
  const c = expo.modules.SolaraCEF;
  const f = ${js(login)};
  return c.listPasswords("").then(({passwords}) => {
    if (passwords.length !== 1 || passwords[0].origin !== f.origin || passwords[0].username !== f.username) return false;
    return c.getPassword("", f.origin, f.username).then((r) => r.password === f.password);
  });
`);

const expectedFixture = (name) => ev(name, `
  const s = ac.store.getState(), u = acSync.useSync.getState();
  const fixture = ${js(local)};
  const bookmarks = Object.values(s.bookmarks.nodes).filter((n) => n.url?.startsWith(fixture + "/bookmark/")).map((n) => n.title + " " + n.url).sort();
  const tabs = Object.values(s.tabs);
  const countURL = (items, url) => items.filter((item) => item.url === url).length;
  const profile = s.profiles.default;
  const theme = profile.theme;
  const expected = ${js({ ...theme, intensity: expected.intensity })};
  const near = (left, right) => Math.abs(left - right) < 0.000001;
  return {
    status: u.status === "updated" && !u.error,
    bookmarks: JSON.stringify(bookmarks) === ${js(js([...bookmarks].map(([mark, name]) => name + " " + bookmarkURL(mark)).sort()))},
    pins: tabs.filter((t) => t.pinned && (t.pinnedUrl || t.url) === ${js(pinURL)}).length === 1,
    localTabs: countURL(tabs.filter((t) => !t.pinned), ${js(openURL(name))}) === 1,
    remoteTabs: countURL((u.remoteTabs.default || []).flatMap((d) => d.tabs), ${js(openURL(name === "A" ? "B" : "A"))}) === 1,
    profileName: ${js(expected.profileName)} === null || profile.name === ${js(expected.profileName)},
    appearance: ${js(expected.appearance)} === null || s.settings.appearance === ${js(expected.appearance)},
    theme: theme?.mode === expected.mode && theme.texture === expected.texture &&
      ["grain", "intensity", "translucency"].every((key) => near(theme[key], expected[key])) &&
      theme.stops?.length === expected.stops.length && theme.stops.every((stop, index) => {
        const wanted = expected.stops[index];
        return near(stop.x, wanted.x) && near(stop.y, wanted.y) &&
          ["r", "g", "b", "a"].every((key) => near(stop.color[key], wanted.color[key]));
      }),
  };
`);

const historyMatches = (name) => ev(name, `
  return expo.modules.SolaraCEF.engineCall("ac_history_query", "", null).then(JSON.parse).then(({entries}) => {
    const urls = ${js(historyURLs)};
    return urls.every((url) => entries?.filter((entry) => entry.u === url && entry.v?.length === 1).length === 1);
  });
`);

const folderBatches = (name) => ev(name, `
  const d = acSync.doc();
  return Promise.all(["app", "p:" + d.profiles.default.syncId].map((scope) =>
    acSync.native.read(d.folder, scope, []).then(({files}) => files.map(({payload}) => ({ scope, ...JSON.parse(payload) })))))
    .then((lists) => lists.flat().filter((batch) => Array.isArray(batch.ops)).map(({ scope, device, seq, ops }) => ({ scope, device, seq, ops })));
`);

function assertNoDuplicateBatches(label, batches) {
  const seen = new Map();
  for (const batch of batches) {
    const id = `${batch.scope} ${batch.device} ${batch.seq}`;
    const body = js(batch.ops);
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

try {
  await start("A", legacyApp, legacyMode);
  await start("B", legacyApp, legacyMode);
  for (const mark of ["baseline", "renamed-while-pending", "deleted-while-pending"]) await addBookmark("A", mark);
  await ev("A", `
    const s = ac.store.getState();
    const w = s.windowOrder[0];
    s.updateProfile("default", { theme: ${js(theme)} });
    s.updateSettings({ appearance: "dark" });
    s.pinTabs([s.newTab(w, { url: ${js(pinURL)} })], true);
    return true;
  `);
  expected.appearance = "dark";
  for (const name of ["A", "B"]) {
    await ev(name, `const s = ac.store.getState(); s.newTab(s.windowOrder[0], { url: ${js(openURL(name))} }); return true;`);
  }
  await visit("A", historyURLs.shift());
  if (passwords) {
    await ev("A", `
      const f = ${js(login)};
      return expo.modules.SolaraCEF.savePassword("", f.origin, f.username, f.password).then(() => true);
    `).catch(() => { throw new Error("Could not store the synthetic login"); });
  }
  assert.equal(await ev("A", `return acSync.turnOnSync(${js(folder)}).then((r) => r.ok === true);`), true);
  const phrase = await ev("A", 'return acSync.native.recoveryWords().then((words) => words.join(" "));')
    .catch(() => { throw new Error("Could not obtain the test recovery phrase"); });
  assert.equal(await ev("B", `return acSync.enterRecoveryPhrase(${js(folder)}, ${js(phrase)}).then((r) => r.ok === true);`)
    .catch(() => { throw new Error("Could not join the test folder with its recovery phrase"); }), true);
  await verify("JS to JS before the upgrade");
  const installation = await ev("A", "return acSync.doc().deviceId;");
  assert.deepEqual(pendingBatches("A"), [], "nothing pending before the read-only folder");

  setWritable(folder, false);
  try {
    await renameBookmark("A", "renamed-while-pending", "Renamed while the folder refused writes");
    await removeBookmark("A", "deleted-while-pending");
    await addBookmark("A", "added-while-pending");
    expected.profileName = "Profile renamed while pending";
    expected.appearance = "light";
    expected.intensity = 0.35;
    await ev("A", `
      const s = ac.store.getState();
      s.updateProfile("default", { name: ${js(expected.profileName)}, theme: { ...s.profiles.default.theme, intensity: ${expected.intensity} } });
      s.updateSettings({ appearance: "light" });
      return true;
    `);
    await visit("A", `${local}/history-while-pending`);
    const deadline = Date.now() + 60000;
    while (pendingScopes("A") < 1) {
      if (Date.now() > deadline) throw new Error(`A journalled no pending batch (found ${pendingBatches("A").join(", ") || "none"})`);
      await ev("A", "return acSync.syncNow().then(() => true, () => true);");
      await sleep(500);
    }
    const stale = await ev("B", `return acSync.syncNow().then(() => {
      const nodes = Object.values(ac.store.getState().bookmarks.nodes);
      return nodes.some((n) => n.url === ${js(bookmarkURL("renamed-while-pending"))} && n.title === ${js(title("renamed-while-pending"))}) &&
        nodes.some((n) => n.url === ${js(bookmarkURL("deleted-while-pending"))}) &&
        !nodes.some((n) => n.url === ${js(bookmarkURL("added-while-pending"))});
    });`);
    assert.equal(stale, true, "B saw none of A's pending edits while the folder refused writes");
    console.log(`PASS A holds pending batches it could not publish: ${pendingBatches("A").join(", ")}`);
    await quit("A");
    assert.ok(pendingScopes("A") >= 1, "the pending batch survives A's quit");
  } finally {
    setWritable(folder, true);
  }

  await addBookmark("B", "B-while-A-updates");
  await start("A", upgradedApp, "swift");
  await until("the upgraded A takes ownership in Swift", () => ev("A", 'return acSync.ownership().owner === "native";'));
  assert.ok(await ev("A", `return acSync.doc().deviceId === ${js(installation)};`), "installation identity survived the upgrade");
  await verify("upgraded A (Swift) converges with B (JS) after taking over the pending batches");
  await until("Swift prunes the published pending batches", () => pendingBatches("A").length === 0);
  const published = (await folderBatches("B")).filter((batch) => batch.device === installation).flatMap((batch) => batch.ops);
  const deleted = published.filter((op) => op.k.startsWith("bm:") && op.v === null);
  assert.equal(deleted.length, 1, "the pending bookmark deletion was published once");
  assert.equal(published.filter((op) => op.v?.t === "Renamed while the folder refused writes").length, 1, "the pending rename was published once");
  assert.equal(published.filter((op) => op.v?.u === bookmarkURL("added-while-pending")).length, 1, "the pending add was published once");
  assert.equal(published.filter((op) => op.k.startsWith("prof:") && op.v?.n === expected.profileName).length, 1, "the pending profile rename was published once");
  console.log("PASS each pending edit has exactly one publication from A's device");
  await quit("B");
  await start("B", legacyApp, legacyMode);
  await verify("a relaunched JS B keeps the deletion deleted");

  for (const [label, name, mode] of [
    ["mixed fleet: Swift A and JS B", null, null],
    ["A falls back to JS with SOLARA_NATIVE_SYNC=0", "A", "fallback"],
    ["A returns to Swift", "A", "swift"],
    ["B upgrades to Swift", "B", "swift"],
  ]) {
    if (name) {
      await quit(name);
      await start(name, upgradedApp, mode);
      const owner = mode === "swift" ? "native" : "legacy";
      await until(`${label} settles its owner`, () => ev(name, `return acSync.ownership().owner === ${js(owner)};`));
      await verify(label);
    }
    for (const editor of ["A", "B"]) await addBookmark(editor, `${label}-${editor}`);
    const other = [...bookmarks.keys()].find((mark) => mark.startsWith("B-while") || mark.endsWith("-B"));
    if (other) await removeBookmark("A", other);
    const renamed = [...bookmarks.keys()].find((mark) => mark.endsWith("-A") || mark === "baseline");
    await renameBookmark("B", renamed, `${title(renamed)} renamed in ${label}`);
    await verify(`${label}: edits, a rename and a delete both ways`);
  }

  const repaired = (label) => until(label, async () => (await peer.A.probe("sync.status")).swiftRepair === "repaired");
  await quit("A");
  const damaged = "sync-journal-b-0061-99.nns";
  writeFileSync(resolve(scratch, "A", damaged), "garbage");
  await start("A", upgradedApp, "swift");
  await repaired("Swift repairs the damaged batch in the launch that finds it");
  assert.equal(await engine("A"), "swift", "the repair launch keeps Swift sync");
  assert.equal(await ev("A", 'return acSync.ownership().owner;'), "native");
  assert.ok(!readdirSync(resolve(scratch, "A")).includes(damaged), "Swift removed the damaged batch file, as JS does");
  await addBookmark("A", "after-damage");
  await verify("A repairs a damaged batch in Swift and publishes its edit");
  console.log("PASS a launch that finds a damaged batch repairs it in Swift and publishes");

  setWritable(folder, false);
  try {
    await addBookmark("A", "pending-before-state-damage");
    const deadline = Date.now() + 60000;
    while (pendingBatches("A").length === 0) {
      if (Date.now() > deadline) throw new Error("A journalled no pending batch before the state was damaged");
      await ev("A", "return acSync.syncNow().then(() => true, () => true);");
      await sleep(500);
    }
    await quit("A");
  } finally {
    setWritable(folder, true);
  }
  writeFileSync(resolve(scratch, "A", "sync-state.nns"), "damaged state");
  await start("A", upgradedApp, "swift");
  await repaired("Swift rebuilds from an unreadable state in the launch that finds it");
  assert.equal(await engine("A"), "swift");
  await verify("A rebuilt from an unreadable state publishes its pending batch and converges");
  await until("Swift prunes the pending batch once the rebuild settles", () => pendingBatches("A").length === 0);
  console.log("PASS an unreadable state is rebuilt in Swift with its pending batch kept and published");

  await quit("A");
  await start("A", upgradedApp, "swift");
  await until("the next launch takes ownership in Swift", () => ev("A", 'return acSync.ownership().owner === "native";'));
  assert.equal(await engine("A"), "swift");
  assert.equal((await peer.A.probe("sync.status")).swiftRepair, "none", "the launch after the repair needs no repair");
  await addBookmark("A", "after-repair");
  await verify("the launch after the repair runs Swift and converges");
  const ops = (await folderBatches("B")).filter((batch) => batch.device === installation).flatMap((batch) => batch.ops);
  for (const mark of ["after-damage", "pending-before-state-damage", "after-repair"]) {
    assert.equal(ops.filter((op) => op.v?.u === bookmarkURL(mark)).length, 1, `${mark} was published once`);
  }
  console.log("PASS the repairs and the return to Swift published each edit once");
} finally {
  await Promise.allSettled(Object.keys(peer).map(quit));
  server.close();
}
