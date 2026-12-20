#!/usr/bin/env node
import { fixtureProbe } from "../../../scripts/lib/driver-b-probe.mjs";
import { jsLiteral } from "../../../scripts/lib/evalArgs.mjs";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { createHash, randomUUID } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const CHECKS = {
  "delete-loaded": "Loaded Chromium stays queued until restart; WebKit removed now; two relaunches keep A gone and survivors intact",
  "delete-unloaded": "Materialize A, quit, startup production delete without loading A: queue drains in-session; relaunch keeps A gone",
  "crash-before-relaunch": "Crash with loaded Chromium pending restart; first unarmed launch drains the durable orphan and preserves survivors",
  "crash-after-tombstone": "Crash after reserve, recover the durable orphan on an unarmed launch",
  default: "Shared Default remains live; its final reference durably clears a 513-deep bookmark tree and retains Chromium/Default",
  "default-write-failure": "A real bookmark-file replacement failure retains the durable Default orphan; relaunch retries the clear",
};
const pause = (ms) => new Promise((done) => setTimeout(done, ms));
const json = JSON.stringify;
const engineOf = (profile) => (profile.dataId ?? profile.id) === "default" ? "" : (profile.dataId ?? profile.id);
const remaining = (deadline, cap) => {
  const ms = Math.min(cap, deadline - Date.now());
  if (ms <= 0) throw new Error("outer check deadline exceeded");
  return ms;
};

export function parseChecks(args) {
  for (const arg of args) assert.ok(Object.hasOwn(CHECKS, arg), `unknown check ${arg} (--list)`);
  return args.length ? [...new Set(args)] : Object.keys(CHECKS);
}

export function webkitIdentifier(data, engine) {
  const bytes = createHash("sha256").update(`solara.webkit|${data}|${engine}`).digest().subarray(0, 16);
  bytes[6] = (bytes[6] & 15) | 80;
  bytes[8] = (bytes[8] & 63) | 128;
  const hex = bytes.toString("hex");
  return [hex.slice(0, 8), hex.slice(8, 12), hex.slice(12, 16), hex.slice(16, 20), hex.slice(20)].join("-");
}

export function retiredEngines(ledger) {
  if (Array.isArray(ledger) && ledger.every((id) => typeof id === "string")) return ledger;
  assert.ok(ledger && Array.isArray(ledger.deleted) && Array.isArray(ledger.reserved), "invalid deletion ledger");
  const all = [...ledger.deleted, ...ledger.reserved];
  assert.ok(all.every((id) => typeof id === "string"), "invalid deletion ledger names");
  return all;
}

export function pendingRestartLogged(output, engine) {
  const marker = `[store] couldn't delete profile data (${engine}): `;
  return output.split("\n").some((line) => {
    const at = line.indexOf(marker);
    return at >= 0 && line.slice(at + marker.length).trim() === "Chromium deletion pending restart";
  });
}

export function reportLeftovers(paths, say, exists = existsSync) {
  const leftovers = [...new Set(paths)].filter((path) => exists(path)).sort();
  for (const path of leftovers) say(`[profile-delete] leftover ${path}`);
  return leftovers;
}

export function assertPendingCrash(record, output, exists = existsSync) {
  assert.ok(output.split("\n").some((line) => line.trim() === `[profile-delete] point pending-restart ${record.dirs.engine}`), "target pending-restart crash hook fired");
  assert.ok(pendingRestartLogged(output, record.dirs.engine), "target Chromium completed with only pending restart");
  assert.ok(exists(record.dirs.chromium), "Chromium directory still needs deletion after crash");
  for (const path of record.dirs.webkit) assert.ok(!exists(path), `WebKit removed before pending-restart crash: ${path}`);
}

export function assertRetired(state, record) {
  assert.ok(!state.profiles[record.profile.id], "deleted profile absent from native store");
  assert.ok(!Object.values(state.profiles).some((p) => p.id === record.profile.id || engineOf(p) === record.dirs.engine), "no live profile reuses retired profile or data identity");
}

export function bookmarkChainApplied(payload, engine, operations) {
  const entry = payload.engines.find((item) => item.view.engine === engine);
  if (!entry || entry.view.inFlightTarget != null || entry.view.failedPushes !== 0) return false;
  const nodes = new Map(entry.base.map((node) => [node.id, node]));
  for (const operation of operations) {
    const parent = operation.parent === "bar" || operation.parent === "other"
      ? `${operation.parent}@${engine || "default"}` : operation.parent;
    const node = nodes.get(operation.id);
    if (node?.kind !== "folder" || node.title !== operation.t || node.parent !== parent
      || !nodes.get(parent)?.children?.includes(operation.id)) return false;
  }
  return nodes.get(operations.at(-1)?.id)?.children?.length === 0;
}

