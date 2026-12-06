#!/usr/bin/env node
import assert from "node:assert/strict";
import { mkdirSync } from "node:fs";
import { createServer } from "node:http";
import { resolve } from "node:path";
import { launch, sleep } from "../../../scripts/lib/instance.mjs";

const [legacyApp, nightlyApp, stableApp, scratch] = process.argv.slice(2);
if (!legacyApp || !nightlyApp || !stableApp || !scratch) {
  throw new Error("Usage: upgrade-handover-e2e.mjs <0.4.9 Release app> <nightly Release app> <stable Release app> <fresh scratch directory>");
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
const historyURL = `${local}/history`;
const login = { origin: "https://handover.invalid", username: "synthetic-user", password: "synthetic-password" };
const theme = {
  stops: [
    { x: 0.2, y: 0.3, color: { r: 0.3, g: 0.75, b: 0.45, a: 1 } },
    { x: 0.8, y: 0.7, color: { r: 0.85, g: 0.3, b: 0.65, a: 1 } },
  ],
  intensity: 0.8, mode: "auto", grain: 0.4, texture: "grain", translucency: 1,
};
const js = JSON.stringify;
const ev = (name, body) => peer[name].eval(body, { timeout: 10000 });
const title = (mark) => `Handover fixture ${mark}`;
const bookmarkURL = (mark) => `${local}/bookmark/${encodeURIComponent(mark)}`;

async function start(name, app, expectedNative) {
  peer[name] = await launch(resolve(app), {
    data: resolve(scratch, name), keepData: true, probe: true, js: "none",
    env: {
      TMPDIR: process.env.TMPDIR,
      SOLARA_NATIVE_SYNC: null,
      SOLARA_SYNC_DEFAULT_FOLDER: folder,
      SOLARA_TEST_REAUTH: "granted",
    },
    ready: { timeout: 60000, test: 'return !!globalThis.acSync && !!ac.store.getState().bookmarksReady.default && ac.store.getState().windowOrder.length > 0;' },
  });
  const selection = await ev(name, "return [acSync.nativeReplicaSelected?.() ?? false, acSync.native.nativeSyncEnabled?.() ?? false];");
  assert.deepEqual(selection, [expectedNative, expectedNative]);
}

async function quit(name) {
  assert.equal((await peer[name].quit({ timeout: 20000 })).how, "quit");
  delete peer[name];
}

async function until(label, condition, sync = true) {
  const end = Date.now() + 50000;
  do {
    if (Object.values(peer).some((app) => !app.alive)) throw new Error(`${label}: an app exited`);
    if (sync) await Promise.all(Object.keys(peer).map((name) => ev(name, "return acSync.syncNow();")));
    if (await condition()) return;
    await sleep(250);
  } while (Date.now() < end);
  throw new Error(`${label}: deadline`);
}

function bookmark(name, mark) {
  return ev(name, `return ac.bookmarks.addBookmark({ profileId: "default", title: ${js(title(mark))}, url: ${js(bookmarkURL(mark))} }).then(() => true);`);
}

const loginMatches = (name) => ev(name, `
  const c = expo.modules.SolaraCEF;
  const f = ${js(login)};
  return c.listPasswords("").then(({passwords}) => {
    if (passwords.length !== 1 || passwords[0].origin !== f.origin || passwords[0].username !== f.username) return false;
    return c.getPassword("", f.origin, f.username).then((r) => r.password === f.password);
  });
`);

const expectedFixture = (name, marks) => ev(name, `
  const s = ac.store.getState(), u = acSync.useSync.getState();
  const fixture = ${js(local)};
  const bookmarks = Object.values(s.bookmarks.nodes).filter((n) => n.url?.startsWith(fixture + "/bookmark/")).map((n) => n.title + " " + n.url).sort();
  const tabs = Object.values(s.tabs);
  const countURL = (items, url) => items.filter((item) => item.url === url).length;
  const theme = s.profiles.default.theme;
  const expected = ${js(theme)};
  const near = (left, right) => Math.abs(left - right) < 0.000001;
  return {
    status: u.status === "updated" && !u.error,
    bookmarks: JSON.stringify(bookmarks) === ${js(js(marks.map((mark) => title(mark) + " " + bookmarkURL(mark)).sort()))},
    history: countURL(s.history.default || [], ${js(historyURL)}) === 1,
    pins: tabs.filter((t) => t.pinned && (t.pinnedUrl || t.url) === ${js(pinURL)}).length === 1,
    localTabs: countURL(tabs.filter((t) => !t.pinned), ${js(openURL(name))}) === 1,
    remoteTabs: countURL((u.remoteTabs.default || []).flatMap((d) => d.tabs), ${js(openURL(name === "A" ? "B" : "A"))}) === 1,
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
  return expo.modules.SolaraCEF.engineCall("ac_history_query", "", null).then(JSON.parse).then(({entries}) =>
    entries?.filter((entry) => entry.u === ${js(historyURL)} && entry.v?.length === 1).length === 1);
`);

const publicationCount = (mark) => ev("B", `
  const d = acSync.doc();
  return acSync.native.read(d.folder, "p:" + d.profiles.default.syncId, []).then(({files}) => {
    const ops = files.flatMap(({payload}) => JSON.parse(payload).ops ?? []).filter((op) => op.k.startsWith("bm:"));
    const keys = new Set(ops.filter((op) => op.v?.u === ${js(bookmarkURL(mark))}).map((op) => op.k));
    return ops.filter((op) => keys.has(op.k)).length;
  });
`);

const marks = ["baseline"];
let publicationFailures = 0;
async function verify(label) {
  let missing = [];
  await until(label, async () => {
    missing = (await Promise.all(["A", "B"].map(async (name) => {
      const checks = { ...await expectedFixture(name, marks), visits: await historyMatches(name), login: await loginMatches(name) };
      return Object.keys(checks).filter((key) => !checks[key]).map((key) => `${name} ${key}`);
    }))).flat();
    return missing.length === 0;
  }).catch((error) => {
    throw new Error(`${error.message}${missing.length ? ` (${missing.join(", ")})` : ""}`);
  });
  const counts = await Promise.all(marks.map(async (mark) => ({ mark, count: await publicationCount(mark) })));
  const mismatches = counts.filter(({ count }) => count !== 1);
  if (mismatches.length) {
    for (const { mark, count } of mismatches) {
      console.error(`FAIL ${label}: expected one publication for ${mark}, found ${count}`);
    }
    publicationFailures += mismatches.length;
    console.log(`PASS ${label}: both peers retained the fixture`);
  } else {
    console.log(`PASS ${label}: both peers retained the fixture and each bookmark has one publication`);
  }
}

try {
  await start("A", legacyApp, false);
  await start("B", legacyApp, false);
  await bookmark("A", marks[0]);
  await ev("A", `
    const s = ac.store.getState();
    const w = s.windowOrder[0];
    s.updateProfile("default", { theme: ${js(theme)} });
    s.pinTabs([s.newTab(w, { url: ${js(pinURL)} })], true);
    return true;
  `);
  for (const name of ["A", "B"]) {
    await ev(name, `const s = ac.store.getState(); s.newTab(s.windowOrder[0], { url: ${js(openURL(name))} }); return true;`);
  }
  const visit = await ev("A", `const s = ac.store.getState(); return s.newTab(s.windowOrder[0], { url: ${js(historyURL)} });`);
  await until("Chrome records the history visit", () => ev("A", `return (ac.store.history ? ac.store.history("default") : Promise.resolve(ac.store.getState().history.default ?? [])).then((rows) => rows.some((e) => e.url === ${js(historyURL)}));`), false);
  await ev("A", `ac.store.getState().closeTab(${js(visit)}); return true;`);
  await ev("A", `
    const f = ${js(login)};
    return expo.modules.SolaraCEF.savePassword("", f.origin, f.username, f.password).then(() => true);
  `).catch(() => { throw new Error("Could not store the synthetic login"); });
  assert.equal(await ev("A", `return acSync.turnOnSync(${js(folder)}).then((r) => r.ok === true);`), true);
  const phrase = await ev("A", 'return acSync.native.recoveryWords().then((words) => words.join(" "));')
    .catch(() => { throw new Error("Could not obtain the test recovery phrase"); });
  assert.equal(await ev("B", `return acSync.enterRecoveryPhrase(${js(folder)}, ${js(phrase)}).then((r) => r.ok === true);`)
    .catch(() => { throw new Error("Could not join the test folder with its recovery phrase"); }), true);
  await verify("0.4.9 to 0.4.9");
  const installation = await ev("A", "return acSync.doc().deviceId;");

  for (const [label, app, native] of [
    ["first nightly", nightlyApp, true], ["stable", stableApp, false], ["return to nightly", nightlyApp, true],
  ]) {
    await quit("A");
    await start("A", app, native);
    const owner = native ? "native" : "legacy";
    await until(`${label} selects ${owner}`, () => ev("A", `return acSync.ownership().owner === ${js(owner)};`));
    assert.ok(await ev("A", `return acSync.doc().deviceId === ${js(installation)};`), "installation identity survived");
    await verify(label);
    for (const name of ["A", "B"]) {
      const mark = `${label}-${name}`;
      marks.push(mark);
      await bookmark(name, mark);
    }
    await verify(`${label} bidirectional edits`);
  }
  if (publicationFailures) process.exitCode = 1;
} finally {
  await Promise.allSettled(Object.keys(peer).map(quit));
  server.close();
}
