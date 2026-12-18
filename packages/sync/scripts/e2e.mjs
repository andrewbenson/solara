#!/usr/bin/env node
import { credential, syncSuite, syncSuiteReady } from "./sync-suite.mjs";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import { folderIsEmpty, listFolderEntries, listSyncFiles } from "./e2e-files.mjs";
import { jsLiteral } from "../../../scripts/lib/evalArgs.mjs";
import { identity } from "../../../scripts/lib/identity.mjs";
import { freePort, launch, launchWithReactNative, reporter, sleep } from "../../../scripts/lib/instance.mjs";

const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../..");
const APP = path.resolve(process.argv[2] ?? `${repo}/apps/browser/build-sync/Build/Products/Debug/${identity("FULL_PRODUCT_NAME")}`);
const options = process.argv.slice(4);
const primary = options.includes("--primary");
const windowObjects = options.includes("--window-objects");
const baselineOption = options.find((arg) => arg.startsWith("--step-one-app=") || arg.startsWith("--step-two-app="));
const stepTwo = baselineOption?.startsWith("--step-two-app=") ?? false;
const baselineApp = baselineOption && path.resolve(baselineOption.slice(baselineOption.indexOf("=") + 1));
const legacyOption = options.find((arg) => arg.startsWith("--legacy-swift-app="));
const legacyPath = legacyOption?.slice("--legacy-swift-app=".length);
const cutoverOption = options.find((arg) => arg.startsWith("--icloud-cutover-app="));
const cutoverPath = cutoverOption?.slice("--icloud-cutover-app=".length);
const cutoverApp = cutoverPath && path.resolve(cutoverPath);
let upgradedCutoverPeer = false;
if (options.some((arg) => !["--primary", "--window-objects", legacyOption, baselineOption, cutoverOption].includes(arg)) ||
    (cutoverOption && (!cutoverApp || options.length !== 1)) ||
    (legacyOption && (!(primary || windowObjects) || !legacyPath)) ||
    (baselineOption && (!windowObjects || legacyOption || !baselineOption.slice(baselineOption.indexOf("=") + 1)))) {
  throw new Error("Expected a Debug app, a fresh scratch directory, and [--icloud-cutover-app=<0.5.0-nightly.7 Debug app> | --primary | --window-objects] [--legacy-swift-app=<0.4.11 Debug app> | --step-one-app=<step 1 Debug app> | --step-two-app=<step 2 Debug app>]");
}
const legacyApp = legacyPath && path.resolve(legacyPath);
const WORK = process.argv[3] ? path.resolve(process.argv[3]) : fs.mkdtempSync(path.join(tmpdir(), "ac-sync-e2e-"));
if (process.argv[3]) fs.mkdirSync(WORK);
const FOLDER = cutoverApp ? `${WORK}/Solara Sync` : `${WORK}/folder`;
const CONTAINER = `${fs.realpathSync(WORK)}/Documents`;
const PORT = await freePort();
const W = `http://127.0.0.1:${PORT}`;
const DEV = { A: {}, B: {}, C: {} };
for (const [name, d] of Object.entries(DEV)) d.dir = `${WORK}/${name}`;

const report = reporter(`${WORK}/e2e.log`, { name: "sync e2e" });
const note = report.log;
const check = (name, ok, detail = "") => report.record(name, { error: ok ? null : detail || "the assertion failed" });

const apps = {};
async function start(name) {
  const { dir } = DEV[name];
  const legacy = legacyApp && name === "B";
  const env = { SOLARA_SYNC_DEFAULT_FOLDER: FOLDER, SOLARA_TEST_REAUTH: "granted" };
  if (legacy) {
    const app = apps[name] = await launchWithReactNative(legacyApp, {
      data: dir, probe: true, env,
      ready: { timeout: 120_000, test: 'const native = expo.modules.SolaraSettings; const state = ac.store.getState(); return !!globalThis.acSync && state.windowOrder.length > 0 && native.bookmarkWriterState().state === "owned" && !!state.bookmarksReady.default' },
    });
    if (!(await app.eval("return acSync.nativeReplicaSelected() && acSync.native.nativeSyncEnabled()"))) {
      throw new Error("B: the 0.4.11 peer did not select Swift sync");
    }
    note(`B: 0.4.11 selected Swift sync, pid ${app.pid}, log ${app.log}`);
    return;
  }
  const oldCutoverPeer = cutoverApp && name === "B" && !upgradedCutoverPeer;
  if (cutoverApp && !oldCutoverPeer) env.SOLARA_SYNC_CONTAINER_DOCUMENTS = CONTAINER;
  const build = oldCutoverPeer ? cutoverApp : name === "B" && baselineApp ? baselineApp : APP;
  const app = apps[name] = await launch(build, {
    data: dir, probe: true, onboarded: true, ready: false,
    env,
  });
  await syncSuiteReady(app);
  if ((await app.probe("storeUnavailable.state")).reactNativeStarted) throw new Error(`${name}: React Native started`);
  note(`${name}: pid ${app.pid}, DevTools ${app.port}, log ${app.log}`);
}

const peer = (name) => legacyApp && name === "B" ? legacySuite(apps[name]) : syncSuite(apps[name]);