export async function waitFor(what, read, { timeout = 10000, alive = () => true } = {}) {
  const deadline = Date.now() + timeout;
  let last;
  let lastError;
  while (Date.now() < deadline) {
    assert.ok(alive(), `${what}: app exited`);
    let expiration, monitor;
    let expired = false;
    try {
      last = await Promise.race([
        Promise.resolve().then(() => read(remaining(deadline, 3000))),
        new Promise((_done, fail) => {
          expiration = setTimeout(() => { expired = true; fail(new Error(`${what}: deadline after ${timeout} ms`)); }, remaining(deadline, timeout));
          monitor = setInterval(() => {
            try { assert.ok(alive(), `${what}: app exited`); } catch (error) { fail(error); }
          }, 50);
        }),
      ]);
    } catch (error) {
      if (expired || error.appDied || !alive()) throw error;
      last = undefined;
      lastError = error.message;
    } finally {
      clearTimeout(expiration);
      clearInterval(monitor);
    }
    assert.ok(alive(), `${what}: app exited`);
    if (last) return last;
    await pause(Math.min(75, Math.max(0, deadline - Date.now())));
  }
  throw new Error(`${what}: deadline after ${timeout} ms; last ${jsLiteral(last)}${lastError ? `; last error ${lastError}` : ""}`);
}

