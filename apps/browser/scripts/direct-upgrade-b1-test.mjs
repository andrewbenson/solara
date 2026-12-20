import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { chmodSync, copyFileSync, cpSync, existsSync, mkdirSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { join, resolve } from "node:path";
import { assertNativeLaunch, launch, session, sleep, isAlive, uiGateLaunching, uiGateWatch } from "../../../scripts/lib/instance.mjs";
import { fixtureChainTag, sealLocalFixture } from "../../../packages/sync/scripts/local-sync-fixture.mjs";
import { syncSuite } from "../../../packages/sync/scripts/sync-suite.mjs";

const [command, archivesArg, workArg, candidateArg, ...selected] = process.argv.slice(2);
if (!["capture", "verify"].includes(command) || !archivesArg || !workArg || (command === "verify" && !candidateArg)) {
  throw new Error("Usage: node direct-upgrade-b1-test.mjs capture|verify <archives> <scratch> [candidate Debug app] [version...]");
}
const archives = resolve(archivesArg);
const work = resolve(workArg);
const versions = ["0.4.0", "0.4.10", "0.4.11", "0.5.0-nightly.6"];
const now = Date.now();
const tab = "b1-archive-tab";
const page = "data:text/html,<title>B1 archive</title>";
const iconPage = "http://127.0.0.1:1/b1-launch-icon";
const bookmark = "https://archive-fixture.invalid/bookmark";
const history = "https://archive-fixture.invalid/history";
const retired = "https://archive-fixture.invalid/retired";
const download = "b1-fixture.bin";
const favicon = "data:image/png;base64," + readFileSync(new URL("../assets/site-icons/github.png", import.meta.url)).toString("base64");
const device = "b1fixture";
const profileKey = "prof:b1profile";
const journalTitles = ["B1 consolidated journal edit", "B1 individual journal edit"];
const extensionId = "a".repeat(32);
const digest = (bytes) => createHash("sha256").update(bytes).digest("hex");
const bundleVersion = (app) => execFileSync("plutil", ["-extract", "CFBundleShortVersionString", "raw",
  join(app, "Contents/Info.plist")], { encoding: "utf8" }).trim();

function hasArchivedBookmark(node) {
  if (!node || typeof node !== "object") return false;
  const url = typeof node.url === "string" && URL.parse(node.url);
  if (url && url.host === "archive-fixture.invalid" && url.href === bookmark) return true;
  return Object.values(node).some(hasArchivedBookmark);
}

function write(dir, name, value) {
  writeFileSync(join(dir, name), typeof value === "string" ? value : JSON.stringify(value), { mode: 0o600 });
}

const json = (dir, name) => JSON.parse(readFileSync(join(dir, name), "utf8"));
const notes = (version) => ({ version: 1, lastVersion: version, pending: null });
const row = (url) => ({ url, title: "Archived visit", lastVisit: now, visitTimes: [now], visits: 1 });

function seedLegacyDocuments(dir, version) {
  const bookmarks = {
    nodes: {
      "bm-bar": { kind: "folder", id: "bm-bar", title: "Bookmarks Bar", parentId: null, children: ["bm-archived"], addedAt: now },
      "bm-other": { kind: "folder", id: "bm-other", title: "Other Bookmarks", parentId: null, children: [], addedAt: now },
      "bm-archived": { kind: "url", id: "bm-archived", title: "Archived bookmark", url: bookmark, parentId: "bm-bar", addedAt: now },
    },
    roots: { default: { bar: "bm-bar", other: "bm-other" } },
  };
  write(dir, "bookmarks.json", { version: 2, bookmarks });
  write(dir, "history.json", { version: 2, history: { default: [row(history)], "b1-retired": [row(retired)] } });
  write(dir, "profile-data-tombstones.json", { deleted: ["b1-retired"], aliases: ["b1-retired"] });
  write(dir, "onboarding.json", { version: 1, completedAt: now, introMusicMuted: true });
  write(dir, "live.json", {
    folders: { b1: { id: "b1", profileId: "default", kind: "documents", name: "Archived Live Folder", sources: [], createdAt: now } },
    folderOrder: ["b1"], accounts: {},
  });
  writeLaunchLook(dir);
  write(dir, "switches-cache.json", { version: 1, switches: { updatePrewarm: false, launchTab: true } });
  write(dir, "favicons-default.json", {});
  if (version !== "0.4.0") write(dir, "release-notes.json", notes(version));
}

function writeLaunchLook(dir) {
  write(dir, "launch-look.json", { version: 2, themes: [{ tab, page, color: "#123456" }],
    favicons: { images: [favicon], profiles: { "": { pages: { [page]: 0, [iconPage]: 0 }, srcs: {} } }, themes: {} } });
}

function seedSync(dir, version, previous) {
  const entropy = Buffer.alloc(32, 42);
  const native = version === "0.4.11" || version.includes("nightly");
  const local = (doc, kind, part, sealed = native) => {
    const body = JSON.stringify(doc);
    const stem = sealed ? `${kind}.v2` : "state";
    return sealLocalFixture(entropy, sealed ? JSON.stringify({ sealedPasswords: 1, body }) : body, part ? `${stem}.${part}` : stem);
  };
  function seedPending(previous) {
    const batches = journalTitles.map((name, offset) => ({
      v: 1, kind: "log", device, seq: previous + offset + 1, at: now + offset,
      ops: [{ k: profileKey, h: `${(now + offset).toString(36).padStart(9, "0")}.0000.${device}`,
        v: { n: name, c: "#666666", d: true } }],
    }));
    write(dir, "sync-journal.nns", local({ journal: { app: [batches[0]] } }, "journal", undefined, false));
    write(dir, `sync-journal-b-006100700070-${previous + 2}.nns`, local({ journal: { app: [batches[1]] } }, "journal", `b.app.${previous + 2}`));
  }
  if (previous !== undefined) return seedPending(previous);
  const folder = join(dir, "sync-folder");
  mkdirSync(join(folder, fixtureChainTag(entropy)), { recursive: true });
  write(dir, "sync.json", {
    v: 1, enabled: true, folder, deviceId: device, types: { passwords: false, extensions: true },
    profiles: { default: { syncId: "b1profile", enabled: true } }, seqs: { app: 0 },
    setupAt: now, lastSyncedAt: 0, joining: false,
  });
  const app = { seq: 0, vv: {}, extra: {}, records: {}, files: {}, base: {}, damaged: {}, seen: {}, outbox: [], unapplied: [], joined: true };
  writeFileSync(join(dir, `sync-key-${device}`), entropy, { mode: 0o600 });
  write(dir, "sync-state.nns", local({ app, "~n": 1, "~epoch": "b1", "~device": device }, "state"));
  write(dir, "sync-state-d-b1fixture-1-b1-1.nns",
    local({ app: { records: {}, base: {}, files: {} } }, "state", "d.b1fixture.1.b1.1"));
  seedPending(0);
  write(dir, "sync-pw-ledger.json", { v: native ? 2 : 1, profiles: {} });
  write(dir, "sync-extensions.json", { generation: 1, profiles: { "": { [extensionId]: { kind: "uninstalled", g: 1 } } } });
}

async function until(label, read, allowed = () => true, timeout = 20000) {
  const deadline = Date.now() + timeout;
  let last;
  do {
    try {
      const result = await read();
      if (result !== undefined && allowed(result)) return result;
    } catch (error) { last = error.message; }
    await sleep(150);
  } while (Date.now() < deadline);
  assert.fail(`${label}: no matching observation${last ? ` (${last})` : ""}`);
}

async function capture(version) {
  const app = join(archives, version, "Solara.app");
  const binary = join(app, "Contents/MacOS/Solara");
  const dir = join(work, version, "archived");
  const log = join(work, version, "archived.log");
  assert.ok(!existsSync(dir), "the archive must start with fresh scratch data");
  mkdirSync(dir, { recursive: true });
  assert.equal(bundleVersion(app), version);
  if (version === "0.4.0" || version === "0.4.10") assert.ok(existsSync(join(app, "Contents/Resources/main.jsbundle")), "missing historical bundle");
  execFileSync("codesign", ["--verify", "--strict", app]);
  seedLegacyDocuments(dir, version);
  seedSync(dir, version);
  const sessionFile = session({
    profiles: ["B1 Archived profile"], windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: tab } }],
    tabs: [{ id: tab, url: page, title: "B1 archive" }], settings: { appearance: "dark", searchSuggestions: false },
  });
  write(dir, "session.json", sessionFile);
  write(dir, "downloads.json", { version: 2, downloads: [{ id: "wk-download-b1", state: "finished", filename: download, url: bookmark, path: join(dir, "b1-fixture.bin") }] });
  write(dir, "b1-fixture.bin", "synthetic download");
  await uiGateLaunching(binary);
  execFileSync("open", ["-g", "-n", "--env", "SOLARA_BACKGROUND=1", "--env", `SOLARA_DATA_DIR=${dir}`,
    "--env", "SOLARA_ACCEPT_EXTERNAL_URLS=0", "--env", `SOLARA_REACT_NATIVE=${version === "0.4.0" || version === "0.4.10" ? "1" : "0"}`,
    "--stdout", log, "--stderr", log, app]);
  let pid;
  let syncWritten = false;
  try {
    pid = await until(`${version} owns its scratch data`, () => Number(readFileSync(join(dir, "solara.lock"), "utf8")),
      (i) => Number.isSafeInteger(i) && i > 1 && execFileSync("ps", ["-p", String(i), "-o", "comm="], { encoding: "utf8" }).trim() === binary);
    uiGateWatch(pid, dir);
    await until(`${version} wrote its own compatibility exports`, () => [json(dir, "session.json"), json(dir, "downloads.json")],
      ([workspace, downloads]) => workspace.nativeExport?.scope === "everything" && downloads.nativeExport?.scope === "everything");
    assert.ok(json(dir, "session.json").tabs.some(({ id }) => id === tab));
    assert.ok(json(dir, "downloads.json").downloads.some(({ filename }) => filename === download));
    try {
      await until(`${version} checkpointed sync`, () => json(dir, "sync.json"), (doc) => doc.lastSyncedAt > 0, 10000);
      syncWritten = true;
    } catch (error) {
      console.log(`${version}: ${error.message}; retaining source-derived sync fixture`);
    }
  } finally {
    if (pid && isAlive(pid)) {
      const comm = execFileSync("ps", ["-p", String(pid), "-o", "comm="], { encoding: "utf8" }).trim();
      assert.equal(comm, binary);
      process.kill(pid, "SIGTERM");
      await until(`${version} exited`, () => !isAlive(pid), Boolean, 8000);
    }
  }

  const fixture = join(work, version, "fixture");
  mkdirSync(fixture);
  seedLegacyDocuments(fixture, version);
  seedSync(fixture, version);
  const sources = ["session.json", "downloads.json"];
  if (version === "0.4.0" && existsSync(join(dir, "release-notes.json")) && json(dir, "release-notes.json").lastVersion === version) sources.push("release-notes.json");
  if (syncWritten) {
    sources.push("sync.json", "sync-state.nns");
    sources.push(...readdirSync(dir).filter((name) => name.startsWith("sync-state-d-") || name.startsWith("sync-journal")));
    for (const name of readdirSync(fixture).filter((name) => name.startsWith("sync-state-d-") || name.startsWith("sync-journal"))) rmSync(join(fixture, name));
    cpSync(join(dir, "sync-folder"), join(fixture, "sync-folder"), { recursive: true });
  }
  for (const name of sources) copyFileSync(join(dir, name), join(fixture, name));
  const archived = Object.fromEntries(sources.map((name) => [name, digest(readFileSync(join(fixture, name)))]));
  write(join(work, version), "manifest.json", { version, archived, capturedFromSource: readdirSync(fixture).filter((name) => !Object.hasOwn(archived, name)) });
  console.log(`PASS ${version} writer exports: ${Object.keys(archived).join(", ")}`);
}

