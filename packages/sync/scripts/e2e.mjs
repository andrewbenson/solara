#!/usr/bin/env node
import { jsLiteral } from "../../../scripts/lib/evalArgs.mjs";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { folderIsEmpty, listFolderEntries, listSyncFiles } from "./e2e-files.mjs";
import { identity } from "../../../scripts/lib/identity.mjs";
import { freePort, launch, reporter, sleep } from "../../../scripts/lib/instance.mjs";

const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../..");
const APP = path.resolve(process.argv[2] ?? `${repo}/apps/browser/build-sync/Build/Products/Debug/${identity("FULL_PRODUCT_NAME")}`);
const WORK = path.resolve(process.argv[3] ?? `${process.env.TMPDIR ?? "/tmp"}/ac-sync-e2e`);
const options = process.argv.slice(4);
const release = options.includes("--release");
const mixed = options.includes("--mixed");
const stableOption = options.find((arg) => arg.startsWith("--stable-app="));
const stablePath = stableOption?.slice("--stable-app=".length);
const stableApp = stablePath && path.resolve(stablePath);
if (options.some((arg) => arg !== "--mixed" && arg !== "--release" && arg !== stableOption) ||
    (stableOption && (!stableApp || !mixed)) || (release && mixed && !stableApp)) {
  throw new Error("Expected [--release] [--mixed [--stable-app=<stable app>]] after the work directory; Release mixed runs require a stable bundle");
}
if (release && process.env.SOLARA_NATIVE_SYNC !== undefined) throw new Error("Unset SOLARA_NATIVE_SYNC for a Release channel test");
const swiftPeer = process.env.SOLARA_NATIVE_SYNC === "0" ? "B" : "A";
const jsPeer = swiftPeer === "A" ? "B" : "A";
const FOLDER = `${WORK}/folder`;
const PORT = await freePort();
const W = `http://127.0.0.1:${PORT}`;
const DEV = { A: {}, B: {}, C: {} };
for (const [name, d] of Object.entries(DEV)) d.dir = `${WORK}/${name}`;

fs.rmSync(WORK, { recursive: true, force: true });
const report = reporter(`${WORK}/e2e.log`, { name: "sync e2e" });
const note = report.log;
const check = (name, ok, detail = "") => report.record(name, { error: ok ? null : detail || "the assertion failed" });

const apps = {};
async function start(name) {
  const { dir } = DEV[name];
  const bundle = stableApp && name !== swiftPeer ? stableApp : APP;
  const app = (apps[name] = await launch(bundle, {
    ...(release ? { js: "none" } : {}),
    data: dir,
    probe: true,
    env: {
      TMPDIR: process.env.TMPDIR,
      SOLARA_SYNC_DEFAULT_FOLDER: FOLDER,
      SOLARA_TEST_REAUTH: "granted",
      ...(process.env.SOLARA_NATIVE_BOOKMARKS ? { SOLARA_NATIVE_BOOKMARKS: process.env.SOLARA_NATIVE_BOOKMARKS } : {}),
      ...(release || stableApp ? { SOLARA_NATIVE_SYNC: null } :
        mixed ? { SOLARA_NATIVE_SYNC: name === swiftPeer ? "1" : "0" } : {}),
    },
    ready: { timeout: 120_000, test: 'const native=globalThis.expo.modules.SolaraSettings; const s=ac.store.getState(); return !!globalThis.acSync && Object.keys(s.windows).length > 0 && native.bookmarkWriterState().state === "owned" && !!s.bookmarksReady.default' },
  }));
  const selection = await app.eval("return { js: acSync.nativeReplicaSelected(), swift: acSync.native.nativeSyncEnabled() }");
  if (selection.js !== selection.swift) throw new Error(`${name}: JS and Swift disagree on sync selection`);
  const override = mixed ? (name === swiftPeer ? "1" : "0") : release ? "1" : process.env.SOLARA_NATIVE_SYNC;
  if ((override === "1" || override === "0") && selection.swift !== (override === "1")) {
    throw new Error(`${name}: wrong sync switch value`);
  }
  note(`${name}: JS and Swift selected ${selection.swift ? "Swift" : "JS"} sync`);
  note(`${name}: pid ${app.pid}, DevTools ${app.port}, log ${app.log}`);
}

const short = (x, n) => (x === undefined ? "undefined" : JSON.stringify(x).slice(0, n));
async function ev(name, body, timeout = 90_000) {
  const sensitive = /recoveryWords|enterRecoveryPhrase|listPasswords|getPassword|savePassword|deletePassword/.test(body);
  const what = sensitive ? "credential fixture" : body.replace(/\s+/g, " ").trim().slice(0, 160);
  try {
    const result = await apps[name].eval(body, { timeout });
    note(`[${name}] ${what} -> ${sensitive ? "done" : short(result, 1000)}`);
    return result;
  } catch (e) {
    const message = sensitive ? "credential fixture failed" : e.message;
    note(`[${name}] ${what} -> error ${message}`);
    throw new Error(`${name}: ${message}`);
  }
}