export class Run {
  constructor(ctx, data) {
    Object.assign(this, ctx);
    this.data = data;
    this.home = mkdtempSync(join(tmpdir(), "ac-profile-delete-home-"));
    this.app = null;
    this.deadline = Date.now() + 120000;
    this.webkitPaths = new Set();
  }
  time(cap = 3000) { return remaining(this.deadline, cap); }
  alive = () => !!this.app?.alive;
  drive(action, args = {}, timeout = 3000) {
    assert.ok(this.alive(), "app exited before probe");
    return fixtureProbe(this.app, { windowId: this.window, action, ...args }, { timeout: this.time(timeout) });
  }
  workspace(action = "state", args = {}) {
    return this.app.probe("settings.workspace", { action, ...args }, { timeout: this.time(4000) });
  }
  wait(what, read, timeout = 10000) {
    return waitFor(what, read, { timeout: this.time(timeout), alive: this.alive });
  }
  async start(crashPoint = "", fresh = false, deleteUnloaded = "") {
    this.app = await this.launch(this.appPath, {
      data: this.data, keepData: true, onboarded: true, probe: true, ready: false,
      startTimeout: this.time(20000),
      switches: "--enable-features=EncryptBookmarks:stage/write_both_read_prefer_encrypted",
      ...(fresh ? { session: this.session({ windows: [{ id: "w1" }], settings: { loadAllProfilesAtLaunch: false, warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false } }) } : {}),
      env: { HOME: this.home, CFFIXED_USER_HOME: this.home, SOLARA_NATIVE_BOOKMARKS: "1", SOLARA_NATIVE_SHELL: "1", SOLARA_SHELL_PANES: "1", SOLARA_NATIVE_PAGES_POOL: "1", SOLARA_TAB_POOL: "1", SOLARA_TEST_KEYCHAIN: "file", SOLARA_TEST_REKEY: "1", SOLARA_TEST_PROFILE_DELETE_CRASH: crashPoint, SOLARA_TEST_PROFILE_DELETE_UNLOADED: deleteUnloaded, SOLARA_TEST_REKEY_CRASH: "", SOLARA_TEST_REKEY_FAIL_AFTER_KEY: "", SOLARA_TEST_KEYCHAIN_FAIL: "" },
    });
    this.data = realpathSync(this.data);
    this.window = await this.wait("main window", async () => {
      const s = await this.workspace();
      return Object.keys(s.windows).find((id) => !s.windows[id].incognito);
    }, 20000);
    const status = await this.wait("native workspace", () => this.drive("workspaceStatus"));
    assert.ok(status.active && status.frozen === false && !status.safeMode, `native workspace required: ${jsLiteral(status)}`);
    this.bundleId = status.bundleId;
    assert.equal(this.bundleId, "network.benson.solara.dev", "pass a Debug dev app");
    await this.native();
    assert.equal(status.pool, true, "native pool serves both engines");
  }
  async bookmarkSnapshot(profileId) {
    const { snapshot } = await this.drive("bookmarkWriter", { profileId });
    return { ...snapshot, document: JSON.parse(snapshot.document) };
  }
  async applyBookmarks(profileId, ops) {
    await this.wait(`${profileId} native bookmark writer ready`, async (timeout) => {
      const { state, snapshot } = await this.drive("bookmarkWriter", { profileId }, timeout);
      return state.state === "owned" && (snapshot.readyForSync ?? snapshot.ready) && snapshot;
    }, 20000);
    const { snapshot: { engine, generation } } = await this.drive("bookmarkWriter", { profileId });
    const requestId = randomUUID();
    writeFileSync(join(this.data, `mutations-${requestId}.json`), json([{ method: "applyBookmarkOperations", args: [ops] }]), { flag: "wx" });
    const receipt = await this.drive("bookmarkMutations", { profileId, requestId, engine, generation }, 10000);
    return JSON.parse(receipt.results)[0];
  }
  async bookmarkTree(engine) {
    const result = await this.drive("bookmarkTree", { engine });
    if (result.error) throw new Error(result.error);
    return JSON.parse(result.tree);
  }
  persistedBookmarks(record) {
    return JSON.parse(readFileSync(join(record.dirs.chromium, "Bookmarks"), "utf8"));
  }
  async native() {
    const snapshot = { data: await this.workspace() };
    assert.ok(snapshot?.data?.profiles && Array.isArray(snapshot.data.orphanedProfileData), "native snapshot lacks workspace data");
    if (this.bundleId) for (const profile of Object.values(snapshot.data.profiles)) this.directories(profile);
    return snapshot.data;
  }
  async profilesMatch() {
    const native = await this.native();
    await this.wait("ProbeHost profile identities match native store", async (timeout) => {
      const probe = await this.app.snapshot({ fields: ["root.profiles"] }, { timeout });
      const expected = Object.values(native.profiles).map((p) => [p.id, p.name, p.dataId ?? p.id]).sort();
      const actual = probe.profiles.map((p) => [p.id, p.name, p.dataId]).sort();
      return probe.consistent && json(expected) === json(actual);
    });
    return native;
  }
  async create(name, shareWith) {
    const { id } = await this.app.probe("settings.write", { action: "create", arguments: { name, ...(shareWith ? { shareWith } : {}) } });
    const state = await this.profilesMatch();
    assert.equal(state.profiles[id]?.name, name);
    return state.profiles[id];
  }
  directories(profile) {
    const engine = engineOf(profile);
    const identifier = webkitIdentifier(this.data, engine);
    const library = join(this.home, "Library", "WebKit");
    const webkit = [join(library, "WebsiteDataStore", identifier), join(library, this.bundleId, "WebsiteDataStore", identifier)];
    for (const path of webkit) this.webkitPaths.add(path);
    return { engine, chromium: join(this.data, "Chromium", engine ? `Profile ${engine}` : "Default"), webkit };
  }
  async page(profile, engine, suffix) {
    return (await this.drive("profilePage", { profileId: profile.id, engine, url: `${this.origin}/${suffix}` })).id;
  }
  async readPage(tab, expression, suffix) {
    const profileId = (await this.workspace()).tabs[tab].profileId;
    await this.workspace("switchProfile", { windowId: this.window, profileId });
    await this.app.probe("page.driver", { action: "activate", windowId: this.window, tabId: tab });
    const read = async (code, timeout) => {
      const { value } = await this.drive("fixturePage", { tabId: tab, method: "evaluate", arguments: [`post('result', JSON.stringify(${code}))`] }, timeout);
      return typeof value === "string" ? JSON.parse(value) : value;
    };
    await this.wait(`page ${suffix}`, (timeout) => read(`location.href === ${jsLiteral(`${this.origin}/${suffix}`)} && document.readyState === 'complete'`, timeout));
    return read(expression);
  }
  receiptFiles(engine) {
    const digest = createHash("sha256").update(engine).digest("hex");
    return [`history-import-${digest}-${"0".repeat(64)}.json`, `history-removals-${digest}.json`]
      .map((name) => join(this.data, name));
  }
  async seed(profile, name) {
    const record = { profile, name, dirs: this.directories(profile), pages: {} };
    for (const engine of ["chromium", "webkit"]) {
      const suffix = `${name}-${engine}`;
      const tab = await this.page(profile, engine, suffix);
      const value = `${name}:${engine}`;
      const planted = await this.readPage(tab, `(() => { document.cookie = 'g6=${value}; Path=/; Max-Age=86400; SameSite=Lax'; localStorage.setItem('g6', '${value}'); return { cookie: document.cookie, storage: localStorage.getItem('g6') }; })()`, suffix);
      const live = (await this.drive("poolPages")).pages;
      assert.equal(live.find((page) => page.tabId === tab)?.engine, engine, `${suffix} uses its requested native engine`);
      assert.equal(planted.storage, value);
      assert.ok(planted.cookie.split("; ").includes(`g6=${value}`));
      record.pages[engine] = { tab, suffix, value };
    }
    await this.wait(`${name} engine directories materialized`, async () => existsSync(record.dirs.chromium) && record.dirs.webkit.some(existsSync));
    record.presentWebKit = record.dirs.webkit.filter(existsSync);
    for (const path of this.receiptFiles(record.dirs.engine)) writeFileSync(path, "[]");
    this.rep.log(`${name} directories`, record.dirs);
    await this.intact(record);
    return record;
  }
  async intact(record) {
    for (const path of this.receiptFiles(record.dirs.engine)) assert.ok(existsSync(path), `live profile receipt missing: ${path}`);
    assert.ok(existsSync(record.dirs.chromium), `${record.name} Chromium directory retained`);
    for (const path of record.presentWebKit) assert.ok(existsSync(path), `${record.name} WebKit directory retained: ${path}`);
    for (const { tab, suffix, value } of Object.values(record.pages)) {
      const data = await this.readPage(tab, "({ cookie: document.cookie, storage: localStorage.getItem('g6') })", suffix);
      assert.equal(data.storage, value, `${suffix} localStorage`);
      assert.ok(data.cookie.split("; ").includes(`g6=${value}`), `${suffix} cookie: ${data.cookie}`);
    }
  }
  ledger() { return retiredEngines(JSON.parse(readFileSync(join(this.data, "profile-data-tombstones.json"), "utf8"))); }
  async flush() { assert.equal((await this.workspace("flush")).result, "saved", "native store durably flushed"); }
  async remove(profile) { await this.drive("retireProfile", { profileId: profile.id }); }
  async selector(record) {
    const file = join(record.dirs.chromium, "Preferences");
    return this.wait("persisted Touch ID selector", async () =>
      existsSync(file) && JSON.parse(readFileSync(file, "utf8")).webauthn?.touchid?.metadata_secret);
  }
  async refused(record, selector) {
    const engine = record.dirs.engine;
    const prefix = `[store] couldn't delete profile data (${engine}): `;
    const failures = await this.wait("profile cleanup refusal", async () => {
      const line = this.app.output().split("\n").findLast(line => line.includes(`Solara[${this.app.pid}:`) && line.includes(prefix));
      return line && line.split(prefix)[1].trim().split(", ");
    }, 15000);
    assert.deepEqual(failures, ["Chromium Touch ID passkeys"]);
    assert.ok(await this.selector(record) === selector, "selector preserved after cleanup refusal");
    await this.queued(record);
    await this.webkitGone(record);
    await this.flush();
    const { DatabaseSync } = await import("node:sqlite");
    const db = new DatabaseSync(join(this.data, "solara.sqlite"), { readOnly: true });
    try {
      const queue = JSON.parse(db.prepare("SELECT value FROM workspace WHERE key = 'orphanedProfileData'").get().value);
      assert.ok(queue.includes(engine), "cleanup obligation survives a durable flush");
    } finally { db.close(); }
  }
  async drained(engine) {
    await this.wait(`orphan ${engine || "Default"} acknowledged by native cleanup`, async () => {
      const state = await this.native();
      return !state.orphanedProfileData.includes(engine) && state;
    }, 15000);
    for (const path of this.receiptFiles(engine)) assert.ok(!existsSync(path), `deleted profile receipt remains: ${path}`);
  }
  async loaded(record) {
    await this.intact(record);
    const pages = (await this.drive("poolPages")).pages;
    for (const [engine, { tab }] of Object.entries(record.pages)) {
      assert.equal(pages.find((page) => page.tabId === tab)?.engine, engine, `A has a live ${engine} page before deletion`);
    }
  }
  async queued(record) {
    const state = await this.native();
    assertRetired(state, record);
    assert.ok(state.orphanedProfileData.includes(record.dirs.engine), "deleted data queued before engine acknowledgement");
    assert.ok(this.ledger().includes(record.dirs.engine), "deleted identity retired immediately");
  }
  async webkitGone(record) {
    for (const path of record.dirs.webkit) assert.ok(!existsSync(path), `deleted WebKit directory absent: ${path}`);
    assert.equal((await this.drive("webKitStore", { engine: record.dirs.engine })).exists, false, "WebKit identifier removed");
  }
  async pendingLoaded(record) {
    await this.wait("loaded Chromium cleanup completed pending restart", async () => pendingRestartLogged(this.app.output(), record.dirs.engine), 15000);
    await this.queued(record);
    await this.webkitGone(record);
  }
  async startupDeleted(record) {
    assert.ok(this.app.output().split("\n").some((line) => line.trim().endsWith(`[profile-delete] point delete-unloaded ${record.profile.id}`)), "unloaded profile deleted by production command before startup services");
    assertRetired(await this.native(), record);
    assert.ok(this.ledger().includes(record.dirs.engine), "unloaded profile identity retired");
  }
  async closePages(record, fallback) {
    await this.drive("unloadProfile", { profileId: record.profile.id, fallback: fallback.profile.id });
    await this.pagesClosed(record);
  }
  async pagesClosed(record) {
    const state = await this.native();
    assert.ok(!Object.values(state.tabs).some((tab) => tab.profileId === record.profile.id), "A has no tabs to restore");
    assert.ok(!Object.values(state.windows).some((window) => window.profileId === record.profile.id), "A is not selected");
    assert.equal(state.profileOrder.indexOf(record.profile.id), 0, "A is outside the selected profile's prepared neighbour");
    await this.wait("A has no live pooled pages", async () => {
      const pages = (await this.drive("poolPages")).pages;
      return !pages.some((page) => Object.values(record.pages).some(({ tab }) => tab === page.tabId));
    });
    assert.ok(existsSync(record.dirs.chromium), "A's materialized Chromium directory exists before quitting");
    for (const path of record.presentWebKit) assert.ok(existsSync(path), "A's WebKit directory exists before quitting");
  }
  async gone(record) {
    const state = await this.profilesMatch();
    assertRetired(state, record);
    assert.ok(!existsSync(record.dirs.chromium), "deleted Chromium directory absent");
    await this.webkitGone(record);
    assert.ok(this.ledger().includes(record.dirs.engine), "deleted id remains retired in ledger");
    assert.deepEqual(state.orphanedProfileData, [], "nothing queued");
  }
  async unused(record) {
    const created = await this.create("A", record.profile.id);
    assert.notEqual(created.id, record.profile.id, "profile id never reused");
    assert.notEqual(engineOf(created), record.dirs.engine, "data id never reused");
    assertRetired(await this.profilesMatch(), record);
  }
  async quit() {
    if (!this.app) return;
    const app = this.app;
    if (app.alive) {
      execFileSync("osascript", ["-l", "JavaScript", "-e", `ObjC.import("AppKit"); const a = $.NSRunningApplication.runningApplicationWithProcessIdentifier(${app.pid}); a.isNil() ? "none" : a.terminate`], { timeout: 5000 });
      await waitFor("graceful quit", async () => app.exited, { timeout: 10000 });
    }
    assert.ok(app.exited, "quit must not fall back to a signal");
    await app.quit();
    this.app = null;
  }
  async crashed(record, point) {
    await waitFor(`${point} crash`, async () => this.app.exited, { timeout: this.time(15000) });
    assert.ok(this.app.output().split("\n").some((line) => line.trim() === `[profile-delete] point ${point}${point === "pending-restart" ? ` ${record.dirs.engine}` : ""}`), "app exited through the armed crash hook");
    assert.ok(this.ledger().includes(record.dirs.engine), "ledger was written before crash");
    const { DatabaseSync } = await import("node:sqlite");
    const persisted = new DatabaseSync(join(this.data, "solara.sqlite"), { readOnly: true });
    try {
      const queue = JSON.parse(persisted.prepare("SELECT value FROM workspace WHERE key = 'orphanedProfileData'").get().value);
      assert.ok(queue.includes(record.dirs.engine), "orphan survives on disk at crash point");
      assert.equal(persisted.prepare("SELECT count(*) AS n FROM profile WHERE id = ?").get(record.profile.id).n, 0, "profile deletion durable before crash");
    } finally { persisted.close(); }
    if (point === "pending-restart") assertPendingCrash(record, this.app.output());
    else {
      assert.ok(existsSync(record.dirs.chromium), "crash happened before Chromium deletion");
      for (const path of record.presentWebKit) assert.ok(existsSync(path), "crash happened before WebKit deletion");
    }
  }
  leftovers() { return reportLeftovers(this.webkitPaths, (line) => this.rep.say(line)); }
}

