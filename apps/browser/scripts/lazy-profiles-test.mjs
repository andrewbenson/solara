#!/usr/bin/env node
import { syncSuiteReady } from "../../../packages/sync/scripts/sync-suite.mjs";
import { escapeHtml } from "../../../scripts/lib/fixture-html.mjs";
import { command, workspace, profileFixture, profileStats as readStats, closeDriver, registrations } from "../../../scripts/lib/workspace-probe.mjs";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { parseArgs } from "node:util";

const help = `usage: node lazy-profiles-test.mjs <Debug Solara.app> [--runs 2] [--settle-ms 8000] [--usage-bin <acperf>] [--out <file>]
                                    [--only measure,sync,checks,webkit,warmup,deletion]

Profiles load when opened, end to end, in hidden scratch instances. Eight profiles (Default and seven more), each
with a pinned tab, a regular tab, a bookmark and the same unpacked MV3 extension, are made once in a fixture launch
with every profile loaded. Each run then starts from a copy of that fixture.

  measure  --runs pairs of launches, lazy then eager (settings.loadAllProfilesAtLaunch), interleaved: the engine
           profiles loaded (SolaraCEF.loadedProfiles, which loads nothing), the process tree, summed RSS and, with
           --usage-bin (an acperf binary from scripts/perf/acperf.swift), summed phys_footprint, after --settle-ms.
  sync     sync turned on with every profile loaded, then --runs pairs of launches with sync on, lazy then eager:
           launch memory, and that a sync cycle loads nothing; on the last lazy launch a cold profile is switched to
           and must sync once it loads
  checks   one lazy launch: the native bookmark projection, History and Bookmarks pages and favicons with an
           unloaded profile start nothing; the first switch to an unloaded profile commits the sidebar before its
           engine profile loads and its page arrives (timed); a return switch starts nothing; a pinned tab of an
           unloaded profile and a link opened into one load just that profile; a profile's history, bookmarks and
           favicon arrive once it opens; a bookmark added to an unloaded profile is accepted (whether it loads the
           profile is recorded); a private window of an unloaded profile works and closes; deleting an unused,
           never-loaded profile respects the Touch ID cleanup gate without loading it; turning the setting on loads the rest; quit
           is graceful; a relaunch on the same data loads only Default and the window's profile, with no crash.
  webkit   a WebKit-only launch on Default loads only Default in Chromium; a WebKit tab of an unloaded profile has
           no page until its window shows it; after the switch, the WebKit blocker (its state read from Default,
           which always loads) blocks an ad script while the page's own script loads (whether the switch loaded the
           profile in Chromium is recorded)
  warmup   the warm-ups, with no switch history at first: a lazy launch left idle past the idle delay loads nothing;
           a sidebar swipe that begins toward the next profile and is cancelled loads nothing (a gesture is never a
           trigger: loading during one made its events late); the pointer passing over two footer dots and coming back
           left to rest between them loads only that one. After a switch to
           a profile and back, a relaunch on that data loads only Default until the app has been idle, then exactly
           that profile (source "idle"). --runs pairs of launches with that history, warm-up off then on
           (SOLARA_PROFILE_WARMUP=0), sample the process tree after the idle delay and --settle-ms. The other parts
           run with the warm-up off, so they keep measuring lazy loading alone.

  deletion checks removal without a selector and the cleanup of a used profile across relaunch.

Writes JSON evidence to --out (default <scratch>/lazy-profiles.json). Scratch data is kept; the last line names it.
`;

const { values, positionals } = parseArgs({ allowPositionals: true, options: {
  help: { type: "boolean" }, runs: { type: "string", default: "2" }, "settle-ms": { type: "string", default: "8000" },
  "usage-bin": { type: "string" }, out: { type: "string" }, only: { type: "string" },
} });
const parts = new Set((values.only ?? "measure,sync,checks,webkit,warmup,deletion").split(",").map((part) => part.trim()));
assert.ok([...parts].every((part) => ["measure", "sync", "checks", "webkit", "warmup", "deletion"].includes(part)), "--only takes measure, sync, checks, webkit, warmup, deletion");
if (values.help || positionals.length !== 1) {
  process.stdout.write(help);
  process.exit(values.help ? 0 : 2);
}

const appPath = realpathSync(resolve(positionals[0]));
assert.ok(!appPath.startsWith("/Applications/") && !appPath.includes("/build-vista/"), "use an isolated build, never an installed or preview app");
const settle = Number(values["settle-ms"]);
const runs = Number(values.runs);
assert.ok(Number.isInteger(settle) && settle >= 1000 && settle <= 30000, "--settle-ms must be 1000..30000");
assert.ok(Number.isInteger(runs) && runs >= 1 && runs <= 5, "--runs must be 1..5");
const usageBin = values["usage-bin"] ? resolve(values["usage-bin"]) : null;
const { launch, session, sleep, crashReportsForInstance } = await import("../../../scripts/lib/instance.mjs");

const root = mkdtempSync(join(tmpdir(), "ac-lazy-profiles-"));
const out = resolve(values.out ?? join(root, "lazy-profiles.json"));
const report = { appPath, scratch: root, startedAt: new Date().toISOString(), settleMs: settle, fixture: null, measure: [], checks: [], summary: null, status: "running" };
const save = () => writeFileSync(out, JSON.stringify(report, null, 2) + "\n");

const profileIds = ["default", ...Array.from({ length: 7 }, (_, n) => `p-lazyprofiles-${n + 1}`)];
const engineOf = (id) => (id === "default" ? "" : id);
const sorted = (names) => [...new Set(names)].sort();
const same = (a, b) => JSON.stringify(sorted(a)) === JSON.stringify(sorted(b));