const HISTORY = `
  const nativeHistory = !!ac.detached || acSync.nativeReplicaSelected();
  const historyRows = () => {
    if (ac.detached) return ac.detached.history("default");
    if (!nativeHistory) return Promise.resolve(ac.store.getState().history.default || []);
    return expo.modules.SolaraCEF.engineCall("ac_history_query", "", null).then(JSON.parse)
      .then(({ entries }) => (entries ?? []).map((row) => ({ url: row.u })));
  };
`;
async function inHistory(name, url) {
  const end = Date.now() + 30_000;
  while (Date.now() < end) {
    if (await ev(name, `${HISTORY}
      return historyRows().then((visits) => visits.some((visit) => visit.url === ${jsLiteral(url)}));`)) return;
    await sleep(300);
  }
  throw new Error(`${name}: ${url} never reached Chrome's history`);
}
async function visit(name, url) {
  const tab = await ev(name, `const s = ac.store.getState(); return s.newTab(s.windowOrder[0], { url: ${jsLiteral(url)} });`);
  await inHistory(name, url);
  await ev(name, `ac.store.getState().closeTab(${jsLiteral(tab)}); return true;`);
}

const sync = async (...names) => {
  for (const n of names) await ev(n, "return acSync.syncNow()");
};

const syncedDevicesMenu = (name) =>
  ev(name, "return expo.modules.SolaraSidebarDrag.devSyncedDevicesMenu(ac.store.getState().windowOrder[0])");

const EXT = "hkgfoiooedgoejojocmhlaklaeopbecg";
const engine = (name, call, args = null) =>
  ev(name, `return globalThis.expo.modules.SolaraCEF.engineCall(${jsLiteral(call)}, "", ${jsLiteral(args === null ? null : JSON.stringify(args))}).then(JSON.parse)`);
const extension = async (name) => (await engine(name, "ac_extensions_sync_state")).extensions?.find((e) => e.id === EXT) ?? null;
async function until(what, test, names = [], timeout = 120_000) {
  const end = Date.now() + timeout;
  while (Date.now() < end) {
    const result = await test();
    if (result) return result;
    if (names.length) await sync(...names);
    else await sleep(1000);
  }
  throw new Error(`timed out: ${what}`);
}

async function settleReplica(label, names, read, settled) {
  const start = performance.now();
  const end = start + 45_000;
  const minimumSettleTime = 20_000;
  const passLimit = 6;
  let result;
  let passes = 0;
  let converged = false;
  while (performance.now() < end) {
    passes++;
    for (const name of names) {
      if (!apps[name]?.alive) throw new Error(`${name} exited before replicas settled`);
      const remaining = end - performance.now();
      if (remaining <= 0) break;
      await ev(name, "return acSync.syncNow()", Math.min(remaining, 5000)).catch((error) => {
        if (!apps[name].alive) throw error;
      });
    }
    result = await read();
    converged = settled(result);
    const now = performance.now();
    if (converged || (passes >= passLimit && now - start >= minimumSettleTime) || now >= end) break;
    await sleep(300);
  }
  const elapsed = ((performance.now() - start) / 1000).toFixed(1);
  report.say(`SETTLE ${label}: ${passes} sync attempts in ${elapsed}s (${converged ? "converged" : "limit reached"})`);
  if (!converged) check(`${label} settles`, false, `did not converge after ${passes} sync attempts in ${elapsed}s`);
  return result;
}

async function state(name) {
  return ev(
    name,
    `
    const s = ac.store.getState();
    const b = s.bookmarks; const roots = b.roots.default;
    const walk = (id) => { const n = b.nodes[id]; return n.kind === "url" ? n.title + " " + n.url : { [n.title]: n.children.map(walk) }; };
    const u = acSync.useSync.getState();
    const c = globalThis.expo.modules.SolaraCEF;
    ${HISTORY}
    return historyRows().then((visits) => c.listPasswords("").then((list) => Promise.all(((list && list.passwords) || []).map((p) => c.getPassword("", p.origin, p.username).then((r) => ({ ...p, password: r && !r.error ? r.password : "unreadable: " + (r && r.error) })))).then((pw) => [pw, list])).then(([pw, list]) => ({
      status: u.status, error: u.error, enabled: u.enabled, pending: u.pending,
      bookmarks: [walk(roots.bar), walk(roots.other)],
      history: visits.map((h) => h.url).sort(),
      settings: { appearance: s.settings.appearance, searchEngine: s.settings.searchEngine, showFullUrl: s.settings.showFullUrl, cleanUp: s.settings.cleanUpInactiveTabsAfterHours },
      pinned: Object.values(s.tabs).filter((t) => t.pinned).map((t) => t.pinnedUrl || t.url).sort(),
      rows: Object.values(s.tabs).filter((t) => t.pinned && t.pinnedAsRow).map((t) => t.pinnedUrl || t.url).sort(),
      groups: Object.values(s.groups).filter((g) => g.pinned).map((g) => g.name + ": " + g.tabIds.map((id) => s.tabs[id].url).join(", ")).sort(),
      unloadedPins: Object.values(s.tabs).filter((t) => t.pinned && t.unloaded).length,
      passwords: pw.map((p) => p.origin + " " + p.username + "=" + p.password).sort(),
      chromePasswords: ((list && list.passwords) || []).map((p) => p.origin + " " + p.username).sort(),
      devices: u.devices.map((d) => d.id),
      remoteTabs: (u.remoteTabs.default || []).map((d) => ({ id: d.deviceId, urls: d.tabs.map((t) => t.url) })),
      deviceId: acSync.doc().deviceId,
    })));
  `,
  );
}
const publicState = (x) => ({ bookmarks: x.bookmarks, history: x.history, settings: x.settings, pinned: x.pinned, rows: x.rows, groups: x.groups });
const data = (x) => ({ ...publicState(x), passwords: x.passwords });
const same = (a, b) => JSON.stringify(data(a)) === JSON.stringify(data(b));
const text = (x) => JSON.stringify(x);