async function setup(run) {
  await run.start("", true);
  const A = await run.create("A");
  const B = await run.create("B");
  const loaded = (await run.drive("workspaceStatus")).loaded;
  assert.ok(!loaded.includes(engineOf(A)) && !loaded.includes(engineOf(B)), "creating lazy profiles does not load them");
  const state = await run.native();
  return {
    A: await run.seed(A, "A"), B: await run.seed(B, "B"), Default: await run.seed(state.profiles.default, "Default"),
  };
}

async function preserved(run, fixture) {
  await run.intact(fixture.B);
  await run.intact(fixture.Default);
}

async function relaunched(run, fixture, retired) {
  await run.flush();
  await run.quit();
  await run.start();
  await run.drained(fixture.A.dirs.engine);
  await run.gone(fixture.A);
  await preserved(run, fixture);
  assert.deepEqual(run.ledger(), retired, "relaunch keeps the ledger");
  await run.unused(fixture.A);
  await run.gone(fixture.A);
}

export async function deletionScenario(run, fixture, loaded) {
  if (loaded) {
    await run.loaded(fixture.A);
    await run.remove(fixture.A.profile);
    await run.queued(fixture.A);
    await run.flush();
    await run.pendingLoaded(fixture.A);
  } else {
    await run.closePages(fixture.A, fixture.B);
    await run.flush();
    await run.quit();
    await run.start("", false, fixture.A.profile.id);
    await run.startupDeleted(fixture.A);
    await run.drained(fixture.A.dirs.engine);
    await run.gone(fixture.A);
  }
  await preserved(run, fixture);
  await run.unused(fixture.A);
  if (loaded) await run.pendingLoaded(fixture.A);
  else await run.gone(fixture.A);
  const retired = run.ledger();
  await relaunched(run, fixture, retired);
  if (loaded) await relaunched(run, fixture, retired);
}