const scriptHits = [];
const server = createServer((req, res) => {
  const path = req.url.split("?")[0];
  if (path === "/xpopup/xpopup.js" || path === "/allowed.js") {
    scriptHits.push(req.url);
    res.writeHead(200, { "content-type": "text/javascript", "cache-control": "no-store" });
    return res.end("");
  }
  if (path === "/favicon.ico") {
    res.writeHead(200, { "content-type": "image/svg+xml" });
    return res.end(`<svg xmlns="http://www.w3.org/2000/svg" width="16" height="16"><rect width="16" height="16" fill="#3a7"/></svg>`);
  }
  res.writeHead(200, { "content-type": "text/html" });
  const scripts = path === "/webkit-unloaded" ? '<script src="/allowed.js?tag=webkit-unloaded"></script><script src="/xpopup/xpopup.js?tag=webkit-unloaded"></script>' : "";
  res.end(`<!doctype html><title>${escapeHtml(path)}</title><link rel="icon" href="/favicon.ico"><a id="child" target="_blank" href="/child${escapeHtml(path.replace(/\//g, "-"))}">child</a><p>lazy profile fixture</p>${scripts}`);
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const origin = `http://127.0.0.1:${server.address().port}`;

const extension = join(root, "extension");
mkdirSync(extension);
writeFileSync(join(extension, "manifest.json"), JSON.stringify({
  manifest_version: 3, name: "Lazy profile fixture", version: "1.0", permissions: ["storage"],
  background: { service_worker: "worker.js" },
}));
writeFileSync(join(extension, "worker.js"), [
  "chrome.runtime.onStartup.addListener(() => chrome.storage.local.set({ startedAt: Date.now() }));",
  "chrome.runtime.onInstalled.addListener(() => chrome.storage.local.set({ installedAt: Date.now() }));",
  "setInterval(() => chrome.storage.local.set({ beat: Date.now() }), 20000);",
].join("\n"));

const fixtureSession = (eager) => session({
  profiles: profileIds.map((id, index) => ({ id, name: `Profile ${index + 1}` })),
  windows: [{ id: "w1", profileId: "default", activeTabIds: Object.fromEntries(profileIds.map((id, index) => [id, `tab-${index}`])) }],
  tabs: profileIds.flatMap((profileId, index) => [
    { id: `pin-${index}`, profileId, pinned: true, url: `${origin}/pin-${index}`, title: `Pin ${index + 1}` },
    { id: `tab-${index}`, profileId, url: `${origin}/tab-${index}`, title: `Tab ${index + 1}` },
  ]),
  settings: { loadAllProfilesAtLaunch: eager, warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false, cliControl: false },
});

const warmupEnv = { SOLARA_NATIVE_SHELL: "1", SOLARA_SHELL_PANES: "1", SOLARA_NATIVE_PAGES_POOL: "1", SOLARA_TAB_POOL: "1" };
const env = { ...warmupEnv, SOLARA_PROFILE_WARMUP: "0" };
let app = null;

const resetNativeSession = (data) => {
  for (const suffix of ["", "-wal", "-shm"]) rmSync(join(data, `solara.sqlite${suffix}`), { force: true });
};

async function start(data, eager, { fresh = true, folder = null, warmup = false, initialSession = fixtureSession(eager), log } = {}) {
  const startedAt = Date.now();
  const base = warmup ? warmupEnv : env;
  if (fresh) resetNativeSession(data);
  app = await launch(appPath, { data, ...(fresh ? { session: initialSession } : {}), onboarded: true, probe: true, keepData: true, startTimeout: 60000, log,
    env: folder ? { ...base, SOLARA_SYNC_DEFAULT_FOLDER: folder, SOLARA_TEST_REAUTH: "granted" } : base,
  });
  return { pid: app.pid, readyMs: Date.now() - startedAt };
}

const readWorkspace = () => workspace(app);
const drive = (method, ...args) => command(app, method, ...args);
const profileProbe = (action, id, args) => profileFixture(app, action, id, args);
const addMark = async (profile, url) => JSON.parse((await profileProbe("mark", profile, { url })).results)[0];
const chrome = async () => (await closeDriver(app, "chrome")).windows;
const pointer = ({ x, y }) => app.probe("sidebar.driver", { action: "pointer", windowId: "w1", x, y });
const loadedNow = async () => sorted((await profileProbe("loaded")).names);
async function until(what, accept, timeout = 20000, interval = 50) {
  const deadline = Date.now() + timeout;
  let last;
  while (Date.now() < deadline) {
    assert.ok(app.alive, `${what}: the app died`);
    last = await accept();
    if (last) return last;
    await sleep(interval);
  }
  throw new Error(`${what}: deadline, last ${JSON.stringify(last)}`);
}

function processTree(rootPid) {
  const rows = execFileSync("ps", ["-axo", "pid=,ppid=,rss=,command="], { encoding: "utf8", timeout: 5000, maxBuffer: 1 << 26 })
    .split("\n").map((line) => /^\s*(\d+)\s+(\d+)\s+(\d+)\s+(.*)$/.exec(line))
    .filter(Boolean).map((m) => ({ pid: Number(m[1]), ppid: Number(m[2]), rssBytes: Number(m[3]) * 1024, command: m[4] }));
  const owned = new Set([rootPid]);
  for (let previous = -1; previous !== owned.size;) {
    previous = owned.size;
    for (const row of rows) if (owned.has(row.ppid)) owned.add(row.pid);
  }
  const processes = rows.filter((row) => owned.has(row.pid));
  let footprint = null;
  if (usageBin) {
    const usage = execFileSync(usageBin, ["rusage", ...processes.map((row) => String(row.pid))], { encoding: "utf8", timeout: 5000 })
      .trim().split("\n").filter(Boolean).map((line) => JSON.parse(line));
    footprint = { complete: processes.every((row) => usage.some((u) => u.pid === row.pid)), bytes: usage.reduce((sum, u) => sum + u.footprint, 0) };
  }
  const kind = (command) => /--type=([a-z-]+)/.exec(command)?.[1] ?? "browser";
  const kinds = {};
  for (const row of processes) {
    const k = /--extension-process/.test(row.command) ? "extension" : kind(row.command);
    kinds[k] = (kinds[k] ?? 0) + 1;
  }
  return { count: processes.length, kinds, rssBytes: processes.reduce((sum, row) => sum + row.rssBytes, 0), footprintBytes: footprint?.bytes ?? null, footprintComplete: footprint?.complete ?? null };
}

const step = async (name, body) => {
  const started = Date.now();
  const entry = { name, ok: false };
  report.checks.push(entry);
  try {
    Object.assign(entry, (await body()) ?? {});
    entry.ok = true;
  } catch (error) {
    entry.error = error.stack ?? String(error);
  }
  entry.ms = Date.now() - started;
  save();
  process.stdout.write(`${entry.ok ? "ok  " : "FAIL"} ${name}${entry.ok ? "" : `: ${String(entry.error).split("\n")[0]}`}\n`);
  return entry.ok;
};

const chromiumDir = (data, id) => join(data, "Chromium", id === "default" ? "Default" : `Profile ${id}`);

async function fixture() {
  const data = join(root, "fixture");
  const started = await start(data, true);
  await until("every profile loads", async () => same(await loadedNow(), profileIds.map(engineOf)), 60000, 250);
  const installed = {};
  cpSync(extension, join(app.probeData ?? app.data, "lazy-extension"), { recursive: true });
  for (const id of profileIds) {
    const result = await profileProbe("install", id);
    assert.ok(result && typeof result.id === "string", `extension install into ${id}: ${JSON.stringify(result)}`);
    installed[id] = result.id;
  }
  for (const id of profileIds) {
    await addMark(id, origin + "/mark-" + id);
  }
  for (const [index, id] of profileIds.entries()) {
    await drive("switchProfile", "w1", id);
    await until(id + " page title", async () => (await readWorkspace()).tabs["tab-" + index]?.title === "/tab-" + index, 30000, 200);
  }
  await drive("switchProfile", "w1", "default");
  await sleep(3000);
  const listed = {};
  for (const id of profileIds) {
    const result = await profileProbe("extensions", id);
    listed[id] = (result?.extensions ?? []).some((e) => e.id === installed[id]);
  }
  assert.ok(Object.values(listed).every(Boolean), `extension listed in every profile: ${JSON.stringify(listed)}`);
  await app.quit({ timeout: 30000, graceful: true });
  assert.ok(!app.alive, "fixture instance quit");
  app = null;
  report.fixture = { data, readyMs: started.readyMs, extensionIds: installed, listed };
  save();
  return data;
}

const copyFixture = (from, to) => execFileSync("cp", ["-Rc", from, to], { timeout: 120000 });

async function measure(from) {
  for (let run = 0; run < runs; run++) {
    for (const eager of [false, true]) {
      const mode = eager ? "eager" : "lazy";
      const data = join(root, `${mode}-${run + 1}`);
      copyFixture(from, data);
      const started = await start(data, eager);
      const expected = eager ? profileIds.map(engineOf) : [""];
      const loadedAt = Date.now();
      await until(`${mode} launch loads`, async () => same(await loadedNow(), expected), 60000, 250);
      const allLoadedMs = Date.now() - loadedAt + started.readyMs;
      await sleep(settle);
      const loaded = await loadedNow();
      const sample = processTree(app.pid);
      const entry = { mode, run: run + 1, readyMs: started.readyMs, expectedLoadedMs: allLoadedMs, loaded, expectedLoaded: same(loaded, expected), ...sample };
      report.measure.push(entry);
      save();
      process.stdout.write(`${mode} ${run + 1}: loaded ${loaded.length}, ${sample.count} processes ${JSON.stringify(sample.kinds)}, RSS ${(sample.rssBytes / 2 ** 20).toFixed(0)} MB, footprint ${sample.footprintBytes === null ? "n/a" : (sample.footprintBytes / 2 ** 20).toFixed(0) + " MB"}\n`);
      await app.quit({ timeout: 30000, graceful: true });
      assert.ok(!app.alive, `${mode} ${run + 1} quit`);
      app = null;
    }
  }
}

const syncState = () => profileProbe("syncState");
const folderListing = (folder) => execFileSync("find", [folder, "-type", "f", "-exec", "stat", "-f", "%N %z %m", "{}", "+"], { encoding: "utf8", timeout: 10000 }).trim().split("\n").filter(Boolean).map((line) => line.slice(folder.length + 1)).sort();
const syncFolder = join(root, "sync-folder");

async function syncFixture(from) {
  const data = join(root, "sync-fixture");
  copyFixture(from, data);
  mkdirSync(syncFolder);
  await start(data, true, { folder: syncFolder });
  await until("every profile loads", async () => same(await loadedNow(), profileIds.map(engineOf)), 60000, 250);
  const suite = await syncSuiteReady(app);
  const on = await suite.create();
  assert.deepEqual(on, { ok: true, error: null }, `turnOnSync ${JSON.stringify(on)}`);
  for (let i = 0; i < 3; i++) { await profileProbe("syncNow"); await sleep(1000); }
  const state = await until("sync settles", async () => { const s = await syncState(); return s.lastSyncedAt && s.status !== "updating" ? s : null; }, 60000, 500);
  const files = folderListing(syncFolder);
  await app.quit({ timeout: 30000, graceful: true });
  assert.ok(!app.alive, "sync fixture instance quit");
  app = null;
  report.syncFixture = { data, state, files: files.length };
  save();
  return data;
}

async function measureSync(from) {
  report.syncMeasure = [];
  for (let run = 0; run < runs; run++) {
    for (const eager of [false, true]) {
      const mode = eager ? "eager+sync" : "lazy+sync";
      const data = join(root, `${eager ? "eager" : "lazy"}-sync-${run + 1}`);
      copyFixture(from, data);
      const started = await start(data, eager, { folder: syncFolder });
      const expected = eager ? profileIds.map(engineOf) : [""];
      await until(`${mode} launch loads`, async () => same(await loadedNow(), expected), 60000, 250);
      await sleep(settle);
      await profileProbe("syncNow");
      const synced = await until(`${mode} sync cycle`, async () => { const s = await syncState(); return s.lastSyncedAt && s.status !== "updating" ? s : null; }, 60000, 500);
      await sleep(2000);
      const loaded = await loadedNow();
      const sample = processTree(app.pid);
      const entry = { mode, run: run + 1, readyMs: started.readyMs, loaded, expectedLoaded: same(loaded, expected), sync: synced, ...sample };
      report.syncMeasure.push(entry);
      save();
      process.stdout.write(`${mode} ${run + 1}: loaded ${loaded.length}, sync ${synced.status}, ${sample.count} processes, footprint ${sample.footprintBytes === null ? "n/a" : (sample.footprintBytes / 2 ** 20).toFixed(0) + " MB"}\n`);
      if (!eager && run === runs - 1) {
        await step("with sync on, an unloaded profile stays pending and syncs once it loads", async () => {
          assert.deepEqual(loaded, [""], "a sync cycle loads no other profile");
          assert.notEqual(synced.status, "stalled", `sync is not stalled by unloaded profiles: ${JSON.stringify(synced)}`);
          const target = profileIds[3];
          const before = folderListing(syncFolder);
          const t0 = Date.now();
          await drive("switchProfile", "w1", target);
          await until(`${target} loads`, async () => (await loadedNow()).includes(engineOf(target)), 30000, 100);
          const after = await until("a sync cycle after the load", async () => { const s = await syncState(); return s.lastSyncedAt > synced.lastSyncedAt && s.status !== "updating" ? s : null; }, 30000, 250);
          const files = folderListing(syncFolder);
          return { syncedAfterLoadMs: Date.now() - t0, before: synced, after, changedFiles: files.filter((f) => !before.includes(f)), loaded: await loadedNow() };
        });
      }
      await app.quit({ timeout: 30000, graceful: true });
      assert.ok(!app.alive, `${mode} ${run + 1} quit`);
      app = null;
    }
  }
}

function selector(dir) {
  const prefs = join(dir, "Preferences");
  return existsSync(prefs) && JSON.parse(readFileSync(prefs, "utf8")).webauthn?.touchid?.metadata_secret;
}

async function cleanupExpectation(dir) {
  const { mockKeychain } = await profileProbe("cleanup");
  assert.equal(typeof mockKeychain, "boolean");
  const persisted = await until("Touch ID selector persisted", () => selector(dir));
  if (!mockKeychain) return null;
  const reason = "scratch Chromium uses the mock keychain and cannot remove Touch ID passkeys";
  process.stdout.write(`SKIP successful removal with a persisted selector (${dir}): ${reason}\n`);
  return persisted;
}

async function verifyCleanup(data, engine, preserved) {
  const dir = chromiumDir(data, engine);
  if (preserved) {
    const prefix = `[store] couldn't delete profile data (${engine}): `;
    const failure = await until("profile cleanup refusal", () => app.output().split("\n").find(line => line.includes(prefix)));
    assert.deepEqual(failure.split(prefix)[1].trim().split(", "), ["Chromium Touch ID passkeys"]);
    assert.ok(selector(dir) === preserved, "refusal preserved the Touch ID selector");
  } else {
    await until("Chromium data removed", () => !existsSync(dir), 20000, 250);
    await until("profile cleanup queue drained", async () => (await profileProbe("cleanup")).pending.length === 0);
  }
  assert.deepEqual((await profileProbe("cleanup")).pending, preserved ? [engine] : []);
  const ledger = JSON.parse(readFileSync(join(data, "profile-data-tombstones.json"), "utf8"));
  assert.ok(ledger.deleted.includes(engine), "profile removal recorded");
}

async function deleteWithoutSelector() {
  const data = join(root, "delete-unloaded");
  const id = "p-no-selector";
  const dir = chromiumDir(data, id);
  await start(data, false, { initialSession: session({
    profiles: ["Personal", { id }], windows: [{ id: "w1" }], settings: { loadAllProfilesAtLaunch: false },
  }) });
  await until("only Default loaded", async () => same(await loadedNow(), [""]));
  assert.ok((await readWorkspace()).profiles[id]);
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "Preferences"), "{}", { flag: "wx" });
  assert.ok(!selector(dir));
  await drive("deleteProfile", id);
  await until("profile removed from workspace", async () => !(await readWorkspace()).profiles[id]);
  await verifyCleanup(data, id, null);
  assert.deepEqual(await loadedNow(), [""]);
  assert.equal((await app.quit()).how, "quit");
  app = null;
  await start(data, false, { fresh: false });
  assert.ok(!(await readWorkspace()).profiles[id]);
  assert.ok(!existsSync(dir), "deleted profile's data stays gone");
  await verifyCleanup(data, id, null);
  assert.equal((await app.quit()).how, "quit");
  app = null;
}