function legacySuite(app) {
  const evaluate = (body) => app.eval(body, { timeout: 45000 }).catch((error) => {
    if (/enterRecoveryPhrase|savePassword/.test(body)) throw new Error("The legacy credential fixture failed");
    throw error;
  });
  const call = (method, ...args) =>
    evaluate(`return ${method}(...${jsLiteral(args)});`);
  const command = (method, ...args) => call(`ac.store.getState()[${jsLiteral(method)}]`, ...args);
  const bookmark = (method, ...args) => call(`ac.bookmarks[${jsLiteral(method)}]`,
    ...(method === "addBookmark" ? args : ["default", ...args]));
  const cef = (method, ...args) => call(`expo.modules.SolaraCEF.${method}`, "", ...args);
  const view = () => evaluate(`
    const s = ac.store.getState();
    const u = acSync.useSync.getState();
    const window = s.windows[s.windowOrder[0]];
    const deviceId = acSync.doc().deviceId;
    return {
      window: window.id, active: window.activeTabIds[window.profileId], bookmarks: JSON.stringify(s.bookmarks),
      tabs: Object.values(s.tabs).map((tab) => ({ ...tab, row: tab.pinnedAsRow })),
      groups: Object.values(s.groups).filter((group) => group.pinned)
        .map((group) => ({ ...group, urls: group.tabIds.map((id) => s.tabs[id].url) })),
      settings: s.settings,
      sync: { enabled: u.enabled, status: u.status, error: u.error, pending: u.pending, deviceId,
        devices: u.devices.map((device) => ({ ...device, current: device.id === deviceId })),
        remoteTabRecords: u.remoteTabs },
    };
  `);
  return {
    view, command, bookmark,
    open: async (url = "") => command("newTab", (await view()).window, { url }),
    settings: (changes) => command("updateSettings", changes),
    recover: (phrase) => call("acSync.enterRecoveryPhrase", FOLDER, phrase),
    sync: () => call("acSync.syncNow"),
    stop: (deleteData) => call("acSync.stopSync", { deleteData }),
    history: async () => JSON.parse(await call("expo.modules.SolaraCEF.engineCall", "ac_history_query", "", null)).entries ?? [],
    deleteHistory: (url) => command("removeHistory", "default", [url]),
    addBookmark: (title, url, parentId) => bookmark("addBookmark", { profileId: "default", title, url, ...(parentId ? { parentId } : {}) }),
    passwords: async () => {
      const { passwords = [] } = await cef("listPasswords");
      return Promise.all(passwords.map(async ({ origin, username }) => {
        const result = await cef("getPassword", origin, username);
        if (result.error || typeof result.password !== "string") throw new Error("The legacy password fixture could not be read");
        return { origin: origin.replace(/\/$/, ""), username, digest: crypto.createHash("sha256").update(result.password).digest("hex") };
      }));
    },
    changePassword: async (origin, username, secret) => {
      await cef("deletePassword", origin, username);
      await cef("savePassword", origin, username, secret);
    },
    deletePassword: (origin, username) => cef("deletePassword", origin, username),
    extensions: async (method, id, value) => {
      switch (method) {
        case "state": return JSON.parse(await call("expo.modules.SolaraCEF.engineCall", "ac_extensions_sync_state", "", null));
        case "enabled": return call("ac.extensions.setEnabled", "", id, value);
        case "pinned": return call("ac.extensions.setPinned", "", id, value);
        case "uninstall": return call("expo.modules.SolaraExtensions.uninstall", id, "");
        default: throw new Error(`Unknown legacy extension fixture action: ${method}`);
      }
    },
    folderEvidence: (scope) => evaluate(`
      const doc = acSync.doc();
      const scope = doc.profiles[${jsLiteral(scope)}].syncId;
      return acSync.native.read(doc.folder, "p:" + scope, []).then(({ files }) => ({
        batches: files.map(({ payload }) => {
          const batch = JSON.parse(payload);
          const operations = batch.ops?.map(({ k, v }) => ({ key: k, value: v })) ??
            Object.entries(batch.records ?? {}).map(([key, record]) => ({ key, value: record.v }));
          return { operations: operations.filter(({ key }) => key.startsWith("ext:")) };
        }),
      }));
    `),
    menu: async () => call("expo.modules.SolaraSidebarDrag.devSyncedDevicesMenu", (await view()).window),
  };
}
const history = (name) => peer(name).history();
const sync = async (...names) => {
  for (const name of names) await peer(name).sync();
};
const inHistory = (name, url) => until(`${name} records a real visit`, async () => (await history(name)).some(({ u }) => u === url), [], 30000);
async function visit(name, url) {
  const tab = await peer(name).open(url);
  await inHistory(name, url);
  await peer(name).command("closeTab", tab);
}
const primaryURL = (marker) => `${W}/primary.html?primary=${marker}`;
const windowTabs = async (name, windowId) => {
  const { tabs, tabIds } = await apps[name].probe("window.fixture", { action: "view", windowId });
  return tabIds.map((id) => ({ id, ...tabs[id] }));
};
const primaryTabs = async (name) => {
  const { window, tabs } = await peer(name).view();
  const rows = legacyApp && name === "B" ? tabs.filter((tab) => tab.windowId === window) : await windowTabs(name, window);
  return rows.map(({ url }) => url).filter((url) => url.includes("?primary="));
};
const openPrimary = async (name, marker) => {
  const driver = peer(name);
  await driver.settings({ shareTabsAcrossWindows: false });
  return driver.open(primaryURL(marker));
};
const EXT = "hkgfoiooedgoejojocmhlaklaeopbecg";
const extension = async (name, id = EXT) => (await peer(name).extensions("state")).extensions?.find((item) => item.id === id) ?? null;
const pin = async (name, url, row = false) => {
  const driver = peer(name);
  const id = await driver.open(url);
  await driver.command("pinTabs", [id], true, row);
  return id;
};
const login = (name, origin, user, secret) => peer(name).changePassword(origin, user, secret);
const add = (name, title, url, parent) => peer(name).addBookmark(title, url, parent);
const bookmarks = async (name) => JSON.parse((await peer(name).view()).bookmarks);
async function bookmarkId(name, title) {
  const id = Object.values((await bookmarks(name)).nodes).find((node) => node.title === title)?.id;
  if (!id) throw new Error(`${name}: missing fixture bookmark ${title}`);
  return id;
}
const updateBookmark = async (name, title, next) =>
  peer(name).bookmark("updateBookmark", await bookmarkId(name, title), { title: next });