export async function crashBeforeRelaunch(run, fixture) {
  await run.flush();
  await run.quit();
  await run.start("pending-restart");
  await run.loaded(fixture.A);
  await preserved(run, fixture);
  await run.remove(fixture.A.profile).catch((error) => {
    if (!error.appDied && !run.app.exited) throw error;
  });
  await run.crashed(fixture.A, "pending-restart");
  const retired = run.ledger();
  await run.quit();
  await run.start();
  await run.drained(fixture.A.dirs.engine);
  await run.gone(fixture.A);
  await preserved(run, fixture);
  assert.deepEqual(run.ledger(), retired, "crash recovery keeps the retired identity");
  await run.unused(fixture.A);
  await run.gone(fixture.A);
  await relaunched(run, fixture, retired);
}

async function check(run, name) {
  const fixture = await setup(run);
  if (!run.passkeyCleanup && !name.startsWith("default")) {
    const record = fixture.A;
    const selector = await run.selector(record);
    if (name === "delete-unloaded") {
      await run.closePages(record, fixture.B);
      await run.flush();
      await run.quit();
      const path = join(record.dirs.chromium, "Preferences");
      const prefs = JSON.parse(readFileSync(path, "utf8"));
      delete prefs.webauthn.touchid.metadata_secret;
      writeFileSync(path, json(prefs));
      await run.start("", false, record.profile.id);
      await run.startupDeleted(record);
      await run.drained(record.dirs.engine);
      await run.gone(record);
      await preserved(run, fixture);
      await run.unused(record);
      await relaunched(run, fixture, run.ledger());
      return { withoutSelector: true };
    }
    if (name !== "delete-loaded") {
      await run.flush();
      await run.quit();
      await run.start(name === "crash-after-tombstone" ? "after-ledger" : "pending-restart");
    }
    await run.loaded(record);
    await run.remove(record.profile).catch(error => {
      if (name !== "crash-after-tombstone" || (!error.appDied && !run.app.exited)) throw error;
    });
    if (name === "crash-after-tombstone") await run.crashed(record, "after-ledger");
    else {
      await run.refused(record, selector);
      await preserved(run, fixture);
    }
    await run.quit();
    await run.start();
    await run.refused(record, selector);
    await preserved(run, fixture);
    await run.unused(record);
    return { pending: record.dirs.engine };
  }
  if (name === "delete-loaded" || name === "delete-unloaded") {
    await deletionScenario(run, fixture, name === "delete-loaded");
  } else if (name === "crash-before-relaunch") {
    await crashBeforeRelaunch(run, fixture);
  } else if (name === "crash-after-tombstone") {
    await run.flush();
    await run.quit();
    await run.start("after-ledger");
    await run.intact(fixture.A);
    await run.intact(fixture.B);
    await run.remove(fixture.A.profile).catch((error) => {
      if (!error.appDied && !run.app.exited) throw error;
    });
    await run.crashed(fixture.A, "after-ledger");
    await run.quit();
    await run.start();
    await run.drained(fixture.A.dirs.engine);
    await run.gone(fixture.A);
    await run.intact(fixture.B);
    await run.intact(fixture.Default);
    await run.unused(fixture.A);
  } else {
    const selector = await run.selector(fixture.Default);
    const bookmarkIds = [randomUUID(), randomUUID(), randomUUID()];
    const seeded = await run.applyBookmarks("default", [
      { op: "add", id: bookmarkIds[0], parent: "bar", index: 0, k: "u", t: "Default bar", u: `${run.origin}/default-bookmark` },
      { op: "add", id: bookmarkIds[1], parent: "other", index: 0, k: "f", t: "Default folder" },
      { op: "add", id: bookmarkIds[2], parent: bookmarkIds[1], index: 0, k: "u", t: "Nested Default", u: `${run.origin}/default-nested` },
    ]);
    assert.equal(seeded.applied, 3, "Default bookmark fixtures accepted by the native writer");
    assert.equal(seeded.skipped, 0);
    assert.deepEqual(seeded.invalid, []);
    const shared = await run.create("Shared Default", "default");
    assert.equal(engineOf(shared), "");
    await run.remove(shared);
    assert.ok((await run.profilesMatch()).profiles.default, "live Default reference retained");
    assert.deepEqual((await run.native()).orphanedProfileData, [], "shared deletion queues no data");
    assert.ok(!existsSync(join(run.data, "profile-data-tombstones.json")) || !run.ledger().includes(""), "shared Default not retired");
    await run.intact(fixture.Default);
    await run.intact(fixture.B);
    const retainedBookmarks = (await run.bookmarkSnapshot("default")).document;
    const roots = retainedBookmarks.roots.default;
    assert.ok(retainedBookmarks.nodes[roots.bar].children.includes(bookmarkIds[0]), "shared Default deletion retains bar bookmarks");
    assert.ok(retainedBookmarks.nodes[roots.other].children.includes(bookmarkIds[1]) && retainedBookmarks.nodes[bookmarkIds[1]].children.includes(bookmarkIds[2]), "shared Default deletion retains nested bookmarks");
    const bookmarkFiles = ["Bookmarks", "EncryptedBookmarks2"].map((name) => join(fixture.Default.dirs.chromium, name));
    await run.wait("Default bookmark fixtures persisted in both storage formats", async () => {
      if (!bookmarkFiles.every((path) => existsSync(path) && statSync(path).isFile())) return false;
      const stored = JSON.parse(readFileSync(bookmarkFiles[0], "utf8"));
      return stored.roots.bookmark_bar.children.some((node) => node.guid === bookmarkIds[0])
        && stored.roots.other.children.some((node) => node.guid === bookmarkIds[1] && node.children.some((child) => child.guid === bookmarkIds[2]));
    });
    const encryptedBefore = readFileSync(bookmarkFiles[1]);
    if (name === "default-write-failure") {
      const blocked = [];
      try {
        for (const path of bookmarkFiles) {
          renameSync(path, `${path}.solara-test-original`);
          blocked.push(path);
          mkdirSync(path);
        }
        await run.remove(fixture.Default.profile);
        await run.wait("bookmark persistence failure reported", async () => run.app.output().split("\n").some((line) => line.includes("[store] couldn't delete profile data (): ") && line.includes("bookmarks")), 15000);
        await run.queued(fixture.Default);
        await run.flush();
        const { DatabaseSync } = await import("node:sqlite");
        const db = new DatabaseSync(join(run.data, "solara.sqlite"), { readOnly: true });
        try {
          const queue = JSON.parse(db.prepare("SELECT value FROM workspace WHERE key = 'orphanedProfileData'").get().value);
          assert.ok(queue.includes(""), "failed bookmark commit retains the durable Default cleanup obligation");
        } finally { db.close(); }
        for (const path of bookmarkFiles) assert.ok(statSync(path).isDirectory(), "failed replacement cannot be acknowledged as persisted");
      } finally {
        for (const path of blocked) {
          rmSync(path, { recursive: true, force: true });
          renameSync(`${path}.solara-test-original`, path);
        }
      }
      await run.flush();
      await run.quit();
      await run.start();
      if (run.passkeyCleanup) await run.drained("");
      else await run.refused(fixture.Default, selector);
      const persisted = JSON.parse(readFileSync(bookmarkFiles[0], "utf8"));
      for (const root of Object.values(persisted.roots)) assert.deepEqual(root.children, [], "recovered Default cleanup persists empty bookmark roots");
      assert.notDeepEqual(readFileSync(bookmarkFiles[1]), encryptedBefore, "recovery replaces the encrypted primary file before acknowledgement");
      await run.intact(fixture.B);
      await run.intact(fixture.A);
      return { failedCommitRetried: true, directories: fixture.Default.dirs };
    }
    let deepParent = "bar";
    const deepOperations = Array.from({ length: 513 }, (_, index) => {
      const id = randomUUID();
      const operation = { op: "add", id, parent: deepParent, index: 0, k: "f", t: `Deep Default ${index}` };
      deepParent = id;
      return operation;
    });
    const deepSeeded = await run.applyBookmarks("default", deepOperations);
    assert.equal(deepSeeded.applied, 513, "native writer accepts a bookmark tree beyond the Chrome read depth limit");
    assert.equal(deepSeeded.skipped, 0);
    assert.deepEqual(deepSeeded.invalid, []);
    await run.wait("all 513 deep bookmark folders applied to Chrome", () => {
      const pending = JSON.parse(readFileSync(join(run.data, "bookmarks-pending-native-v1.json"), "utf8"));
      return bookmarkChainApplied(pending.payload, "", deepOperations);
    }, 20000);
    await assert.rejects(run.bookmarkTree(""), /bookmarks nested too deep/, "fixture exceeds the tree serializer depth limit");
    const before = statSync(fixture.Default.dirs.chromium);
    await run.remove(fixture.Default.profile);
    if (run.passkeyCleanup) await run.drained("");
    else {
      await run.queued(fixture.Default);
      await run.wait("first Default cleanup attempt", () => run.app.output().split("\n").some(line =>
        line.includes(`Solara[${run.app.pid}:`) && line.includes("[store] couldn't delete profile data (): ") && line.includes("Chromium Touch ID passkeys")), 15000);
      await run.flush();
      await run.quit();
      await run.start();
      await run.refused(fixture.Default, selector);
    }
    const state = await run.profilesMatch();
    assert.ok(!state.profiles.default, "last Default-backed profile deleted");
    assert.ok(!Object.values(state.profiles).some((p) => engineOf(p) === ""));
    assert.ok(run.ledger().includes(""), "Default engine identity retired");
    const persistedBookmarks = JSON.parse(readFileSync(bookmarkFiles[0], "utf8"));
    for (const root of Object.values(persistedBookmarks.roots)) assert.deepEqual(root.children, [], "Default acknowledgement has empty bookmark roots on disk before quit");
    assert.notDeepEqual(readFileSync(bookmarkFiles[1]), encryptedBefore, "Default acknowledgement has replaced the encrypted primary file before quit");
    const clearedBookmarks = await run.bookmarkTree("");
    assert.deepEqual(clearedBookmarks.bar.c, [], "last Default reference clears bar bookmarks");
    assert.deepEqual(clearedBookmarks.other.c, [], "last Default reference clears other and nested bookmarks");
    const after = statSync(fixture.Default.dirs.chromium);
    assert.equal(after.ino, before.ino, "deleteDefault clears Chromium data in place");
    assert.equal(after.dev, before.dev, "Default directory retained");
    for (const path of fixture.Default.dirs.webkit) assert.ok(!existsSync(path), `Default WebKit removed: ${path}`);
    assert.equal((await run.drive("webKitStore", { engine: "" })).exists, false);
    const { DatabaseSync } = await import("node:sqlite");
    const cookiesFile = [join(fixture.Default.dirs.chromium, "Cookies"), join(fixture.Default.dirs.chromium, "Network", "Cookies")].find(existsSync);
    assert.ok(cookiesFile, "materialized Default cookie database remains inspectable");
    const db = new DatabaseSync(cookiesFile, { readOnly: true });
    try { assert.equal(db.prepare("SELECT count(*) AS n FROM cookies WHERE host_key = ? AND name = 'g6'").get("127.0.0.1").n, 0, "Default cookie erased"); }
    finally { db.close(); }
    await run.intact(fixture.B);
    await run.intact(fixture.A);
    assert.deepEqual(state.orphanedProfileData, run.passkeyCleanup ? [] : [""]);
    await run.flush();
    await run.quit();
    await run.start();
    const reloadedBookmarkFile = run.persistedBookmarks(fixture.Default);
    assert.deepEqual(reloadedBookmarkFile.roots.bookmark_bar.children, [], "reloaded Default bookmark file keeps bar bookmarks empty");
    assert.deepEqual(reloadedBookmarkFile.roots.other.children, [], "reloaded Default bookmark file keeps other bookmarks empty");
    const reloadedBookmarks = await run.bookmarkTree("");
    assert.deepEqual(reloadedBookmarks.bar.c, [], "encrypted primary reload keeps bar bookmarks empty");
    assert.deepEqual(reloadedBookmarks.other.c, [], "encrypted primary reload keeps other bookmarks empty");
  }
  await run.flush();
  return { deleted: fixture.A.profile.id, B: fixture.B.profile.id, directories: fixture.A.dirs };
}