async function checks(from) {
  const data = join(root, "checks");
  copyFixture(from, data);
  const started = await start(data, false);
  report.checksInstance = { data, pid: started.pid };
  const expected = new Set([""]);
  const expectOnly = async (what) => {
    const loaded = await loadedNow();
    assert.deepEqual(loaded, sorted([...expected]), `${what}: loaded ${JSON.stringify(loaded)}, expected ${JSON.stringify(sorted([...expected]))}`);
    return loaded;
  };
  await until("launch loads Default only", async () => same(await loadedNow(), [...expected]), 60000, 250);

  await step("launch loads only the window's profile", async () => {
    await sleep(settle);
    return { loaded: await expectOnly("after settle"), processes: processTree(app.pid) };
  });

  const libraryOf = async (profileId) => {
    const book = await profileProbe("library", profileId);
    const document = JSON.parse(book.document ?? "{}");
    const nodes = Object.values(document.nodes ?? {});
    return { bookmarkRoot: !!document.roots?.[profileId], bookmark: nodes.some(n => n.url === origin + "/mark-" + profileId),
      historyReady: book.historyReady, history: book.history.length, visited: book.history.some(u => u.endsWith("/tab-" + profileIds.indexOf(profileId))) };
  };

  await step("passive reads of an unloaded profile start nothing", async () => {
    const target = profileIds[5];
    const library = await libraryOf(target);
    const favicons = (await profileProbe("library", target)).favicons;
    await app.probe("settings.write", { action: "openInternalPage", arguments: { page: "history" } });
    await app.probe("settings.write", { action: "openInternalPage", arguments: { page: "bookmarks" } });
    await sleep(settle);
    assert.equal(library.bookmark, true, "the unloaded profile's bookmark is in the native projection");
    const profileStats = await readStats(app, target);
    assert.deepEqual(profileStats, { historyPages: 0, bookmarks: 1 });
    return { library, favicons, profileStats, loaded: await expectOnly("after passive reads") };
  });

  const switchTimed = async (profileId, tabId, title) => {
    const t0 = Date.now();
    const engine = engineOf(profileId);
    const committed = await profileProbe("switch", profileId);

    const marks = { evalMs: Date.now() - t0, committed };
    await until(`${profileId} loads`, async () => (await loadedNow()).includes(engine), 30000, 25);
    marks.engineLoadedMs = Date.now() - t0;
    await until(`${profileId} shown in Chrome's window`, async () => (await chrome()).some((w) => w.profile === engine), 30000, 25);
    marks.chromeShownMs = Date.now() - t0;
    await until(`${tabId} page arrives`, () => readWorkspace().then(s => s.tabs[tabId]?.title === title), 30000, 25);
    marks.pageMs = Date.now() - t0;
    return marks;
  };

  await step("first switch to an unloaded profile", async () => {
    const target = profileIds[1];
    const before = await readWorkspace().then(s => s.tabs["tab-1"]?.title);
    const marks = await switchTimed(target, "tab-1", "/tab-1");
    expected.add(engineOf(target));
    assert.equal(marks.committed.selected, target);
    assert.equal(marks.committed.rows, 2);
    await sleep(settle);
    return { titleBefore: before, ...marks, loaded: await expectOnly("after first switch") };
  });

  await step("return switch starts nothing", async () => {
    await drive("switchProfile", "w1", "default");
    await until("Default shown", async () => (await chrome()).some((w) => w.profile === ""), 10000);
    await sleep(settle);
    return { loaded: await expectOnly("after return switch") };
  });

  await step("pinned tab of an unloaded profile", async () => {
    const target = profileIds[2];
    const t0 = Date.now();
    await drive("activate", "pin-2");
    expected.add(engineOf(target));
    await until("pin-2's profile loads", async () => (await loadedNow()).includes(engineOf(target)), 30000, 25);
    const engineLoadedMs = Date.now() - t0;
    await until("pin-2 page arrives", () => readWorkspace().then(s => s.tabs["pin-2"]?.title === "/pin-2"), 30000, 25);
    const pageMs = Date.now() - t0;
    const shown = await readWorkspace().then(s => s.windows.w1.profileId);
    await sleep(settle);
    return { engineLoadedMs, pageMs, shownProfile: shown, loaded: await expectOnly("after pinned tab") };
  });

  await step("link opened into an unloaded profile", async () => {
    const target = profileIds[3];
    const t0 = Date.now();
    const tabId = await drive("newTab", "w1", { url: origin + "/link-3", profileId: target, background: true });
    expected.add(engineOf(target));
    await until("link's profile loads", async () => (await loadedNow()).includes(engineOf(target)), 30000, 25);
    const engineLoadedMs = Date.now() - t0;
    await until("link page arrives", () => readWorkspace().then(s => s.tabs[tabId]?.title === "/link-3"), 30000, 50);
    const pageMs = Date.now() - t0;
    const { profileId, url } = (await readWorkspace()).tabs[tabId];
    const tab = { profileId, url };
    assert.equal(tab.profileId, target);
    await sleep(settle);
    return { tabId, engineLoadedMs, pageMs, tab, loaded: await expectOnly("after link") };
  });

  await step("a page link in a newly loaded profile", async () => {
    const page = await app.page("/pin-2");
    try { await page.eval(`document.getElementById("child").click(); true`, { timeout: 5000, userGesture: true }); }
    finally { page.close(); }
    const child = await until("child tab", async () => Object.values((await readWorkspace()).tabs).find(t => t.url === origin + "/child-pin-2"), 15000, 100);
    assert.equal(child.profileId, profileIds[2]);
    return { child, loaded: await expectOnly("after page link") };
  });

  await step("history, bookmarks and favicons of a profile arrive once it opens", async () => {
    const target = profileIds[5];
    const before = await libraryOf(target);
    const marks = await switchTimed(target, "tab-5", "/tab-5");
    expected.add(engineOf(target));
    const after = await until("history view of the opened profile", async () => { const l = await libraryOf(target); return l.historyReady && l.visited ? l : null; }, 20000, 200);
    const favicon = await until("favicon of the opened profile", () => readWorkspace().then(s => s.tabs["tab-5"]?.favicon ?? null), 20000, 200).catch(() => null);
    await drive("switchProfile", "w1", "default");
    await sleep(settle);
    return { before, after, favicon, ...marks, loaded: await expectOnly("after opening a profile's library") };
  });

  await step("a bookmark added to an unloaded profile", async () => {
    const target = profileIds[4];
    const id = await addMark(target, origin + "/cold-mark");
    const shown = await until("bookmark in the projection", async () => Object.values(JSON.parse((await profileProbe("library", target)).document).nodes).some(n => n.url === origin + "/cold-mark"), 20000, 200);
    await sleep(settle);
    const loaded = await loadedNow();
    const loadedForWrite = loaded.includes(engineOf(target));
    if (loadedForWrite) expected.add(engineOf(target));
    return { id, shown, loadedForWrite, loaded: await expectOnly("after a bookmark write") };
  });

  await step("private window of an unloaded profile", async () => {
    const original = profileIds[6];
    const windowId = await drive("createWindow", { incognito: true, profileId: original });
    expected.add(engineOf(original));
    const tabId = await drive("newTab", windowId, { url: origin + "/private-6" });
    await until("private page arrives", () => readWorkspace().then(s => s.tabs[tabId]?.title === "/private-6"), 30000, 100);
    const loadedWhileOpen = await expectOnly("private window open");
    await drive("closeWindow", windowId);
    await until("private window closed", () => readWorkspace().then(s => !s.windows[windowId]), 10000);
    await sleep(2000);
    return { windowId, tabId, loadedWhileOpen, loaded: await expectOnly("after private window") };
  });

  let preserved;
  await step("cleanup of an unused, never-loaded profile", async () => {
    const target = profileIds[7];
    const dir = chromiumDir(data, target);
    assert.ok(existsSync(dir), `fixture had ${dir}`);
    preserved = await cleanupExpectation(dir);
    await drive("deleteProfile", target);
    await until("profile gone from the store", () => readWorkspace().then(s => !s.profiles[target]), 10000);
    await verifyCleanup(data, target, preserved);
    await sleep(2000);
    return { dir, removed: !existsSync(dir), loaded: await expectOnly("after deletion") };
  });

  await step("setting on loads every remaining profile", async () => {
    await drive("updateSettings", { loadAllProfilesAtLaunch: true });
    for (const id of profileIds.slice(0, 7)) expected.add(engineOf(id));
    await until("all remaining profiles load", async () => same(await loadedNow(), [...expected]), 30000, 100);
    await drive("updateSettings", { loadAllProfilesAtLaunch: false });
    return { loaded: await expectOnly("after setting") };
  });

  await step("quit is graceful", async () => {
    const { pid, launchedAt } = app;
    const result = await app.quit({ timeout: 30000, graceful: true });
    assert.equal(result?.how, "quit", `quit ended by ${result?.how}`);
    app = null;
    const crashes = crashReportsForInstance(data, pid, launchedAt);
    assert.deepEqual(crashes, []);
    return { pid, how: result.how, crashes };
  });

  await step("relaunch loads only the window's profile", async () => {
    const relaunched = await start(data, false, { fresh: false });
    const windowProfile = await readWorkspace().then(s => s.windows.w1?.profileId ?? null);
    const want = sorted(["", engineOf(windowProfile ?? "default")]);
    await until("relaunch loads", async () => (await loadedNow()).includes(want.at(-1)), 60000, 250);
    await sleep(settle);
    const loaded = await loadedNow();
    assert.deepEqual(loaded, want);
    const profiles = await readWorkspace().then(s => s.profileOrder);
    assert.ok(!profiles.includes(profileIds[7]), "deleted profile stays deleted");
    await verifyCleanup(data, profileIds[7], preserved);
    const { pid, launchedAt } = app;
    const result = await app.quit({ timeout: 30000, graceful: true });
    assert.equal(result?.how, "quit", `relaunch quit ended by ${result?.how}`);
    app = null;
    const crashes = crashReportsForInstance(data, pid, launchedAt);
    assert.deepEqual(crashes, []);
    return { readyMs: relaunched.readyMs, windowProfile, loaded, profiles, how: result.how, crashes };
  });
  if (app) {
    await app.quit({ timeout: 30000, graceful: true });
    app = null;
  }
}