function bip39(entropy) {
  const list = fs.readFileSync(`${WORK}/english.txt`, "utf8").split("\n").filter(Boolean);
  const hash = crypto.createHash("sha256").update(entropy).digest()[0];
  const bits = [...entropy].map((b) => b.toString(2).padStart(8, "0")).join("") + hash.toString(2).padStart(8, "0");
  return bits.match(/.{11}/g).map((b) => list[parseInt(b, 2)]).join(" ");
}

const savePassword = (origin, user, password) =>
  `const c = globalThis.expo.modules.SolaraCEF; return c.deletePassword("", "${origin}", "${user}").then(() => c.savePassword("", "${origin}", "${user}", "${password}"));`;

fs.mkdirSync(FOLDER, { recursive: true });
const swift = fs.readFileSync(`${repo}/packages/sync/ios/Core/Wordlist.swift`, "utf8");
fs.writeFileSync(`${WORK}/english.txt`, [...swift.matchAll(/"([a-z]+)"/g)].map((m) => m[1]).join("\n"));

let allowPageVisits = true;
let restorePath = null;
const server = http
  .createServer((req, res) => {
    if (!allowPageVisits && req.url !== restorePath) {
      res.writeHead(204).end();
      return;
    }
    const name = new URL(req.url, W).pathname.slice(1).replace(".html", "");
    res.writeHead(200, { "content-type": "text/html", "cache-control": "no-store" });
    res.end(`<!doctype html><title>ACE2E ${name} page</title><h1>${name}</h1>`);
  })
  .listen(PORT, "127.0.0.1");
await new Promise((r, j) => (server.once("listening", r), server.once("error", j)));