const syncEvidence = (data) => Object.fromEntries(readdirSync(data, { withFileTypes: true }).filter((entry) => entry.isFile() && entry.name.startsWith("sync")).map(({ name }) => name)
  .sort().map((name) => [name, digest(readFileSync(join(data, name)))]));

async function verify(version) {
  const fixture = join(work, version, "fixture");
  const data = join(work, version, "candidate");
  cpSync(fixture, data, { recursive: true, errorOnExist: true, force: false });
  chmodSync(data, 0o700);
  const manifest = json(join(work, version), "manifest.json");
  for (const [name, expected] of Object.entries(manifest.archived)) {
    assert.equal(digest(readFileSync(join(data, name))), expected, `${version} archived ${name}`);
  }
  if (!Object.hasOwn(manifest.archived, "sync.json") && !existsSync(join(data, "sync-journal-b-006100700070-2.nns"))) {
    rmSync(join(data, "sync-journal-b-006100700070-1.nns"));
    seedSync(data, version);
  }
  if (!Object.hasOwn(manifest.archived, "launch-look.json")) writeLaunchLook(data);
  writeFileSync(join(data, ".solara-probe-scratch"), "", { mode: 0o600 });
  const protectedFiles = ["session.json", "bookmarks.json", "history.json", "profile-data-tombstones.json",
    "onboarding.json", "release-notes.json", "live.json", "switches-cache.json", "launch-look.json", "favicons-default.json"];
  const protectedBytes = () => protectedFiles.map((name) => readFileSync(join(data, name)));
  const source = protectedBytes();
  const expectedTab = json(data, "session.json").tabs.find(({ id }) => id === tab);
  assert.equal(expectedTab?.url, page);
  const suite = `solara-b1-upgrade-${process.pid}-${version}`;
  const savedSync = json(data, "sync.json");
  const previous = savedSync.seqs.app;
  if (previous > 0) {
    assert.equal(readFileSync(join(data, "sync-journal.nns")).length, 0);
    seedSync(data, version, previous);
  }
  write(data, "sync.json", { ...savedSync, folder: join(data, "sync-folder"), lastSyncedAt: 0 });
  const sync = syncEvidence(data);
  const flags = Object.fromEntries(["SOLARA_NATIVE_WINDOW_LAYOUT", "SOLARA_NATIVE_SHELL", "SOLARA_NATIVE_PAGES_POOL",
    "SOLARA_SHELL_PANES", "SOLARA_SHELL_MAIN_TOP", "SOLARA_NATIVE_TOP_STRIP", "SOLARA_NATIVE_BOOKMARKS_BAR",
    "SOLARA_NATIVE_BOOKMARKS", "SOLARA_TAB_POOL", "SOLARA_NATIVE_SIDEBAR_ADDRESS", "SOLARA_NATIVE_SYNC"].map((key) => [key, "0"]));
  let app;
  const start = (env = {}) => launch(candidateArg, {
    data, keepData: true, ready: false, probe: true,
    env: { SOLARA_REACT_NATIVE: null, SOLARA_LAUNCH_SWITCHES_DEFAULTS: suite,
      SOLARA_SYNC_DEFAULT_FOLDER: join(data, "sync-folder"), ...flags, ...env },
  });
  const snapshot = () => app.probe("state.snapshot", {
    fields: ["windows.shell", "windows.visible", "tabs.title", "tabs.url", "root.downloads", "root.onboarding"],
  }, { timeout: 10000 });
  const archivedTab = ({ tabs }) => tabs.find(({ id }) => id === tab);
  const journalPublications = async () => {
    const { batches } = await syncSuite(app).folderEvidence("app");
    return batches.filter((batch) => batch.device === device && batch.seq > previous && batch.operations.some(({ key, value }) =>
      key === profileKey && journalTitles.includes(value?.n))).sort((a, b) => a.seq - b.seq);
  };
  const bothJournalEdits = (batches) => batches.length >= journalTitles.length;
  const extensionPublications = async () => {
    const { batches } = await syncSuite(app).folderEvidence("default");
    return batches.filter((batch) => batch.device === device && batch.seq > (savedSync.seqs["p:b1profile"] ?? 0))
      .flatMap(({ operations }) => operations).filter(({ key }) => key === `ext:${extensionId}`);
  };
  const faviconCache = () => app.probe("window.fixture", { action: "favicon", url: iconPage });
  const stop = async () => {
    assert.equal((await app.quit()).how, "quit");
    app = null;
  };
  try {
    app = await start({ SOLARA_LAUNCH_SWITCHES_OPTION: "1" });
    const safe = await until("safe mode store", () => app.probe("storeUnavailable.state"), (result) => result.storeOpened);
    assert.equal(safe.safeMode, true);
    assertNativeLaunch(safe);
    const held = await snapshot();
    assert.ok(!archivedTab(held), "safe mode skips the archive workspace");
    assert.ok(held.downloads.finished > 0, "safe mode admits legacy downloads");
    assert.equal((await faviconCache()).uri, null);
    await stop();
    assert.deepEqual(protectedBytes(), source);
    assert.deepEqual(syncEvidence(data), sync);

    write(data, "solara.sqlite.importing", "incomplete import");
    const marker = join(data, "sync-test-reached");
    write(data, "sync-test-arm", "");
    const transport = join(data, "sync-folder");
    const writable = (path, enabled) => {
      for (const entry of readdirSync(path, { withFileTypes: true })) {
        if (entry.isDirectory()) writable(join(path, entry.name), enabled);
      }
      chmodSync(path, enabled ? 0o700 : 0o500);
    };
    writable(transport, false);
    try {
      app = await start({ SOLARA_SYNC_TEST_BOUNDARY: "journalPublished" });
      await until("the imported bookmark is durable before interrupting sync",
        () => json(join(data, "Chromium", "Default"), "Bookmarks"), hasArchivedBookmark, 45000);
    } finally {
      writable(transport, true);
    }
    const request = syncSuite(app).sync().catch(() => null);
    await until("first legacy edit reached the publication boundary", () => readFileSync(marker, "utf8"),
      (value) => value === "journalPublished", 60000);
    app.kill("SIGKILL");
    await until("interrupted process exited", () => !app.alive, Boolean, 8000);
    await app.quit({ timeout: 1000 });
    await request;
    app = null;

    app = await start();
    const opened = await until("native workspace", snapshot, (result) =>
      archivedTab(result) != null && result.windows.find(({ id }) => id === "w1")?.shell?.contract?.nativeLayout);
    const workspace = await app.probe("window.fixture", { action: "view", windowId: "w1" });
    assert.equal(workspace.tabs[tab]?.url, expectedTab.url);
    assert.ok(opened.downloads.finished > 0);
    assert.ok(opened.windows.find(({ id }) => id === "w1").shell.contract.nativeLayout);
    assert.equal(opened.onboarding.state.active, false);
    await until("release notes track the new build", () => json(data, "release-notes.json"),
      (document) => document.lastVersion === bundleVersion(candidateArg));
    assert.equal((await faviconCache()).uri, favicon);
    await until("superseded standalone favicon cache is cleaned", () => !existsSync(join(data, "favicons-default.json")), Boolean);
    assert.equal(existsSync(join(data, "solara.sqlite.importing")), false);
    const live = await until("the archived Live Folder", () => app.probe("live.snapshot"), (result) => result.folders.some(({ id }) => id === "b1"));
    assert.deepEqual(live.folders.map(({ id }) => id), ["b1"]);
    const library = await until("the archived library", () => app.probe("settings.library"), (result) =>
      hasArchivedBookmark(JSON.parse(result.document)) && result.history.some(({ url }) => url === history));
    assert.ok(library.history.every(({ url }) => url !== retired));
    await until("the archived sync replica checkpoints in Swift", () => app.probe("sync.status"),
      (result) => result.engine === "swift" && result.status === "updated", 60000);
    assert.equal(json(data, "sync.json").deviceId, savedSync.deviceId);
    assert.ok(json(data, "sync.json").lastSyncedAt > 0);
    assert.ok(json(data, "sync.json").seqs.app >= previous + 2);
    const published = await until("both nonempty encrypted legacy journal edits publish", journalPublications, bothJournalEdits);
    assert.deepEqual(published.map(({ seq, operations }) => [seq, operations[0]?.value?.n]),
      journalTitles.map((title, index) => [previous + index + 1, title]));
    const extensions = await until("the legacy extension removal publishes", extensionPublications, (ops) => ops.length > 0);
    assert.deepEqual(extensions, [{ key: `ext:${extensionId}`, value: { removed: true } }]);
    assert.equal(json(data, "sync-extensions.json").profiles[""][extensionId], undefined);
    await stop();
    app = await start();
    assert.ok((await until("workspace after normal relaunch", snapshot, (result) => archivedTab(result) != null)).downloads.finished > 0);
    await until("the relaunched replica completes a Swift cycle", async () => {
      await syncSuite(app).sync();
      return app.probe("sync.status");
    }, (result) => result.engine === "swift" && result.status === "updated", 60000);
    assert.deepEqual(await journalPublications(), published, "relaunch leaves one publication for each original edit");
    assert.deepEqual(await extensionPublications(), extensions);
    await stop();
    assert.equal(json(data, "sync.json").deviceId, savedSync.deviceId);
    console.log(`PASS ${version} Safe Mode, interrupted import and publication, exactly-once legacy journal replay, extension removal, and normal relaunch`);
  } finally {
    if (app) await app.quit();
    try { execFileSync("defaults", ["delete", suite], { stdio: "ignore" }); } catch {}
  }
}