async function webkitInUnloadedProfile(from) {
  const data = join(root, "webkit-unloaded");
  copyFixture(from, data);
  const target = profileIds[3];
  const tabId = "wk-unloaded";
  resetNativeSession(data);
  app = await launch(appPath, { data, onboarded: true, probe: true, keepData: true, startTimeout: 60000, env,
    session: session({
      profiles: profileIds.map((id, index) => ({ id, name: `Profile ${index + 1}` })),
      windows: [{ id: "w1", profileId: "default", activeTabIds: { default: "wk-default", [target]: tabId } }],
      tabs: [
        { id: "wk-default", profileId: "default", url: `${origin}/webkit-default`, title: "WebKit", engine: "webkit" },
        { id: tabId, profileId: target, url: `${origin}/webkit-unloaded`, title: "WebKit", engine: "webkit" },
      ],
      settings: { pageEngine: "webkit", loadAllProfilesAtLaunch: false, warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false, cliControl: false },
    }),
     });
  await step("a WebKit-only profile gets WebKit blocking, with the blocker's state read from Default", async () => {
    const status = () => profileProbe("blocker");
    const ready = await until("the WebKit blocker is ready", async () => { const s = await status(); return s.ready && !s.preparing ? s : null; }, 150000, 500);
    const atLaunch = await loadedNow();
    const registered = async () => (await registrations(app)).some(page => page.tabId === tabId);
    const hiddenPage = await registered();
    await drive("switchProfile", "w1", target);
    await until("the WebKit page of the switched-to profile is up", registered, 30000, 250);
    const loadedWhenShown = await loadedNow();

    await sleep(2500);
    assert.deepEqual(atLaunch, [""], "a WebKit-only launch loads only Default in Chromium");
    assert.equal(hiddenPage, false, "a WebKit tab of a profile no window shows has no page yet");
    assert.ok(scriptHits.includes("/allowed.js?tag=webkit-unloaded"), "the page's own script loads");
    assert.equal(scriptHits.includes("/xpopup/xpopup.js?tag=webkit-unloaded"), false, "the ad script is blocked");
    return { atLaunch, hiddenPage, loadedWhenShown, targetLoadedInChromium: loadedWhenShown.includes(engineOf(target)),
      blocker: { ready: ready.ready, generation: ready.generation, enabled: ready.enabled }, hits: scriptHits.filter((u) => u.includes("webkit-unloaded")) };
  });
  await app.quit({ timeout: 30000, graceful: true });
  app = null;
}