async function main(args) {
  if (args.includes("--list")) {
    for (const [name, description] of Object.entries(CHECKS)) console.log(`${name.padEnd(24)}${description}`);
    return;
  }
  const [appArg, ...selected] = args;
  assert.ok(appArg && !appArg.startsWith("--"), "usage: node profile-delete-e2e.mjs <Debug app> [--passkey-cleanup] [check...] (--list)");
  const passkeyCleanup = selected.includes("--passkey-cleanup");
  const names = parseChecks(selected.filter(arg => arg !== "--passkey-cleanup"));
  const appPath = realpathSync(resolve(appArg));
  assert.ok(!appPath.startsWith("/Applications/") && !appPath.includes("/apps/browser/build-vista/"), "pass an isolated Debug build");
  const { launch, reporter, session, holdUiGate, uiGateKey } = await import("../../../scripts/lib/instance.mjs");
  await holdUiGate(uiGateKey(appPath));
  const scratch = realpathSync(mkdtempSync(join(tmpdir(), "ac-profile-delete-")));
  const rep = reporter(join(scratch, "profile-delete-e2e.log"), { name: "profile-delete-e2e" });
  const server = createServer((_req, res) => {
    res.writeHead(200, { "content-type": "text/html", "cache-control": "no-store" });
    res.end("<!doctype html><title>G6 profile storage</title><body>G6 profile storage</body>");
  });
  try {
    await Promise.race([
      new Promise((done, fail) => { server.once("error", fail); server.listen(0, "127.0.0.1", done); }),
      pause(3000).then(() => { throw new Error("local server listen deadline"); }),
    ]);
    const origin = `http://127.0.0.1:${server.address().port}`;
    for (const name of names) {
      if (!passkeyCleanup) rep.say(`SKIP ${name} with successful Touch ID cleanup (scratch mock keychain cannot remove passkeys, use --passkey-cleanup on a supported build)`);
      const run = new Run({ passkeyCleanup, appPath, origin, launch, reporter, rep, session }, join(scratch, name));
      let leftovers = [];
      const passed = await rep.check(passkeyCleanup ? name : name + (name === "delete-unloaded" ? " without selector" : " mock refusal"), async () => {
        try { return await check(run, name); }
        finally {
          try { await run.quit(); }
          finally { leftovers = run.leftovers(); }
        }
      });
      rep.results.at(-1).leftovers = leftovers;
      if (passed) rmSync(run.data, { recursive: true, force: true });
      else rep.say(`${name} evidence retained: ${run.data}`);
      if (run.app && !run.app.exited) {
        rep.say(`graceful quit failed; stopping with instance evidence at ${run.data}`);
        break;
      }
    }
  } finally {
    server.closeAllConnections();
    server.close();
  }
  writeFileSync(join(scratch, "results.json"), json(rep.results));
  process.exitCode = rep.summary() ? 0 : 1;
  const leftovers = rep.results.flatMap((result) => result.leftovers.map((path) => ({ check: result.name, path })));
  rep.say(`[profile-delete] leftover summary: ${leftovers.length} WebKit directories`);
  for (const { check, path } of leftovers) rep.say(`  ${check}: ${path}`);
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  await main(process.argv.slice(2)).catch((error) => { console.error(error.stack ?? error); process.exitCode = 1; });
}