const removeBookmark = async (name, title) =>
  peer(name).bookmark("removeBookmark", await bookmarkId(name, title));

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
      await peer(name).sync().catch((error) => {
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
  const driver = peer(name);
  const [{ bookmarks, tabs, groups, settings, sync }, visits, passwords] =
    await Promise.all([driver.view(), driver.history(), driver.passwords()]);
  const { roots, nodes } = JSON.parse(bookmarks);
  const currentDeviceId = sync.devices?.find(({ current }) => current)?.id ?? sync.deviceId;
  const walk = (id) => {
    const node = nodes[id];
    return node.kind === "url" ? `${node.title} ${node.url}` : { [node.title]: node.children.map(walk) };
  };
  const pinned = tabs.filter(({ pinned }) => pinned);
  const urls = (items) => items.map(({ pinnedUrl, url }) => pinnedUrl || url).sort();
  return {
    status: sync.status, error: sync.error, enabled: sync.enabled, pending: sync.pending,
    bookmarks: [walk(roots.default.bar), walk(roots.default.other)],
    history: visits.map(({ u }) => u).sort(),
    settings: { appearance: settings.appearance, searchEngine: settings.searchEngine, showFullUrl: settings.showFullUrl,
      cleanUp: settings.cleanUpInactiveTabsAfterHours },
    pinned: urls(pinned), rows: urls(pinned.filter(({ row }) => row)), unloadedPins: pinned.filter(({ unloaded }) => unloaded).length,
    groups: groups.map(({ name, urls }) => `${name}: ${urls.join(", ")}`).sort(),
    passwords: passwords.map(({ origin, username, digest }) => `${origin} ${username} ${digest}`).sort(),
    chromePasswords: passwords.map(({ origin, username }) => `${origin} ${username}`).sort(),
    devices: (sync.devices ?? []).map(({ id }) => id),
    remoteTabs: (sync.remoteTabRecords?.default ?? []).filter(({ deviceId }) => deviceId !== currentDeviceId)
      .map(({ deviceId, tabs }) => ({ id: deviceId, urls: tabs.map((item) => item.url ?? item.u) })),
    deviceId: currentDeviceId,
  };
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
    const page = new URL(req.url, W);
    const name = page.pathname.slice(1).replace(".html", "");
    const windowTitle = page.searchParams.get("windowTitle");
    if (windowTitle && ["Research Overview", "Design Notes", "Product Brief", "Review Feedback", "Release Checklist",
      "Reference Library", "Interview Notes", "Follow-ups"].includes(windowTitle)) {
      res.writeHead(200, { "content-type": "text/html", "cache-control": "no-store" });
      res.end(`<!doctype html><title>${windowTitle}</title><h1>${windowTitle}</h1>`);
      return;
    }
    res.writeHead(200, { "content-type": "text/html", "cache-control": "no-store" });
    res.end(`<!doctype html><title>ACE2E ${name} page</title><h1>${name}</h1>`);
  })
  .listen(PORT, "127.0.0.1");
await new Promise((r, j) => (server.once("listening", r), server.once("error", j)));

async function iCloudCutover() {
  const metadata = (name) => JSON.parse(fs.readFileSync(path.join(DEV[name].dir, "sync.json"), "utf8"));
  const isCheckpointPart = (name) => name.startsWith("sync-checkpoint-part-") && name.endsWith(".nns");
  await start("B");
  const created = await peer("B").create();
  if (!created.ok) throw new Error(created.error ?? "The old peer failed to create sync");
  const phrase = (await peer("B").words()).join(" ");
  await sync("B");
  await start("A");
  await start("C");
  for (const name of ["A", "C"]) {
    const recovery = await peer(name).recover(phrase);
    if (!recovery.ok) throw new Error(`${name} failed to join the legacy folder`);
  }
  const marker = "Old peer before the move";
  await add("B", marker, `${W}/old.html`);
  await until("both updated peers receive the old peer's edit", async () =>
    (await peer("A").view()).bookmarks.includes(marker) && (await peer("C").view()).bookmarks.includes(marker), ["B", "A", "C"]);
  check("existing peers converge in Solara Sync before consent", !fs.existsSync(CONTAINER));
  const before = metadata("A");
  check("A already has a segmented checkpoint in its own data directory", before.v === 3 &&
    before.checkpointFormat === 1 && fs.readdirSync(DEV.A.dir).some(isCheckpointPart));
  const review = await peer("A").probe("reviewFolderMove");
  const oldDeviceID = (await state("B")).deviceId;
  check("Settings reviews three observed devices and includes the old peer", review.eligible &&
    review.devices.length === 3 && review.devices.some(({ id }) => id === oldDeviceID) &&
    review.devices.some(({ version }) => typeof version === "string"));
  await apps.B.quit();
  delete apps.B;
  const move = await peer("A").probe("moveFolder");
  if (!move.ok) throw new Error(move.error ?? "The file move did not complete");
  check("the old chain stays in place with an authenticated move marker",
    fs.statSync(FOLDER).isDirectory() && fs.readdirSync(FOLDER).some((name) => /^Solara Move [a-z2-7]{26} ready\.nns$/.test(name)) &&
    fs.readdirSync(FOLDER, { withFileTypes: true }).some((entry) => entry.isDirectory() && /^[a-z2-7]{26}$/.test(entry.name)));
  const after = metadata("A");
  check("relocation preserves the segmented installation and keeps its parts local", after.v === before.v &&
    after.checkpointFormat === 1 && after.deviceId === before.deviceId && after.folder === before.folder &&
    after.icloudMovedFolder === CONTAINER && fs.readdirSync(DEV.A.dir).some(isCheckpointPart) &&
    !fs.readdirSync(CONTAINER, { recursive: true }).some((name) => isCheckpointPart(path.basename(name))));
  const newMarker = "New peer after the move";
  await add("A", newMarker, `${W}/new.html`);
  await until("the other updated peer follows to Documents", async () => {
    const view = await peer("C").view();
    return view.sync.folder === CONTAINER && view.bookmarks.includes(newMarker);
  }, ["A", "C"]);
  await start("B");
  await until("the relaunched old peer keeps its legacy installation", async () => {
    const sync = (await peer("B").view()).sync;
    return sync.enabled && metadata("B").folder === FOLDER;
  }, ["B"], 45_000);
  check("the older peer kept its browsing data", (await peer("B").view()).bookmarks.includes(marker));
  const lateMarker = "Edit published by the old peer after the move";
  await add("B", lateMarker, `${W}/late.html`);
  await until("both updated peers import the old peer’s late publication", async () =>
    (await peer("A").view()).bookmarks.includes(lateMarker) &&
    (await peer("C").view()).bookmarks.includes(lateMarker), ["B", "A", "C"]);
  await apps.B.quit();
  delete apps.B;
  upgradedCutoverPeer = true;
  await start("B");
  await until("the upgraded peer automatically follows the existing move", async () =>
    (await peer("B").view()).bookmarks.includes(newMarker) &&
    (await peer("B").view()).sync.folder === CONTAINER, ["B", "A", "C"]);
  check("all three peers sync in Documents after the old peer updates", true);
}