const warmupState = async () => (await profileProbe("warmup")).state;

async function warmups(from) {
  const data = join(root, "warmup");
  copyFixture(from, data);
  rmSync(join(data, "profile-warmup.json"), { force: true });
  await start(data, false, { warmup: true });
  report.warmupInstance = { data };
  const expected = new Set([""]);
  const expectOnly = async (what) => {
    const loaded = await loadedNow();
    assert.deepEqual(loaded, sorted([...expected]), `${what}: loaded ${JSON.stringify(loaded)}, expected ${JSON.stringify(sorted([...expected]))}`);
    return loaded;
  };
  const loads = (engine, what, timeout = 10000) => until(what, async () => (await loadedNow()).includes(engine), timeout, 50);

  await step("warm-up: with no switch history, an idle launch loads nothing more", async () => {
    await until("launch loads Default", async () => same(await loadedNow(), [""]), 60000, 250);
    const idle = await until("idle check done", async () => { const s = await warmupState(); return s.idleDone ? s : null; }, 30000, 250);
    await sleep(2000);
    assert.deepEqual(idle.warmed, []);
    return { state: idle, loaded: await expectOnly("after the idle delay") };
  });

  await step("warm-up: a swipe that begins toward a profile and is cancelled loads nothing", async () => {
    const target = profileIds[1];
    await until("Chrome window", async () => (await chrome()).find((w) => w.hasRoot && w.profile === ""), 10000, 100);
    const steps = [{ phase: "began", dx: 0, dy: 0 }, { phase: "changed", dx: -8, dy: 0 }, { phase: "changed", dx: -6, dy: 0 }, { phase: "cancelled", dx: 0, dy: 0 }]
      .map((s, i) => ({ ...s, atMs: i * 16, timestampMs: i * 16 }));
    const simulated = (await app.probe("input.swipe", { windowId: "w1", x: 120, y: 400, steps, ignorePreference: true }, { timeout: 15000 })).where;
    await sleep(2000);
    const shown = await readWorkspace().then(s => s.windows.w1.profileId);
    assert.equal(shown, "default", "a cancelled swipe switches nothing");
    const state = await warmupState();
    assert.deepEqual(state.warmed, []);
    return { target, simulated: { events: simulated?.events?.length ?? null, error: simulated?.error ?? null }, state, loaded: await expectOnly("after the swipe") };
  });

  await step("warm-up: resting on a footer dot loads that profile, passing over others loads nothing", async () => {
    const passed = profileIds[2];
    const rested = profileIds[3];
    const passedAfter = profileIds[4];
    const column = await until("sidebar footer dots", async () => {
      const c = (await profileProbe("dots")).sidebar;
      return c?.chrome?.dots?.length ? c : null;
    }, 10000, 200);
    const center = (id) => {
      const dot = column.chrome.dots.find((d) => d.id === id);
      assert.ok(dot, `dot for ${id}`);
      return { x: column.frame[0] + dot.rect[0] + dot.rect[2] / 2, y: column.frame[1] + dot.rect[1] + dot.rect[3] / 2 };
    };
    const before = await warmupState();
    const entered = !!await pointer(center(passed));
    await sleep(60);
    await pointer(center(passedAfter));
    await sleep(60);
    await pointer(center(rested));

    assert.equal(entered, true, "devSetPointer");
    const t0 = Date.now();
    expected.add(engineOf(rested));
    await loads(engineOf(rested), "the rested-on profile loads");
    const loadedMs = Date.now() - t0;
    await pointer({ x: 900, y: 600 });
    await sleep(1500);
    const state = await warmupState();
    assert.deepEqual(state.warmed.slice(before.warmed.length).map((w) => [w.engine, w.source]), [[engineOf(rested), "footer"]]);
    return { loadedMs, dots: column.chrome.dots.map((d) => d.id), state, loaded: await expectOnly("after the footer hover") };
  });

  const recent = profileIds[6];
  await step("warm-up: a switch is remembered, and a relaunch warms exactly that profile once idle", async () => {
    await drive("switchProfile", "w1", recent);
    await loads(engineOf(recent), "the switched-to profile loads", 30000);
    await drive("switchProfile", "w1", "default");
    await sleep(1000);
    const remembered = (await warmupState()).recent;
    assert.deepEqual(remembered.slice(0, 2), ["default", recent]);
    const result = await app.quit({ timeout: 30000, graceful: true });
    assert.equal(result?.how, "quit");
    app = null;
    await start(data, false, { fresh: false, warmup: true });
    const t0 = Date.now();
    await until("relaunch loads Default", async () => (await loadedNow()).includes(""), 60000, 250);
    await loads(engineOf(recent), "the most recent other profile warms", 40000);
    const warmedAfterMs = Date.now() - t0;
    await sleep(2000);
    const state = await warmupState();
    const loaded = await loadedNow();
    assert.deepEqual(loaded, sorted(["", engineOf(recent)]));
    assert.deepEqual(state.warmed.map((w) => [w.engine, w.source]), [[engineOf(recent), "idle"]]);
    const afterLaunchS = state.warmed[0].at - state.startedAt;
    assert.ok(afterLaunchS >= 10, `the idle warm-up started ${afterLaunchS.toFixed(1)} s after the warm-up started, before the idle delay`);
    await app.quit({ timeout: 30000, graceful: true });
    app = null;
    return { remembered, warmedAfterMs, afterLaunchS, state, loaded };
  });

  report.warmupMemory = [];
  for (let run = 0; run < runs; run++) {
    for (const on of [false, true]) {
      const copy = join(root, `warmup-memory-${on ? "on" : "off"}-${run + 1}`);
      copyFixture(data, copy);
      const started = Date.now();
      app = await launch(appPath, { data: copy, onboarded: true, probe: true, keepData: true, startTimeout: 60000,
        env: on ? warmupEnv : env,  });
      await until("memory launch loads Default", async () => (await loadedNow()).includes(""), 60000, 250);
      if (on) await until("idle warm-up", async () => (await loadedNow()).includes(engineOf(recent)), 40000, 250);
      else await sleep(Math.max(0, 12000 - (Date.now() - started)));
      await sleep(settle);
      const loaded = await loadedNow();
      const sample = processTree(app.pid);
      report.warmupMemory.push({ mode: on ? "warm" : "lazy", run: run + 1, loaded, ...sample });
      save();
      process.stdout.write(`warm-up ${on ? "on " : "off"} ${run + 1}: loaded ${JSON.stringify(loaded)}, ${sample.count} processes, RSS ${(sample.rssBytes / 2 ** 20).toFixed(0)} MB, footprint ${sample.footprintBytes === null ? "n/a" : (sample.footprintBytes / 2 ** 20).toFixed(0) + " MB"}\n`);
      await app.quit({ timeout: 30000, graceful: true });
      app = null;
    }
  }
}