try {
  const started = await Promise.allSettled([start("A"), start("B")]);
  const notStarted = started.find((r) => r.status === "rejected");
  if (notStarted) throw notStarted.reason;

  check("A turns on sync", text(await ev("A", `return acSync.turnOnSync(${jsLiteral(FOLDER)})`)) === '{"ok":true}');
  const phrase = (await ev("A", "return acSync.native.recoveryWords()")).join(" ");
  check("the phrase is 24 words", phrase.split(" ").length === 24);
  await ev(
    "A",
    `
    const s = ac.store.getState();
    return ac.bookmarks.addBookmarkFolder({ profileId: "default", title: "ACE2E Folder" })
      .then((f) => ac.bookmarks.addBookmark({ profileId: "default", url: "${W}/alpha.html?nne2e=bm1", title: "ACE2E Bookmark Alpha", parentId: f }))
      .then(() => ac.bookmarks.addBookmark({ profileId: "default", url: "${W}/beta.html?nne2e=bm2", title: "ACE2E Bookmark Beta" }))
      .then(() => {
        s.updateSettings({ appearance: "dark", searchEngine: "duckduckgo" });
        const w = ac.store.getState().windowOrder[0];
        ac.store.getState().pinTabs([s.newTab(w, { url: "${W}/pinned.html?nne2e=pin1" })], true);
        s.newTab(w, { url: "${W}/open.html?nne2e=tab1" });
        return true;
      });`,
  );
  await visit("A", `${W}/visited.html?nne2e=hist1`);
  await ev("A", savePassword("https://nne2e-bank.example", "nne2e-alice", "ACE2E-hunter2-secret"));
  await sync("A");

  const words = phrase.split(" ");
  const swapped = [...words];
  [swapped[0], swapped[1]] = [swapped[1], swapped[0]];
  const typo = [...words];
  typo[3] = "solara";
  const wrong = {
    "a valid phrase of someone else": [bip39(crypto.randomBytes(32)), "mismatch"],
    "two words swapped": [swapped[0] === swapped[1] ? [...words].reverse().join(" ") : swapped.join(" "), "checksum"],
    "a word not on the list": [typo.join(" "), "unknownWord"],
    "23 words": [words.slice(0, 23).join(" "), "wordCount"],
  };
  for (const [name, [p, error]] of Object.entries(wrong)) {
    const r = await ev("B", `return acSync.enterRecoveryPhrase(${jsLiteral(FOLDER)}, ${jsLiteral(p)})`);
    const enabled = await ev("B", "return acSync.useSync.getState().enabled");
    check(`B rejects the wrong phrase: ${name}`, r.error === error && !enabled, r.error ?? "unexpected response");
  }
  await ev(
    "B",
    `
    const s = ac.store.getState();
    return ac.bookmarks.addBookmark({ profileId: "default", url: "${W}/gamma.html?nne2e=bmB", title: "ACE2E Bookmark Gamma from B" }).then(() => {
        s.updateSettings({ appearance: "light" });
        s.newTab(ac.store.getState().windowOrder[0], { url: "${W}/openb.html?nne2e=tabB" });
        return true;
      });`,
  );
  await ev("B", savePassword("https://nne2e-shop.example", "nne2e-bob", "ACE2E-B-shop-pass"));
  const typed = words.map((w, i) => `${i + 1}. ${w.toUpperCase()}`).join("\n");
  check("B joins with the right phrase", text(await ev("B", `return acSync.enterRecoveryPhrase(${jsLiteral(FOLDER)}, ${jsLiteral(typed)})`)) === '{"ok":true}');
  const pair = () => Promise.all([state("A"), state("B")]);
  let [a, b] = await settleReplica("initial merge", ["B", "A"], pair, ([left, right]) =>
    same(left, right) && text(left.bookmarks).includes("Gamma from B") &&
    left.passwords.some((p) => p.includes("ACE2E-B-shop-pass")) &&
    text(left.remoteTabs).includes("tabB") && text(right.remoteTabs).includes("tab1"));
  check("A's bookmarks, history, pinned tab and password reach B", text(b).includes("ACE2E Bookmark Alpha") && b.history.some((u) => u.includes("hist1")) && b.pinned.some((u) => u.includes("pin1")) && b.passwords.some((p) => p.includes("ACE2E-hunter2-secret")), text(publicState(b)));
  check("B's own bookmark and password reach A (joining merges, nothing is lost)", text(a).includes("Gamma from B") && a.passwords.some((p) => p.includes("ACE2E-B-shop-pass")));
  check("Chrome's password manager on B lists A's login", b.chromePasswords.includes("https://nne2e-bank.example nne2e-alice"));
  check("B took the synced settings when it joined", b.settings.appearance === "dark" && b.settings.searchEngine === "duckduckgo", text(b.settings));
  check("synced pinned tabs arrive unloaded", b.unloadedPins === 1);
  check("A and B converge", same(a, b), text({ a: publicState(a), b: publicState(b) }));
  check("A sees B's open tabs (not its pinned tabs)", a.remoteTabs.length === 1 && text(a.remoteTabs).includes("tabB") && !text(a.remoteTabs).includes("pin1"), text(a.remoteTabs));
  if (release) {
    check("B receives one remote device and its open tab", b.remoteTabs.length === 1 && text(b.remoteTabs).includes("tab1"));
  } else {
    const bMenu = await syncedDevicesMenu("B");
    check("B's overflow menu: \"Your MacBook Pro Tabs\"-style item with Recent Tabs", /^Your .+ Tabs$/.test(bMenu?.title ?? "") && bMenu.children?.[0]?.title === "Recent Tabs" && text(bMenu).includes("ACE2E open page"), text(bMenu));
  }

  await ev(
    "B",
    `
    const s = ac.store.getState();
    const nodes = Object.values(s.bookmarks.nodes);
    return ac.bookmarks.updateBookmark("default", nodes.find((n) => n.title === "ACE2E Bookmark Beta").id, { title: "ACE2E Beta Renamed on B" })
      .then(() => ac.bookmarks.removeBookmark("default", nodes.find((n) => n.title === "ACE2E Bookmark Gamma from B").id))
      .then(() => ac.bookmarks.addBookmark({ profileId: "default", url: "${W}/delta.html?nne2e=bmD", title: "ACE2E Bookmark Delta from B" }))
      .then(() => s.removeHistory("default", ["${W}/visited.html?nne2e=hist1"]))
      .then(() => {
        s.updateSettings({ showFullUrl: true, cleanUpInactiveTabsAfterHours: 24 });
        return globalThis.expo.modules.SolaraCEF.deletePassword("", "https://nne2e-shop.example", "nne2e-bob");
      });`,
  );
  await visit("B", `${W}/visited2.html?nne2e=hist2`);
  await ev("B", savePassword("https://nne2e-bank.example", "nne2e-alice", "ACE2E-changed-on-B"));
  const bBookmarkEditsReached = (state) => {
    const bookmarks = text(state.bookmarks);
    return bookmarks.includes("Beta Renamed on B") && !bookmarks.includes("Gamma from B") && bookmarks.includes("Delta from B");
  };
  a = await settleReplica("B edits reach A", ["B", "A"], () => state("A"), (state) =>
    bBookmarkEditsReached(state) && !state.history.some((url) => url.includes("hist1")) &&
    state.history.some((url) => url.includes("hist2")) && state.settings.showFullUrl === true && state.settings.cleanUp === 24 &&
    text(state.passwords) === text(["https://nne2e-bank.example nne2e-alice=ACE2E-changed-on-B"]));
  check("B's rename, delete and new bookmark reach A", bBookmarkEditsReached(a));
  check("B's history delete and new visit reach A", !a.history.some((u) => u.includes("hist1")) && a.history.some((u) => u.includes("hist2")));
  check("B's settings reach A", a.settings.showFullUrl === true && a.settings.cleanUp === 24);
  check("B's password change and deletion reach A", text(a.passwords) === text(["https://nne2e-bank.example nne2e-alice=ACE2E-changed-on-B"]));

  await ev(
    "A",
    `
    const s = ac.store.getState();
    const nodes = Object.values(s.bookmarks.nodes);
    return ac.bookmarks.moveBookmark("default", nodes.find((n) => n.title === "ACE2E Bookmark Alpha").id, s.bookmarks.roots.default.bar, 0)
      .then(() => ac.bookmarks.removeBookmark("default", nodes.find((n) => n.title === "ACE2E Folder").id))
      .then(() => ac.bookmarks.addBookmark({ profileId: "default", url: "${W}/alpha.html?nne2e=bmA2", title: "ACE2E Second from A", parentId: s.bookmarks.roots.default.other }))
      .then(() => {
        s.updateSettings({ appearance: "light", cleanUpInactiveTabsAfterHours: null });
        const w = ac.store.getState().windowOrder[0];
        ac.store.getState().pinTabs([s.newTab(w, { url: "${W}/beta.html?nne2e=pin2" })], true);
        ac.store.getState().pinTabs([s.newTab(w, { url: "${W}/row.html?nne2e=row1" })], true, true);
        ac.store.getState().groupTabs([s.newTab(w, { url: "${W}/member.html?nne2e=grp1" })], { pinned: true, name: "ACE2E Pinned Group" });
        return true;
      });`,
  );
  await ev("A", savePassword("https://nne2e-mail.example", "nne2e-carol", "ACE2E-mail-from-A"));
  await sync("A", "B", "A", "B");
  b = await state("B");
  check("A's move, folder delete and new bookmark reach B", text(b.bookmarks).includes("ACE2E Second from A") && !text(b.bookmarks).includes("ACE2E Folder"), text(b.bookmarks));
  check("A's new pinned tab and settings reach B", b.pinned.some((u) => u.includes("pin2")) && b.settings.appearance === "light" && b.settings.cleanUp === null, text(b.settings));
  check("A's new password reaches B", b.passwords.some((p) => p.includes("ACE2E-mail-from-A")));
  check("A's new row arrives as a row and its tiles stay tiles", text(b.rows) === text([`${W}/row.html?nne2e=row1`]) && b.pinned.filter((u) => !b.rows.includes(u)).some((u) => u.includes("pin2")), text({ pinned: b.pinned, rows: b.rows }));
  check("A's pinned group arrives with its member", text(b.groups) === text([`ACE2E Pinned Group: ${W}/member.html?nne2e=grp1`]), text(b.groups));

  await ev("A", `const s = ac.store.getState(); s.pinTabs(Object.values(s.tabs).filter((t) => t.pinned && (t.pinnedUrl || t.url).includes("pin2")).map((t) => t.id), false); return true;`);
  await sync("A", "B", "A", "B");
  b = await state("B");
  check("A's unpinned tab leaves B's pinned tabs", !b.pinned.some((u) => u.includes("pin2")) && b.rows.length === 1 && b.groups.length === 1, text({ pinned: b.pinned, rows: b.rows, groups: b.groups }));

  await ev("A", `const s = ac.store.getState(); return ac.bookmarks.updateBookmark("default", Object.values(s.bookmarks.nodes).find((n) => n.title === "ACE2E Beta Renamed on B").id, { title: "ACE2E Concurrent A" }).then(() => { s.updateSettings({ searchEngine: "bing" }); return true; });`);
  await ev("A", savePassword("https://nne2e-bank.example", "nne2e-alice", "ACE2E-concurrent-A"));
  await sleep(20);
  await ev("B", `const s = ac.store.getState(); return ac.bookmarks.updateBookmark("default", Object.values(s.bookmarks.nodes).find((n) => n.title === "ACE2E Beta Renamed on B").id, { title: "ACE2E Concurrent B" }).then(() => { s.updateSettings({ searchEngine: "google" }); return true; });`);
  await ev("B", savePassword("https://nne2e-bank.example", "nne2e-alice", "ACE2E-concurrent-B"));
  const laterEditWon = (state) => text(state.bookmarks).includes("ACE2E Concurrent B") &&
    state.settings.searchEngine === "google" && state.passwords.some((p) => p.includes("ACE2E-concurrent-B"));
  [a, b] = await settleReplica("concurrent edits", ["A", "B"], pair, ([left, right]) => same(left, right) && laterEditWon(left));
  check("concurrent edits converge on both Macs", same(a, b), text({ a: publicState(a), b: publicState(b) }));
  check("the later edit wins (bookmark, setting, password)", laterEditWon(a));

  check("the Extensions data type is on by default", (await ev("A", "return acSync.useSync.getState().types.extensions")) === true);
  await engine("A", "ac_extensions_sync_apply", { id: EXT, record: { on: true, inc: false, pin: false } });
  let extA = await until("A installs the Web Store extension", () => extension("A"));
  check("A installs a small Web Store extension through Chrome's updater, without a prompt", !!extA && extA.syncable, text(extA));
  if (!extA.approved) {
    if (release) {
      await engine("A", "ac_extensions_sync_apply", {
        id: EXT,
        record: { on: true, inc: false, pin: false },
        approval: { v: extA.version, fps: [extA.fingerprint] },
      });
    } else {
      await ev("A", `ac.extensions.setEnabled("", "${EXT}", true); return true`);
      const receipt = await until("A shows Chrome's re-enable prompt", () =>
        ev("A", 'return expo.modules.SolaraToolbar.devExtensionSheet("read", null, null)'));
      await ev("A", `return expo.modules.SolaraToolbar.devExtensionSheet("accept", ${jsLiteral(receipt.requestId)}, null)`);
    }
    extA = await until("A's permissions are approved", async () => ((await extension("A"))?.approved ? extension("A") : null));
  }
  check("A's approval: its permissions are granted and it's on", extA.approved && extA.enabled, text(extA));
  let extB = await until("the extension reaches B", async () => ((await extension("B"))?.approved ? extension("B") : null), ["A", "B"]);
  check("install on A appears on B, approved and on (same version, same permissions)", extB.enabled && extB.version === extA.version && extB.fingerprint === extA.fingerprint, text(extB));
  await ev("A", `return ac.extensions.setEnabled("", "${EXT}", false).then(() => true)`);
  extB = await until("B follows A's disable", async () => ((await extension("B"))?.userDisabled ? extension("B") : null), ["A", "B"]);
  check("disable on A turns it off on B", !extB.enabled && extB.userDisabled, text(extB));
  const EXT2 = "aapbdbdomjkkjkaonfhkkikfgjllcleb";
  const secondExtension = async (name) => (await engine(name, "ac_extensions_sync_state")).extensions?.find((e) => e.id === EXT2) ?? null;
  await engine("A", "ac_extensions_sync_apply", { id: EXT2, record: { on: true, inc: false, pin: false } });
  await until("A installs a second extension", () => secondExtension("A"));
  await sync("A", "B");
  const pendingOnB = (await engine("B", "ac_extensions_sync_state")).pending ?? [];
  note(`B's pending sync installs before the quit: ${text(pendingOnB)}`);
  const quietTab = await ev("B", `const s = ac.store.getState(); const id = s.newTab(s.windowOrder[0]); s.settleNewTab(id); return id;`);
  allowPageVisits = false;
  await apps.B.quit();
  delete apps.B;
  await start("B");
  await until("B restores the blank tab and loads history", () => ev("B", `
    const s = ac.store.getState();
    const w = s.windows[s.windowOrder[0]];
    const found = w?.activeTabIds[w.profileId] === ${JSON.stringify(quietTab)} && s.tabs[${JSON.stringify(quietTab)}]?.url === "";
    ${HISTORY}
    return nativeHistory ? historyRows().then((visits) => found && visits.length > 0) : !!s.historyReady.default && found;
  `), [], 30_000);
  const secondB = await until("B installs the second extension after a restart mid-install", () => secondExtension("B"), ["B"]);
  check("B quit while an install was pending installs it after relaunching", !!secondB, text({ pendingOnB, secondB }));
  await ev("B", `return ac.extensions.setEnabled("", "${EXT}", true).then(() => ac.extensions.setPinned("", "${EXT}", true)).then(() => true)`);
  extA = await until("A follows B's enable and pin", async () => { const e = await extension("A"); return e?.enabled && e.pinned ? e : null; }, ["B", "A"]);
  check("enable and pin on B reach A", extA.enabled && extA.pinned, text(extA));
  await ev("B", `return expo.modules.SolaraExtensions.uninstall("${EXT}", "").then(() => true)`);
  const record = (name) => ev(name, `return Object.values(acSync.doc().scopes).map((s) => s.records["ext:${EXT}"]?.v).find(Boolean) ?? null`);
  const removed = async (name) => {
    if (!release || (mixed && name !== swiftPeer)) return text(await record(name)) === '{"removed":true}';
    const inFolder = await apps[name].eval(`
      const doc = acSync.doc();
      const key = "ext:${EXT}";
      return acSync.native.read(doc.folder, "p:" + doc.profiles.default.syncId, []).then(({files}) =>
        files.some(({payload}) => {
          const value = JSON.parse(payload);
          return value.ops?.some((op) => op.k === key && op.v?.removed === true) ||
            value.records?.[key]?.v?.removed === true;
        }));
    `);
    return inFolder && await record(name) === null;
  };
  await until("A receives B's removal", () => removed("A"), ["B", "A"]);
  for (let i = 0; i < 3; i++) await sync("A", "B");
  check(release ? "B's removal is on the wire and Release Swift omits ext: from its JS projection" :
    "remove on B: the record says removed on both, as a live value older Macs and compaction keep",
    await removed("A") && await removed("B"));
  check("remove on B: B doesn't install it again, and A keeps its copy without publishing it back (sync never uninstalls)", !(await extension("B")) && !!(await extension("A")));
  await ev("A", `return expo.modules.SolaraExtensions.uninstall("${EXT}", "").then(() => true)`);
  await sync("A", "B");
  restorePath = "/restore.html?nne2e=restore-visit";
  const restoreUrl = W + restorePath;
  const chromeVisits = (name) => ev(name, `
    return globalThis.expo.modules.SolaraCEF.engineCall("ac_history_query", "", null).then(JSON.parse)
      .then((history) => history.entries?.find((row) => row.u === ${jsLiteral(restoreUrl)})?.v ?? []);
  `);
  const restoreTab = await ev("B", `const s = ac.store.getState(); return s.newTab(s.windowOrder[0], { url: ${jsLiteral(restoreUrl)} });`);
  await until("B records the original visit", async () => (await chromeVisits("B")).length === 1);
  await until("A receives the original visit", async () => (await chromeVisits("A")).length === 1, ["B", "A"]);
  const original = await chromeVisits("B");

  const relaunchAfter = Date.now();
  const exit = await apps.B.quit();
  delete apps.B;
  if (exit.how !== "quit") throw new Error("B did not quit cleanly before the restore");
  await start("B");
  await until("B restores the active test tab", () => ev("B", `
    const s = ac.store.getState();
    const w = s.windows[s.windowOrder[0]];
    return w?.activeTabIds[w.profileId] === ${jsLiteral(restoreTab)} && s.tabs[${jsLiteral(restoreTab)}]?.url === ${jsLiteral(restoreUrl)};
  `), [], 30_000);
  await until("Chromium records the real restore visit on B", async () => (await chromeVisits("B")).length >= 2, [], 30_000);
  restorePath = null;
  const restored = await chromeVisits("B");
  await ev("B", `ac.store.getState().closeTab(${jsLiteral(restoreTab)}); return true;`);
  await until("A receives the restore visit in Chromium", async () => (await chromeVisits("A")).length >= 2, ["B", "A"]);
  const replicated = await chromeVisits("A");
  const sameVisits = (left, right) => left.length === right.length && left.every((at, index) => Math.abs(at - right[index]) <= 1);
  check("a real tab-restore visit syncs to Chromium exactly once",
    restored.length === 2 && restored[0] === original[0] && restored[1] >= relaunchAfter && sameVisits(replicated, restored));

  await sync("B", "A", "B");
  const seqs = async () => text(await Promise.all(["A", "B"].map((n) => ev(n, "return Object.values(acSync.doc().scopes).map((s) => s.seq)"))));
  const folderSnapshot = () => listSyncFiles(FOLDER).sort().map((file) => {
    const { ino, mtimeNs, ctimeNs } = fs.statSync(file, { bigint: true });
    return [file, String(ino), String(mtimeNs), String(ctimeNs)];
  });
  const before = await seqs();
  const filesBefore = text(folderSnapshot());
  await sync("A", "B", "A", "B", "A", "B");
  const sameSequences = (await seqs()) === before;
  const sameFiles = text(folderSnapshot()) === filesBefore;
  check("steady state after restore: the visit count and encrypted folder stay stable",
    sameSequences && sameFiles && sameVisits(await chromeVisits("A"), replicated) && sameVisits(await chromeVisits("B"), restored),
    text({ sameSequences, sameFiles }));
  allowPageVisits = true;

  const list = () => listSyncFiles(FOLDER);
  const known = new Set(list());
  await ev("A", `return ac.bookmarks.addBookmark({ profileId: "default", url: "${W}/alpha.html?nne2e=partial1", title: "ACE2E Partial One" }).then(() => acSync.syncNow())`);
  const first = list().find((f) => !known.has(f));
  known.add(first);
  await ev("A", `return ac.bookmarks.addBookmark({ profileId: "default", url: "${W}/beta.html?nne2e=partial2", title: "ACE2E Partial Two" }).then(() => acSync.syncNow())`);
  const second = list().find((f) => !known.has(f));
  const full = fs.readFileSync(first);
  fs.writeFileSync(first, full.subarray(0, full.length >> 1));
  const stub = second.replace(/\/([^/]+)$/, "/.$1.icloud");
  fs.renameSync(second, `${second}.aside`);
  fs.writeFileSync(stub, "placeholder");
  await sync("B");
  b = await state("B");
  check("a half-copied file and an undownloaded one aren't applied", !text(b.bookmarks).includes("Partial One") && !text(b.bookmarks).includes("Partial Two") && b.pending === 1, `pending ${b.pending}`);
  fs.writeFileSync(first, full);
  fs.unlinkSync(stub);
  fs.renameSync(`${second}.aside`, second);
  await sync("B");
  b = await state("B");
  check("once they arrive whole, both apply", text(b.bookmarks).includes("Partial One") && text(b.bookmarks).includes("Partial Two") && b.pending === 0);

  const files = listFolderEntries(FOLDER);
  const needles = ["ACE2E", "nne2e", "hunter2", "127.0.0.1", "alpha.html", "Bookmark", "duckduckgo", "appearance", "MacBook", "https://", "default", '"pw:https://', '"bm:bar"'];
  const leaks = needles.filter((n) => files.some((f) => f.slice(FOLDER.length).includes(n) || (fs.statSync(f).isFile() && fs.readFileSync(f).includes(n))));
  check(`no plaintext in the sync folder (${files.filter((f) => f.endsWith(".nns")).length} files; ${needles.length} strings searched)`, leaks.length === 0, leaks.join(", "));
  check("every file is padded to 1 KiB steps", files.filter((f) => f.endsWith(".nns")).every((f) => (fs.statSync(f).size - 32) % 1024 === 0));
  const syncDocuments = (dir) => fs.readdirSync(dir).filter((f) => f === "sync.json" || f.match(/^sync-(state|journal)[.-].*\.nns$/)).map((f) => `${dir}/${f}`);
  const local = ["A", "B"].flatMap((n) => syncDocuments(DEV[n].dir));
  check("this Mac's own sync state holds no plaintext password", local.every((f) => !fs.readFileSync(f).includes("ACE2E-concurrent-B")));

  await apps.B.quit();
  delete apps.B;
  await ev(
    "A",
    `
    const s = ac.store.getState();
    return ac.bookmarks.addBookmark({ profileId: "default", url: "${W}/alpha.html?nne2e=whileQuit", title: "ACE2E Made While B Was Quit" })
      .then(() => ac.bookmarks.removeBookmark("default", Object.values(s.bookmarks.nodes).find((n) => n.title === "ACE2E Second from A").id))
      .then(() => {
        s.placeTabs(Object.values(s.tabs).filter((t) => t.pinned && t.pinnedAsRow).map((t) => t.id), { pinned: true, row: false });
        const g = Object.values(s.groups).find((x) => x.pinned && x.name === "ACE2E Pinned Group");
        s.updateGroup(g.id, { name: "ACE2E Group Renamed", color: "green" });
        return true;
      });`,
  );
  await sync("A");
  await sleep(5000);
  await start("B");
  await sync("B", "A", "B");
  [a, b] = [await state("A"), await state("B")];
  check("B, quit and relaunched, catches up: a new and a deleted bookmark, a row made a tile, a renamed group", text(b.bookmarks).includes("Made While B Was Quit") && !text(b.bookmarks).includes("ACE2E Second from A") && b.rows.length === 0 && b.pinned.some((u) => u.includes("row1")) && text(b.groups).includes("ACE2E Group Renamed"), text(publicState(b)));
  check("A and B converge after B's relaunch", same(a, b), text({ a: publicState(a), b: publicState(b) }));

  await start("C");
  await ev("C", `ac.store.getState().newTab(ac.store.getState().windowOrder[0], { url: "${W}/openc.html?nne2e=tabC" }); return true`);
  await inHistory("C", `${W}/openc.html?nne2e=tabC`);
  check("C joins", text(await ev("C", `return acSync.enterRecoveryPhrase(${jsLiteral(FOLDER)}, ${jsLiteral(phrase)})`)) === '{"ok":true}');
  await sync("C", "C", "A", "B", "C");
  let c = await state("C");
  a = await state("A");
  try {
    await until(
      "C converges with A",
      async () => {
        c = await state("C");
        a = await state("A");
        return c.status === "updated" && same(a, c);
      },
      ["C", "A", "C"],
    );
  } catch {}
  check("C converges with A", same(a, c), text({ a: publicState(a), c: publicState(c) }));
  if (release) {
    check("A lists three devices and receives two remote tab lists", a.devices.length === 3 && a.remoteTabs.length === 2);
  } else {
    const aMenu = await syncedDevicesMenu("A");
    check("A lists three devices, and two other devices' tabs roll up into \"Your Devices\"", a.devices.length === 3 && aMenu?.title === "Your Devices", text(aMenu));
  }

  if (mixed) {
    const trace = await apps[swiftPeer].eval("return acSync.replicaEntries()");
    const swiftCompleted = await apps[swiftPeer].eval(release ?
      "return acSync.ownership().owner === 'native' && acSync.doc().lastSyncedAt > 0;" :
      "return acSync.native.nativeSyncOwnership().then((state) => state.completed > 0);");
    check("Swift published with zero JS replica passages", swiftCompleted &&
      trace.ordinaryCycles === 0 && trace.bootstrapCycles === 0 && trace.baselineExtractions === 0, JSON.stringify(trace));
    check("the mixed peer ran the JS replica", (await apps[jsPeer].eval("return acSync.replicaEntries()")).ordinaryCycles > 0);
  }

  b = await state("B");
  await ev("B", "return acSync.stopSync({ deleteData: false })");
  const off = await state("B");
  check("turning sync off on B leaves its bookmarks, history, settings, pinned tabs and passwords", same(b, off) && text(off.chromePasswords) === text(b.chromePasswords) && !off.enabled);
  check("B's key is gone from its data folder", !fs.readdirSync(DEV.B.dir).some((f) => f.startsWith("sync-key-")));
  await sync("A");
  a = await state("A");
  check("A drops B from its devices and its tabs", !a.devices.includes(b.deviceId) && !text(a.remoteTabs).includes(b.deviceId));
  await ev("B", `return ac.bookmarks.addBookmark({ profileId: "default", url: "${W}/delta.html?nne2e=off", title: "ACE2E Made While Off" }).then(() => true)`);
  await sync("A");
  check("what B does while off stays on B", !text((await state("A")).bookmarks).includes("Made While Off"));

  a = await state("A");
  const cBefore = await state("C");
  await ev("A", "return acSync.stopSync({ deleteData: true })");
  await sync("C");
  const cAfter = await state("C");
  check("A's Delete My Sync Data empties the folder", folderIsEmpty(FOLDER));
  check("C shows Dia's reset message and stops", cAfter.status === "reset" && /reset from another device/.test(cAfter.error ?? "") && !cAfter.enabled, text(cAfter.status));
  check("A and C keep all their data", same(a, await state("A")) && same(cBefore, cAfter));
} catch (error) {
  check("the run finished", false, error.stack);
} finally {
  await Promise.all(Object.values(apps).map((app) => app.quit().catch((e) => note(`quit ${app.pid}: ${e.message}`))));
  server.close();
  process.exitCode = report.summary() ? 0 : 1;
}