suite: try {
  if (cutoverApp) {
    await iCloudCutover();
    break suite;
  }
  const started = await Promise.allSettled([start("A"), start("B")]);
  const notStarted = started.find((r) => r.status === "rejected");
  if (notStarted) throw notStarted.reason;

  const created = await peer("A").create();
  check("A turns on sync", created.ok, created.error ?? "");
  const phrase = (await peer("A").words()).join(" ");
  check("the phrase is 24 words", phrase.split(" ").length === 24);
  const folder = await peer("A").addFolder("ACE2E Folder");
  await add("A", "ACE2E Bookmark Alpha", `${W}/alpha.html?nne2e=bm1`, folder);
  await add("A", "ACE2E Bookmark Beta", `${W}/beta.html?nne2e=bm2`);
  await peer("A").settings({ appearance: "dark", searchEngine: "duckduckgo" });
  await pin("A", `${W}/pinned.html?nne2e=pin1`);
  await peer("A").open(`${W}/open.html?nne2e=tab1`);
  await until("A's device tab gets its page title", async () => {
    const { window } = await peer("A").view();
    return (await windowTabs("A", window)).some(({ url, title }) =>
      url === `${W}/open.html?nne2e=tab1` && title === "ACE2E open page");
  }, [], 45_000);
  await visit("A", `${W}/visited.html?nne2e=hist1`);
  await login("A", "https://nne2e-bank.example", "nne2e-alice", "ACE2E-hunter2-secret");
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
    const r = await peer("B").recover(p);
    const enabled = (await peer("B").view()).sync.enabled;
    check(`B rejects the wrong phrase: ${name}`, r.error === error && !enabled, r.error ?? "unexpected response");
  }
  await add("B", "ACE2E Bookmark Gamma from B", `${W}/gamma.html?nne2e=bmB`);
  await peer("B").settings({ appearance: "light" });
  await peer("B").open(`${W}/openb.html?nne2e=tabB`);
  await login("B", "https://nne2e-shop.example", "nne2e-bob", "ACE2E-B-shop-pass");
  const typed = words.map((w, i) => `${i + 1}. ${w.toUpperCase()}`).join("\n");
  check("B joins with the right phrase", (await peer("B").recover(typed)).ok);
  const pair = () => Promise.all([state("A"), state("B")]);
  let [a, b] = await settleReplica("initial merge", ["B", "A"], pair, ([left, right]) =>
    same(left, right) && text(left.bookmarks).includes("Gamma from B") &&
    left.passwords.includes(credential("https://nne2e-shop.example", "nne2e-bob", "ACE2E-B-shop-pass")) &&
    text(left.remoteTabs).includes("tabB") && text(right.remoteTabs).includes("tab1"));
  check("A's bookmarks, history, pinned tab and password reach B", text(b).includes("ACE2E Bookmark Alpha") && b.history.some((u) => u.includes("hist1")) && b.pinned.some((u) => u.includes("pin1")) && b.passwords.includes(credential("https://nne2e-bank.example", "nne2e-alice", "ACE2E-hunter2-secret")), text(publicState(b)));
  check("B's own bookmark and password reach A (joining merges, nothing is lost)", text(a).includes("Gamma from B") && a.passwords.includes(credential("https://nne2e-shop.example", "nne2e-bob", "ACE2E-B-shop-pass")));
  check("Chrome's password manager on B lists A's login", b.chromePasswords.includes("https://nne2e-bank.example nne2e-alice"));
  check("B took the synced settings when it joined", b.settings.appearance === "dark" && b.settings.searchEngine === "duckduckgo", text(b.settings));
  check("synced pinned tabs arrive unloaded", b.unloadedPins === 1);
  check("A and B converge", same(a, b), text({ a: publicState(a), b: publicState(b) }));
  check("A sees B's open tabs (not its pinned tabs)", a.remoteTabs.length === 1 && text(a.remoteTabs).includes("tabB") && !text(a.remoteTabs).includes("pin1"), text(a.remoteTabs));
  const bMenu = await peer("B").menu();
  check("B's overflow menu: a Your Tabs item with Recent Tabs", /^Your .+ Tabs$/.test(bMenu?.title ?? "") &&
    bMenu.children?.[0]?.title === "Recent Tabs" && text(bMenu).includes("ACE2E open page"), text(bMenu));

  if (windowObjects) {
    const current = peer("A");
    const target = peer("B");
    await current.settings({ shareTabsAcrossWindows: false });
    await target.settings({ shareTabsAcrossWindows: false });
    await sync("A", "B");
    const source = await current.command("createWindow", { profileId: "default" });
    const objectPage = (title) => `${W}/window-object.html?windowTitle=${encodeURIComponent(title)}`;
    const url = objectPage("Research Overview");
    const originalTab = await current.command("newTab", source, { url });
    await inHistory("A", url);
    const folderPages = ["Design Notes", "Product Brief", "Review Feedback", "Release Checklist", "Reference Library", "Interview Notes", "Follow-ups"];
    if (!legacyApp && !baselineApp) {
      const ids = [originalTab];
      for (const title of folderPages) {
        const page = objectPage(title);
        ids.push(await current.command("newTab", source, { url: page }));
        await inHistory("A", page);
      }
      await current.command("groupTabs", ids.slice(0, 5), { pinned: false, name: "Project Notes" });
      await current.command("renameSyncedWindow", source, "Research");
    }
    const ownOffer = await until("A offers the separate window", async () =>
      (await current.command("windowOffers", "default"))?.find((offer) => offer.tabs.some((tab) => tab.url === url)),
      ["A", "B"], 45_000);
    check("an offer doesn't open a tab on B", !(await target.view()).tabs.some((tab) => tab.url === url));
    const closeWatch = async (name, test) => {
      const { tabs } = await peer(name).view();
      return test(tabs.filter((tab) => tab.url === url));
    };
    if (legacyApp || baselineApp) {
      await sync("B", "A");
      check("older peer leaves the object available", (await current.command("windowOffers", "default"))
        .some((offer) => offer.id === ownOffer.id));
      await start("C");
      await peer("C").settings({ shareTabsAcrossWindows: false });
      check("current verifier joins the mixed folder", (await peer("C").recover(phrase)).ok);
      await until("the object crosses the mixed folder intact", async () =>
        (await peer("C").command("windowOffers", "default"))?.some((offer) => offer.id === ownOffer.id),
        ["A", "B", "C"], 45_000);
      check("the current verifier can see the object after an older peer syncs", true);
      let olderWindow = null;
      if (stepTwo) {
        await until("the step-2 peer receives the offer", async () =>
          (await target.command("windowOffers", "default"))?.some((offer) => offer.id === ownOffer.id), ["A", "B"], 45_000);
        const before = (await target.view()).windowIds;
        await target.command("openSyncedWindow", (await target.view()).window, ownOffer.id, true);
        olderWindow = (await target.view()).windowIds.find((id) => !before.includes(id)) ?? null;
        check("the step-2 peer opens the object as a window", !!olderWindow && await closeWatch("B", (rows) => rows.length === 1));
      }
      await current.command("closeWindow", source, "everywhere");
      check("Close Everywhere closes the window on A", !(await current.view()).windowIds.includes(source));
      await sync("A", "B", "A", "B");
      check("the older peer keeps syncing after Close Everywhere", !!(await target.view()).window);
      if (stepTwo) {
        await until("the step-2 peer closes the object's tabs and drops the offer", async () =>
          await closeWatch("B", (rows) => rows.length === 0) &&
            !(await target.command("windowOffers", "default"))?.some((offer) => offer.id === ownOffer.id), ["A", "B"], 45_000);
        check("a step-2 peer acts on the tab close markers and ignores the object close", true);
        if (olderWindow && (await target.view()).windowIds.includes(olderWindow)) {
          await target.command("newTab", olderWindow, { url: objectPage("After Close") });
          await sync("B", "A", "B", "A");
          check("a tab opened afterwards on the step-2 peer doesn't bring the object back",
            !(await current.command("windowOffers", "default"))?.some((offer) => offer.id === ownOffer.id) &&
            !(await current.view()).tabs.some((tab) => tab.url === objectPage("After Close")));
        }
      }
      await until("Close Everywhere reaches the current verifier through the mixed folder", async () =>
        !(await peer("C").command("windowOffers", "default"))?.some((offer) => offer.id === ownOffer.id) &&
          await closeWatch("C", (rows) => rows.length === 0), ["A", "B", "C"], 45_000);
      check("the closed object stays closed after an older peer syncs", true);
    } else {
      await until("B receives the offer", async () =>
        (await target.command("windowOffers", "default"))?.some((offer) => offer.id === ownOffer.id &&
          offer.name === "Research" && offer.tabs.length === folderPages.length + 1),
        ["A", "B"], 45_000);
      check("in-process list and hover card snapshots render", (await target.probe("windowOfferSnapshots")).ok);
      const { window } = await target.view();
      await target.command("openSyncedWindow", window, ownOffer.id);
      const linked = (await windowTabs("B", window)).find((tab) => tab.url === url);
      check("B opens the offer in the primary as a local group", !!linked);
      if (!linked) throw new Error("B's linked group did not contain the requested tab");
      check("the linked group does not publish into A's primary",
        !(await windowTabs("A", (await current.view()).window)).some((tab) => tab.url === url));
      await target.command("closeTab", linked.id);
      await until("a close in B's group reaches A's separate window", async () =>
        !(await windowTabs("A", source)).some((tab) => tab.url === url), ["B", "A"], 45_000);
      check("both Macs edit the same object", true);
      await target.command("foldSyncedWindow", window, ownOffer.id);
      await until("the fold closes A's separate window and brings the tabs to its primary", async () =>
        !(await current.view()).windowIds.includes(source) &&
          (await current.command("windowOffers", "default"))?.every((offer) => offer.id !== ownOffer.id) &&
          (await windowTabs("A", (await current.view()).window)).some((tab) => tab.url === objectPage("Design Notes")),
        ["B", "A"], 45_000);
      check("folding puts the remaining tabs in the shared primary", true);
      const closing = await current.command("createWindow", { profileId: "default" });
      const closeURL = objectPage("Close Everywhere");
      await current.command("newTab", closing, { url: closeURL });
      await inHistory("A", closeURL);
      const closeOffer = await until("A offers the window it will close everywhere", async () =>
        (await current.command("windowOffers", "default"))?.find((offer) => offer.tabs.some((tab) => tab.url === closeURL)),
        ["A", "B"], 45_000);
      await until("B receives the window to close", async () =>
        (await target.command("windowOffers", "default"))?.some((offer) => offer.id === closeOffer.id), ["A", "B"], 45_000);
      const opened = (await target.view()).windowIds;
      await target.command("openSyncedWindow", (await target.view()).window, closeOffer.id, true);
      const presented = (await target.view()).windowIds.find((id) => !opened.includes(id));
      check("B opens the offer as a window", !!presented && (await windowTabs("B", presented)).some((tab) => tab.url === closeURL));
      check("in-process close sheet snapshots render in light and dark", (await target.probe("closeAlertSnapshots")).ok);
      const sheet = await target.probe("closeSheet", { windowId: presented, button: 2, suppress: true });
      check("closing B's synced window asks This Mac or Everywhere",
        sheet.ok && text(sheet.buttons) === text(["Close on This Mac", "Close Everywhere", "Cancel"]), text(sheet));
      check("Close Everywhere in the sheet closes B's window and remembers the choice on B",
        sheet.closed === true && sheet.setting === "everywhere" && (await current.view()).settings?.syncedWindowClose !== "everywhere", text(sheet));
      await until("Close Everywhere on B closes A's window and the offer", async () =>
        !(await current.view()).windowIds.includes(closing) &&
          !(await current.command("windowOffers", "default"))?.some((offer) => offer.id === closeOffer.id) &&
          !(await target.command("windowOffers", "default"))?.some((offer) => offer.id === closeOffer.id),
        ["B", "A"], 45_000);
      check("Close Everywhere closes the origin Mac's window", true);
      await current.command("reopenClosedWindow");
      await sync("A", "B", "A", "B");
      check("Reopen Closed Window on A brings the window back on A",
        (await current.view()).tabs.some((tab) => tab.url === closeURL));
      check("the reopened window stays local to A",
        !(await target.view()).tabs.some((tab) => tab.url === closeURL) &&
          !(await target.command("windowOffers", "default"))?.some((offer) => offer.tabs.some((tab) => tab.url === closeURL)));
    }
    break suite;
  }

  if (primary) {
    const first = await openPrimary("A", "first");
    const second = await openPrimary("A", "second");
    if (legacyApp) {
      const own = await openPrimary("B", "legacy");
      await sync("A", "B", "A", "B");
      const old = await state("B");
      check("0.4.11 sees A's primary URL in Your Devices", text(old.remoteTabs).includes(primaryURL("first")));
      check("0.4.11 keeps its own tabs with no primary copies", text(await primaryTabs("B")) === text([primaryURL("legacy")]));
      await peer("B").command("closeTab", own);
      await sync("B", "A");
      check("0.4.11 close leaves the primary list intact", (await primaryTabs("A")).length === 2);
    } else {
      await peer("B").settings({ shareTabsAcrossWindows: false });
      await until("A's primary tabs reach B", async () => (await primaryTabs("B")).length === 2, ["A", "B"], 45_000);
      const before = await primaryTabs("A");
      check("primary opens converge", text(await primaryTabs("B")) === text(before));
      const aDriver = peer("A");
      const presenter = (await aDriver.view()).window;
      const ids = (await windowTabs("A", presenter)).map(({ id }) => id).filter((id) => [first, second].includes(id));
      await aDriver.command("placeTabs", [ids[1]], { pinned: false, beforeId: ids[0] });
      const order = await primaryTabs("A");
      check("A reorders the primary list", text(order) !== text(before));
      await until("primary reorder reaches B", async () => text(await primaryTabs("B")) === text(order), ["A", "B"], 45_000);
      check("primary order converges", true);
      const scratch = await aDriver.command("createWindow", { background: true });
      await aDriver.command("moveTabsToWindow", [first], scratch);
      await until("primary move to a local window reaches B", async () => text(await primaryTabs("B")) === text([primaryURL("second")]), ["A", "B"], 45_000);
      await aDriver.command("moveTabsToWindow", [first], presenter);
      await aDriver.command("closeWindow", scratch);
      check("A keeps the tab in its primary after closing the local window", (await windowTabs("A", presenter)).some(({ id }) => id === first));
      await until("moving the tab back restores one shared copy", async () => (await primaryTabs("B")).length === 2, ["A", "B"], 45_000);
      check("primary moves converge without a duplicate", text(await primaryTabs("B")) === text(await primaryTabs("A")));
      await peer("A").command("closeTab", first);
      await until("primary close reaches B", async () => text(await primaryTabs("B")) === text([primaryURL("second")]), ["A", "B"], 45_000);
      const fromB = await openPrimary("B", "fromB");
      await until("B also writes the primary", async () => (await primaryTabs("A")).includes(primaryURL("fromB")), ["B", "A"], 45_000);
      const document = await apps.B.page(primaryURL("fromB"));
      try {
        await document.eval(`
          const link = document.createElement("a");
          link.href = ${jsLiteral(primaryURL("linked"))};
          document.body.append(link);
          link.click();
          true
        `, { userGesture: true });
      } finally {
        document.close();
      }
      await inHistory("B", primaryURL("linked"));
      await until("the inactive sidebar shows the linked destination", async () => (await primaryTabs("A")).includes(primaryURL("linked")), ["B", "A"], 45_000);
      check("a remote commit updates the unloaded presentation", true);
      const tab = (await windowTabs("A", presenter)).find(({ url }) => url === primaryURL("linked"));
      await apps.A.probe("window.fixture", { action: "activate", windowId: presenter, tabId: tab.id });
      const linked = await apps.A.page(primaryURL("linked"));
      linked.close();
      check("a committed in-page link navigation reaches the other Mac", true);
      await peer("B").command("closeTab", fromB);
      await until("B's close reaches A", async () => text(await primaryTabs("A")) === text([primaryURL("second")]), ["B", "A"], 45_000);
      check("primary opens and closes converge from both writers", true);
    }
  }

  await updateBookmark("B", "ACE2E Bookmark Beta", "ACE2E Beta Renamed on B");
  await removeBookmark("B", "ACE2E Bookmark Gamma from B");
  await add("B", "ACE2E Bookmark Delta from B", `${W}/delta.html?nne2e=bmD`);
  await peer("B").deleteHistory(`${W}/visited.html?nne2e=hist1`);
  await peer("B").settings({ showFullUrl: true, cleanUpInactiveTabsAfterHours: 24 });
  await peer("B").deletePassword("https://nne2e-shop.example", "nne2e-bob");
  await visit("B", `${W}/visited2.html?nne2e=hist2`);
  await login("B", "https://nne2e-bank.example", "nne2e-alice", "ACE2E-changed-on-B");
  const bBookmarkEditsReached = (state) => {
    const bookmarks = text(state.bookmarks);
    return bookmarks.includes("Beta Renamed on B") && !bookmarks.includes("Gamma from B") && bookmarks.includes("Delta from B");
  };
  a = await settleReplica("B edits reach A", ["B", "A"], () => state("A"), (state) =>
    bBookmarkEditsReached(state) && !state.history.some((url) => url.includes("hist1")) &&
    state.history.some((url) => url.includes("hist2")) && state.settings.showFullUrl === true && state.settings.cleanUp === 24 &&
    text(state.passwords) === text([credential("https://nne2e-bank.example", "nne2e-alice", "ACE2E-changed-on-B")]));
  check("B's rename, delete and new bookmark reach A", bBookmarkEditsReached(a));
  check("B's history delete and new visit reach A", !a.history.some((u) => u.includes("hist1")) && a.history.some((u) => u.includes("hist2")));
  check("B's settings reach A", a.settings.showFullUrl === true && a.settings.cleanUp === 24);
  check("B's password change and deletion reach A", text(a.passwords) === text([credential("https://nne2e-bank.example", "nne2e-alice", "ACE2E-changed-on-B")]));

  const roots = (await bookmarks("A")).roots.default;
  await peer("A").bookmark("moveBookmark", await bookmarkId("A", "ACE2E Bookmark Alpha"), roots.bar, 0);
  await removeBookmark("A", "ACE2E Folder");
  await add("A", "ACE2E Second from A", `${W}/alpha.html?nne2e=bmA2`, roots.other);
  await peer("A").settings({ appearance: "light", cleanUpInactiveTabsAfterHours: null });
  const pin2 = await pin("A", `${W}/beta.html?nne2e=pin2`);
  await pin("A", `${W}/row.html?nne2e=row1`, true);
  const member = await peer("A").open(`${W}/member.html?nne2e=grp1`);
  await peer("A").command("groupTabs", [member], { pinned: true, name: "ACE2E Pinned Group" });
  await login("A", "https://nne2e-mail.example", "nne2e-carol", "ACE2E-mail-from-A");
  await sync("A", "B", "A", "B");
  b = await state("B");
  check("A's move, folder delete and new bookmark reach B", text(b.bookmarks).includes("ACE2E Second from A") && !text(b.bookmarks).includes("ACE2E Folder"), text(b.bookmarks));
  check("A's new pinned tab and settings reach B", b.pinned.some((u) => u.includes("pin2")) && b.settings.appearance === "light" && b.settings.cleanUp === null, text(b.settings));
  check("A's new password reaches B", b.passwords.includes(credential("https://nne2e-mail.example", "nne2e-carol", "ACE2E-mail-from-A")));
  check("A's new row arrives as a row and its tiles stay tiles", text(b.rows) === text([`${W}/row.html?nne2e=row1`]) && b.pinned.filter((u) => !b.rows.includes(u)).some((u) => u.includes("pin2")), text({ pinned: b.pinned, rows: b.rows }));
  check("A's pinned group arrives with its member", text(b.groups) === text([`ACE2E Pinned Group: ${W}/member.html?nne2e=grp1`]), text(b.groups));

  await peer("A").command("pinTabs", [pin2], false);
  await sync("A", "B", "A", "B");
  b = await state("B");
  check("A's unpinned tab leaves B's pinned tabs", !b.pinned.some((u) => u.includes("pin2")) && b.rows.length === 1 && b.groups.length === 1, text(b));

  await updateBookmark("A", "ACE2E Beta Renamed on B", "ACE2E Concurrent A");
  await peer("A").settings({ searchEngine: "bing" });
  await login("A", "https://nne2e-bank.example", "nne2e-alice", "ACE2E-concurrent-A");
  await sleep(20);
  await updateBookmark("B", "ACE2E Beta Renamed on B", "ACE2E Concurrent B");
  await peer("B").settings({ searchEngine: "google" });
  await login("B", "https://nne2e-bank.example", "nne2e-alice", "ACE2E-concurrent-B");
  const laterEditWon = (state) => text(state.bookmarks).includes("ACE2E Concurrent B") &&
    state.settings.searchEngine === "google" && state.passwords.includes(credential("https://nne2e-bank.example", "nne2e-alice", "ACE2E-concurrent-B"));
  [a, b] = await settleReplica("concurrent edits", ["A", "B"], pair, ([left, right]) => same(left, right) && laterEditWon(left));
  check("concurrent edits converge on both Macs", same(a, b), text({ a: publicState(a), b: publicState(b) }));
  check("the later edit wins (bookmark, setting, password)", laterEditWon(a));

  check("the Extensions data type is on by default", (await peer("A").view()).sync.types.extensions === true);
  await peer("A").extensions("apply", EXT);
  let extA = await until("A installs the Web Store extension", () => extension("A"));
  check("A installs a small Web Store extension through Chrome's updater, without a prompt", !!extA && extA.syncable, text(extA));
  if (!extA.approved) {
    void peer("A").extensions("enabled", EXT, true).catch(() => {});
    await until("A approves Chrome's re-enable prompt", async () => (await peer("A").extensions("accept", EXT)).accepted);
    extA = await until("A's permissions are approved", async () => ((await extension("A"))?.approved ? extension("A") : null));
  }
  check("A's approval: its permissions are granted and it's on", extA.approved && extA.enabled, text(extA));
  let extB = await until("the extension reaches B", async () => ((await extension("B"))?.approved ? extension("B") : null), ["A", "B"]);
  check("install on A appears on B, approved and on (same version, same permissions)", extB.enabled && extB.version === extA.version && extB.fingerprint === extA.fingerprint, text(extB));
  await peer("A").extensions("enabled", EXT, false);
  extB = await until("B follows A's disable", async () => ((await extension("B"))?.userDisabled ? extension("B") : null), ["A", "B"]);
  check("disable on A turns it off on B", !extB.enabled && extB.userDisabled, text(extB));
  const EXT2 = "aapbdbdomjkkjkaonfhkkikfgjllcleb";
  await peer("A").extensions("apply", EXT2);
  await until("A installs a second extension", () => extension("A", EXT2));
  await sync("A", "B");
  const pendingOnB = (await peer("B").extensions("state")).pending ?? [];
  const quietTab = await peer("B").open();
  await peer("B").command("settleNewTab", quietTab);
  allowPageVisits = false;
  await apps.B.quit();
  delete apps.B;
  await start("B");
  await until("B restores the blank tab and loads history", async () => {
    const current = await peer("B").view();
    return current.active === quietTab && current.tabs.some(({ id, url }) => id === quietTab && !url) && (await history("B")).length > 0;
  }, [], 30000);
  const secondB = await until("B installs the second extension after a restart mid-install", () => extension("B", EXT2), ["B"]);
  check("B quit while an install was pending installs it after relaunching", !!secondB, text({ pendingOnB, secondB }));
  await peer("B").extensions("enabled", EXT, true);
  await peer("B").extensions("pinned", EXT, true);
  extA = await until("A follows B's enable and pin", async () => { const e = await extension("A"); return e?.enabled && e.pinned ? e : null; }, ["B", "A"]);
  check("enable and pin on B reach A", extA.enabled && extA.pinned, text(extA));
  await peer("B").extensions("uninstall", EXT);
  const removed = async (name) => (await peer(name).folderEvidence("default")).batches.some((batch) =>
    batch.operations.some(({ key, value }) => key === `ext:${EXT}` && value?.removed === true));
  await until("B publishes removal and A observes it after cycling", async () =>
    await removed("A") && !(await extension("B")) && !!(await extension("A")), ["B", "A"]);
  for (let i = 0; i < 3; i++) await sync("A", "B");
  check("B's extension removal remains a live wire record", await removed("A") && await removed("B"));
  check("remove on B: B doesn't install it again, and A keeps its copy without publishing it back (sync never uninstalls)", !(await extension("B")) && !!(await extension("A")));
  await peer("A").extensions("uninstall", EXT);
  await sync("A", "B");
  restorePath = "/restore.html?nne2e=restore-visit";
  const restoreUrl = W + restorePath;
  const chromeVisits = async (name) => (await history(name)).find(({ u }) => u === restoreUrl)?.v ?? [];
  const restoreTab = await peer("B").open(restoreUrl);
  await until("B records the original visit", async () => (await chromeVisits("B")).length === 1);
  await until("A receives the original visit", async () => (await chromeVisits("A")).length === 1, ["B", "A"]);
  const original = await chromeVisits("B");

  const relaunchAfter = Date.now();
  const exit = await apps.B.quit();
  delete apps.B;
  if (exit.how !== "quit") throw new Error("B did not quit cleanly before the restore");
  await start("B");
  await until("B restores the active test tab", async () => {
    const current = await peer("B").view();
    return current.active === restoreTab && current.tabs.some(({ id, url }) => id === restoreTab && url === restoreUrl);
  }, [], 30000);
  await until("Chromium records the real restore visit on B", async () => (await chromeVisits("B")).length >= 2, [], 30_000);
  restorePath = null;
  const restored = await chromeVisits("B");
  await peer("B").command("closeTab", restoreTab);
  await until("A receives the restore visit in Chromium", async () => (await chromeVisits("A")).length >= 2, ["B", "A"]);
  const replicated = await chromeVisits("A");
  const sameVisits = (left, right) => left.length === right.length && left.every((at, index) => Math.abs(at - right[index]) <= 1);
  check("a real tab-restore visit syncs to Chromium exactly once",
    restored.length === 2 && restored[0] === original[0] && restored[1] >= relaunchAfter && sameVisits(replicated, restored));

  await sync("B", "A", "B");
  const seqs = () => text(["A", "B"].map((name) => JSON.parse(fs.readFileSync(path.join(DEV[name].dir, "sync.json"), "utf8")).seqs));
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
  await add("A", "ACE2E Partial One", `${W}/alpha.html?nne2e=partial1`);
  await sync("A");
  const first = list().filter((f) => !known.has(f));
  for (const file of first) known.add(file);
  await add("A", "ACE2E Partial Two", `${W}/beta.html?nne2e=partial2`);
  await sync("A");
  const second = list().filter((f) => !known.has(f));
  if (!first.length || !second.length) throw new Error("partial-file fixture publications are missing");
  const complete = first.map((file) => [file, fs.readFileSync(file)]);
  for (const [file, full] of complete) fs.writeFileSync(file, full.subarray(0, full.length >> 1));
  const stub = second[0].replace(/\/([^/]+)$/, "/.$1.icloud");
  for (const file of second) fs.renameSync(file, `${file}.aside`);
  fs.writeFileSync(stub, "placeholder");
  await sync("B");
  b = await state("B");
  const partialOne = text(b.bookmarks).includes("Partial One");
  const partialTwo = text(b.bookmarks).includes("Partial Two");
  check("a half-copied file and an undownloaded one aren't applied", !partialOne && !partialTwo && b.pending === 1, text({ partialOne, partialTwo, pending: b.pending }));
  for (const [file, full] of complete) fs.writeFileSync(file, full);
  fs.unlinkSync(stub);
  for (const file of second) fs.renameSync(`${file}.aside`, file);
  const wholeFilesApplied = (replica) =>
    text(replica.bookmarks).includes("Partial One") && text(replica.bookmarks).includes("Partial Two") && replica.pending === 0;
  b = await settleReplica("complete files reach B", ["B"], () => state("B"), wholeFilesApplied);
  check("once they arrive whole, both apply", wholeFilesApplied(b));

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
  await add("A", "ACE2E Made While B Was Quit", `${W}/alpha.html?nne2e=whileQuit`);
  await removeBookmark("A", "ACE2E Second from A");
  const workspace = await peer("A").view();
  await peer("A").command("placeTabs", workspace.tabs.filter(({ pinned, row }) => pinned && row).map(({ id }) => id), { pinned: true, row: false });
  await peer("A").command("updateGroup", workspace.groups.find(({ name }) => name === "ACE2E Pinned Group").id,
    { name: "ACE2E Group Renamed", color: "green" });
  await sync("A");
  await sleep(5000);
  await start("B");
  const caughtUp = (replica) => text(replica.bookmarks).includes("Made While B Was Quit") &&
    !text(replica.bookmarks).includes("ACE2E Second from A") && replica.rows.length === 0 &&
    replica.pinned.some((url) => url.includes("row1")) && text(replica.groups).includes("ACE2E Group Renamed");
  [a, b] = await settleReplica("B catches up after relaunch", ["B", "A"], pair,
    ([left, right]) => caughtUp(right) && same(left, right));
  check("B, quit and relaunched, catches up: a new and a deleted bookmark, a row made a tile, a renamed group", caughtUp(b), text(publicState(b)));
  check("A and B converge after B's relaunch", same(a, b), text({ a: publicState(a), b: publicState(b) }));

  await start("C");
  await peer("C").open(`${W}/openc.html?nne2e=tabC`);
  await inHistory("C", `${W}/openc.html?nne2e=tabC`);
  check("C joins", (await peer("C").recover(phrase)).ok);
  await sync("C", "C", "A", "B", "C");
  if (legacyApp) {
    await until("current peer receives both original records", async () => (await primaryTabs("C")).length === 2, ["C", "A"], 45_000);
    check("current peer sees the primary once after the mixed cycle", text(await primaryTabs("C")) === text(await primaryTabs("A")));
    await openPrimary("B", "legacy-retained");
    await until("A receives the legacy peer's current device tabs", async () => text((await state("A")).remoteTabs).includes(primaryURL("legacy-retained")), ["B", "A"], 45_000);
  }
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
  if (legacyApp) a = await state("A");
  const aMenu = await peer("A").menu();
  check("A lists three devices, and two other devices' tabs roll up into Your Devices", a.devices.length === 3 && aMenu?.title === "Your Devices", text(aMenu));

  b = await state("B");
  await peer("B").stop(false);
  const off = await state("B");
  check("turning sync off on B leaves its bookmarks, history, settings, pinned tabs and passwords", same(b, off) && text(off.chromePasswords) === text(b.chromePasswords) && !off.enabled);
  check("B's key is gone from its data folder", !fs.readdirSync(DEV.B.dir).some((f) => f.startsWith("sync-key-")));
  await until("A observes B's retirement", async () => {
    const snapshot = await state("A");
    return !snapshot.devices.includes(b.deviceId) && !text(snapshot.remoteTabs).includes(b.deviceId);
  }, ["A"], 45_000);
  check("A drops B from its devices and its tabs", true);
  await add("B", "ACE2E Made While Off", `${W}/delta.html?nne2e=off`);
  await sync("A");
  check("what B does while off stays on B", !text((await state("A")).bookmarks).includes("Made While Off"));

  a = await state("A");
  const cBefore = await state("C");
  await peer("A").stop(true);
  const retirementProof = /^\.deleted-[a-z2-7]{26}-[a-z2-7]{26}(\.complete)?\.marker$/;
  const remaining = () => fs.readdirSync(FOLDER).filter((name) => !retirementProof.test(name));
  await until("A's chain leaves the folder", async () => remaining().length === 0, [], 60_000).catch(() => {});
  await sync("C");
  const cAfter = await state("C");
  check("A's Delete My Sync Data empties the folder", remaining().length === 0);
  check("C shows Dia's reset message and stops", cAfter.status === "reset" && /reset from another device/.test(cAfter.error ?? "") && !cAfter.enabled, text(cAfter.status));
  check("A and C keep all their data", same(a, await state("A")) && same(cBefore, cAfter));
} catch (error) {
  check("the run finished", false, error.stack);
} finally {
  await Promise.all(Object.values(apps).map((app) => app.quit().catch((e) => note(`quit ${app.pid}: ${e.message}`))));
  server.close();
  process.exitCode = report.summary() ? 0 : 1;
}