async function deleteUsedLazyProfile() {
  const data = join(root, "delete-lazy");
  await start(data, false, { initialSession: session({
    windows: [{ id: "w1" }],
    tabs: [{ id: "default-tab", url: `${origin}/default` }],
    settings: { loadAllProfilesAtLaunch: false, warnBeforeQuitting: false },
  }) });
  const id = await drive("createProfile", { name: "Opened lazy profile" });
  const engine = (await readWorkspace()).profiles[id].dataId ?? id;
  assert.ok(!(await loadedNow()).includes(engine), "new lazy profile is unloaded");
  const dir = chromiumDir(data, engine);
  await drive("switchProfile", "w1", id);
  const tab = await drive("newTab", "w1", { profileId: id, url: origin + "/delete-lazy" });
  await until("lazy profile page loads", () => readWorkspace().then(s => s.tabs[tab]?.title === "/delete-lazy"));
  assert.ok((await loadedNow()).includes(engine), "opening the page loads the lazy profile");
  assert.ok(existsSync(dir), `used lazy profile has a Chromium directory: ${dir}`);
  const preserved = await cleanupExpectation(dir);
  await drive("deleteProfile", id);
  await until("profile gone from the store", () => readWorkspace().then(s => !s.profiles[id]));
  if (preserved) await verifyCleanup(data, engine, preserved);
  else await until("profile cleanup admits the deletion", async () =>
    !existsSync(dir) || app.output().includes(`[store] couldn't delete profile data (${engine}): Chromium deletion pending restart`), 20000, 250).catch(() => {});
  assert.equal((await app.quit()).how, "quit");
  app = null;
  await start(data, false, { fresh: false, log: join(data, "relaunch.out.log") });
  await verifyCleanup(data, engine, preserved);
  assert.ok(await readWorkspace().then(s => !s.profiles[id]), "deleted lazy profile stays deleted");
  assert.equal((await app.quit()).how, "quit");
  app = null;
  return { id, dir };
}