mkdirSync(work, { recursive: true });
async function verifyInterrupted() {
  const data = join(work, "interrupted", "candidate");
  mkdirSync(data, { recursive: true, mode: 0o700 });
  write(data, ".solara-probe-scratch", "");
  const capture = join(data, "writer.json");
  execFileSync(process.execPath, ["--no-warnings", "--import", "./test-fixtures/test-loader.mjs", "--test",
    "--test-name-pattern=interrupted first checkpoint after Stop", "test-fixtures/sync/engineRecovery.test.mjs"], {
    cwd: new URL("../", import.meta.url), env: { ...process.env, SOLARA_CHECKPOINT_CAPTURE: capture },
  });
  const { metadata, batches, remote } = json(data, "writer.json");
  const folder = join(data, "sync-folder");
  const entropy = Buffer.alloc(32, 42);
  write(data, "sync.json", { ...metadata, folder });
  write(data, "sync-state.nns", "");
  writeFileSync(join(data, `sync-key-${metadata.deviceId}`), entropy, { mode: 0o600 });
  for (const [name, body] of batches) {
    const [scope] = Object.keys(body.journal);
    write(data, name, sealLocalFixture(entropy, JSON.stringify(body), `state.b.${scope}.1`));
  }
  for (const { scope, payload } of remote) {
    const tag = fixtureChainTag(entropy, "scope/" + scope);
    const directory = join(folder, fixtureChainTag(entropy), tag);
    mkdirSync(directory, { recursive: true });
    const id = fixtureChainTag(entropy, "fixture/" + payload);
    writeFileSync(join(directory, id + ".nns"), Buffer.from(sealLocalFixture(entropy, payload, id, tag), "base64"));
  }
  for (let attempt = 0; attempt < 2; attempt++) {
    const before = json(data, "sync.json").lastSyncedAt;
    const instance = await launch(candidateArg, { data, keepData: true, ready: false, probe: true,
      env: { SOLARA_SYNC_DEFAULT_FOLDER: folder } });
    try {
      await until("interrupted writer completes a native checkpoint", () => json(data, "sync.json"),
        (doc) => doc.enabled && doc.deviceId === metadata.deviceId && doc.lastSyncedAt > before && doc.checkpointFormat === 1, 60000);
      assert.ok(readFileSync(join(data, "sync-state.nns")).length > 0);
      assert.equal(json(data, "sync.json").profiles.default.syncId, metadata.profiles.default.syncId);
    } finally { await instance.quit(); }
  }
  console.log("PASS interrupted first checkpoint with authenticated app and profile journals");
}


const cases = command === "capture" ? versions : [...versions, "0.5.0-nightly.9", "interrupted"];
const targets = selected.length ? selected : cases;
assert.ok(targets.every((version) => cases.includes(version)), "unknown release version");
let failures = 0;
for (const version of targets) {
  try {
    if (command === "capture") await capture(version);
    else if (version === "interrupted") await verifyInterrupted();
    else if (version === "0.5.0-nightly.9") {
      const source = process.env.SOLARA_NIGHTLY9_APP ?? join(archives, version, "Solara.app");
      assert.equal(bundleVersion(source), version);
      execFileSync(process.execPath, [fileURLToPath(new URL("../../../packages/sync/scripts/native-installation-recovery-e2e.mjs", import.meta.url)),
        candidateArg, join(work, version), "segmentedUpgrade", "pairedUpgrade", "movedUpgrade"],
        { stdio: "inherit", env: { ...process.env, SOLARA_UPGRADE_SOURCE: source } });
    } else await verify(version);
  } catch (error) {
    failures++;
    console.error(`FAIL ${version}`, error);
  }
}
assert.equal(failures, 0, "direct-upgrade matrix failures");