try {
  const from = [...parts].some((part) => part !== "deletion") ? await fixture() : null;
  if (parts.has("measure")) await measure(from);
  if (parts.has("sync")) await measureSync(await syncFixture(from));
  if (parts.has("checks")) await checks(from);
  if (parts.has("webkit")) await webkitInUnloadedProfile(from);
  if (parts.has("warmup")) await warmups(from);
  if (parts.has("deletion")) {
    await step("remove an unloaded profile without a selector and drain the queue", deleteWithoutSelector);
    if (app) {
      await app.quit({ timeout: 30000, graceful: true });
      app = null;
    }
    await step("check used lazy profile cleanup across relaunch", deleteUsedLazyProfile);
  }
  const all = () => [...report.measure, ...(report.syncMeasure ?? [])];
  const pick = (mode, key) => all().filter((m) => m.mode === mode).map((m) => m[key]);
  const median = (list) => { const s = [...list].filter((v) => v !== null).sort((a, b) => a - b); return s.length ? s[Math.floor((s.length - 1) / 2)] : null; };
  report.summary = Object.fromEntries(["lazy", "eager", "lazy+sync", "eager+sync"].map((mode) => [mode, {
    loaded: pick(mode, "loaded").map((l) => l.length), processes: pick(mode, "count"), rssMB: pick(mode, "rssBytes").map((b) => Math.round(b / 2 ** 20)),
    footprintMB: pick(mode, "footprintBytes").map((b) => (b === null ? null : Math.round(b / 2 ** 20))),
    medianFootprintMB: median(pick(mode, "footprintBytes")) === null ? null : Math.round(median(pick(mode, "footprintBytes")) / 2 ** 20),
    medianRssMB: Math.round(median(pick(mode, "rssBytes")) / 2 ** 20),
  }]));
  const failed = report.checks.filter((c) => !c.ok).map((c) => c.name);
  const unexpected = all().filter((m) => !m.expectedLoaded).map((m) => `${m.mode} ${m.run}`);
  report.status = failed.length || unexpected.length ? `failed: ${[...failed, ...unexpected.map((u) => `${u} loaded set`)].join(", ")}` : "passed";
  save();
  process.stdout.write(`${JSON.stringify(report.summary)}\n${report.status}; evidence ${out}\n`);
  process.exitCode = report.status === "passed" ? 0 : 1;
} catch (error) {
  report.status = "failed";
  report.error = error.stack ?? String(error);
  save();
  process.stderr.write(`${report.error}\nevidence ${out}\n`);
  process.exitCode = 1;
} finally {
  if (app) await app.quit({ timeout: 30000, graceful: true }).catch(() => {});
  await new Promise((done) => server.close(done));
}
