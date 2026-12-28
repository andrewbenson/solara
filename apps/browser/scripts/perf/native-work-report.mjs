import assert from "node:assert/strict";
import { cpSync, existsSync, mkdirSync, readdirSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { join, resolve } from "node:path";
import { launch, sleep } from "../../../../scripts/lib/instance.mjs";
import { buildSeed } from "./seed.mjs";
import { sidebarSession } from "../sidebar-position-test.mjs";
import { NATIVE_WORK_REVISION, nativeWorkCounts, readNativeWork, readSidebarRealization, sidebarWorkCounts, validateNativeWork, validateWindowContract } from "./native-work.mjs";

const nativeSignature = (sample) => JSON.stringify({
  counts: nativeWorkCounts(sample),
  groups: sample.groups.map((group) => [group.windowId, group.profileId, group.kind, group.created, group.bound, group.reused, group.live]).sort(),
  hosts: sample.hosts.map((host) => [host.windowId, host.kind, host.count]).sort(),
});

const catalogs = (app) => app.probe("driver.b", { action: "omniboxCatalogs", windowId: "w-bench" });

async function migrateLibraries(appPath, data, files) {
  if (existsSync(data)) throw new Error(`library data already exists: ${data}`);
  files["session.json"].settings.loadAllProfilesAtLaunch = true;
  const app = await launch(appPath, { data, files, onboarded: true, ready: false, keepData: true });
  try {
    const deadline = Date.now() + 180000;
    while (app.alive && Date.now() < deadline) {
      if (!existsSync(join(data, "history.json")) && !existsSync(join(data, "bookmarks.json"))) {
        const { history, bookmarks } = await catalogs(app);
        if (history.ready && bookmarks.ready && history.count > 0 && bookmarks.count > 0) return;
      }
      await sleep(250);
    }
    throw new Error(`library migration failed: ${data}`);
  } finally {
    assert.equal((await app.quit({ timeout: 30000 })).how, "quit", "fixture migration quit cleanly");
  }
}

async function settleFixture(app, path) {
  const started = Date.now();
  const samples = [];
  const read = async () => {
    const nativeWork = await readNativeWork(app);
    const { history, bookmarks } = await catalogs(app);
    const sample = { historyReady: history.ready, historyCount: history.count, bookmarks, nativeWork };
    validateNativeWork(sample.nativeWork);
    samples.push({ elapsedMs: Date.now() - started, ...sample });
    writeFileSync(path, JSON.stringify({ settlementVersion: 4, settlement: "migratedDefaultHistoryAndNativeQuiet", quietMs: 3000, quietWait: "driver", timeoutMs: 45000, samples }, null, 2));
    return sample;
  };
  let before = await read();
  while (Date.now() - started < 45000) {
    if (!app.alive) throw new Error("fixture exited before settling");
    const quietUntil = Date.now() + 3000;
    while (Date.now() < quietUntil) {
      if (!app.alive) throw new Error("fixture exited during the quiet window");
      await sleep(Math.min(100, quietUntil - Date.now()));
    }
    const after = await read();
    const ready = after.historyReady && after.historyCount > 0 && after.bookmarks.ready && after.bookmarks.count > 0;
    const quiet = !after.nativeWork.activeAnimationLinks && !after.nativeWork.pendingDeferredJobs;
    if (ready && quiet && nativeSignature(before.nativeWork) === nativeSignature(after.nativeWork)) return;
    before = after;
  }
  throw new Error(`fixture launch did not settle; diagnostics: ${path}`);
}

const args = process.argv.slice(2);
const appPath = args.find((arg) => !arg.startsWith("--"));
const out = args.find((arg) => arg.startsWith("--out="))?.slice(6);
if (!appPath || !out) throw new Error("usage: node native-work-report.mjs <Debug app> --out=<fresh directory>");
mkdirSync(out, { recursive: true });
const server = createServer((_, response) => { response.writeHead(200, { "content-type": "text/html" }); response.end("<!doctype html><title>Layout contract fixture</title><body>Layout contract fixture</body>"); });
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const origin = `http://127.0.0.1:${server.address().port}`;
const baseFiles = buildSeed(origin);
const report = { settlementVersion: 4, nativeWorkRevision: NATIVE_WORK_REVISION, viewport: [1440, 900], launchBoundary: "openToSettled", settlement: "migratedDefaultHistoryAndNativeQuiet", results: [] };
try {
  const libraries = join(resolve(out), "libraries");
  delete baseFiles["perf-probe"];
  await migrateLibraries(resolve(appPath), libraries, structuredClone(baseFiles));
  delete baseFiles["history.json"];
  delete baseFiles["bookmarks.json"];
  for (const count of [1, 200, 2000]) {
    const files = structuredClone(baseFiles);
    const fixture = files["session.json"];
    fixture.settings = sidebarSession(fixture).settings;
    const window = fixture.windows[0];
    if (count === 1) {
      const keep = window.activeTabIds.default;
      fixture.tabs = fixture.tabs.filter((tab) => tab.id === keep);
      fixture.groups = [];
      fixture.profiles = { default: fixture.profiles.default };
      fixture.profileOrder = ["default"];
      window.tabIds = [keep];
      window.activeTabIds = { default: keep };
    } else {
      const template = fixture.tabs.find((tab) => tab.profileId === "default" && !tab.pinned);
      for (let at = 200; at < count; at++) {
        const tab = { ...template, id: `extra-${at}`, url: `${origin}/extra-${at}`, title: `Extra tab ${at}`, createdAt: template.createdAt + at };
        fixture.tabs.push(tab);
        window.tabIds.push(tab.id);
      }
    }
    assert.equal(fixture.tabs.length, count);
    const data = join(resolve(out), `${count}-tabs`, "data");
    if (existsSync(data)) throw new Error(`fixture data already exists; choose a fresh --out directory: ${data}`);
    mkdirSync(data, { recursive: true, mode: 0o700 });
    writeFileSync(join(data, ".solara-probe-scratch"), "", { flag: "wx", mode: 0o600 });
    for (const name of readdirSync(libraries)) {
      if (name === "Chromium" || name.startsWith("bookmarks-")) {
        cpSync(join(libraries, name), join(data, name), { recursive: true });
      }
    }
    const app = await launch(resolve(appPath), { data, files, onboarded: true, ready: false, env: { SOLARA_REACT_NATIVE: null } });
    try {
      await settleFixture(app, join(out, `${count}-settlement.json`));
      const startup = await readNativeWork(app);
      const snapshot = await app.snapshot({ windowId: "w-bench", fields: ["windows.shell", "windows.tabIds"] });
      assert.ok(Number.isFinite(app.launchedAt), "instance supplies the launch boundary after the UI gate");
      const launchElapsedMs = Date.now() - app.launchedAt;
      const nativeWindow = snapshot.windows.find((candidate) => candidate.id === "w-bench");
      assert.equal(nativeWindow.tabIds.length, count, "native window contains the fixture tab count");
      const contract = validateWindowContract(nativeWindow.shell.contract);
      const realizationBefore = contract.nativeLayout ? await readSidebarRealization(app, "w-bench") : null;
      assert.equal(contract.hostCounts.sidebar, 1, "one native sidebar host at each tab count");
      assert.ok(contract.pageIdentities.some((page) => page.tabId === window.activeTabIds.default), "selected pooled page identity is present");
      if (report.results.length) {
        const previous = report.results.at(-1).before.windows.find((candidate) => candidate.id === "w-bench").shell.contract;
        assert.deepEqual(contract.bounds, previous.bounds, "tab-count fixtures keep identical native viewport bounds");
        assert.deepEqual(contract.sidebar, previous.sidebar, "tab-count fixtures keep identical sidebar bounds");
      }
      await readNativeWork(app, true);
      const scrolling = performance.now();
      for (const direction of [1, -1]) {
        for (let step = 0; step <= 60; step++) {
          const y = direction === 1 ? step * 40 : 2400 - step * 40;
          await app.probe("sidebar.driver", { action: "scroll", windowId: "w-bench", y });
          await sleep(16);
        }
      }
      await sleep(300);
      const scrollElapsedMs = performance.now() - scrolling;
      const scroll = await readNativeWork(app);
      const after = await app.snapshot({ windowId: "w-bench", fields: ["windows.shell", "windows.tabIds"] });
      const beforeShell = snapshot.windows.find((candidate) => candidate.id === "w-bench").shell;
      validateWindowContract(beforeShell.contract);
      const afterWindow = after.windows.find((candidate) => candidate.id === "w-bench");
      assert.equal(afterWindow.tabIds.length, count, "native tab count survives scrolling");
      assert.deepEqual(afterWindow.tabIds, nativeWindow.tabIds, "scrolling preserves native tab IDs and order");
      const afterShell = afterWindow.shell;
      const realizationAfter = contract.nativeLayout ? await readSidebarRealization(app, "w-bench") : null;
      validateWindowContract(afterShell.contract);
      assert.deepEqual(afterShell.contract, beforeShell.contract, "scroll preserves shell geometry, hosts and pooled page identities");
      if (contract.nativeLayout) {
        const sidebarStartup = sidebarWorkCounts(startup, "w-bench");
        const sidebarScroll = sidebarWorkCounts(scroll, "w-bench");
        assert.ok(sidebarStartup.live > 0 && sidebarStartup.live < 100, "native sidebar rows are bounded by the fixed visible viewport");
        if (count > 1) assert.ok(sidebarScroll.reused > 0 && sidebarScroll.bound > 0, "native scrolling records sidebar binding and reuse work");
        if (count === 2000) {
          const previous = report.results.find((result) => result.tabs === 200);
          assert.ok(previous?.realizationBefore, "200-tab native visibility evidence exists");
          const previousStartup = sidebarWorkCounts(previous.startup, "w-bench");
          assert.equal(sidebarStartup.live, previousStartup.live, "200 and 2000 tabs have identical fixed-viewport live sidebar rows");
          assert.equal(sidebarStartup.created, previousStartup.created, "200 and 2000 tabs create equal fixed-viewport sidebar row allocations");
          const live = (probe) => probe.pages.reduce((sum, page) => sum + page.realization.bound.length, 0);
          assert.equal(live(realizationBefore), live(previous.realizationBefore), "200 and 2000 tabs bind equal exact visible intersections");
        }
      } else {
        assert.ok(startup.rows.live >= count, `eager baseline retains at least ${count} row views (${startup.rows.live})`);
        assert.equal(scroll.rows.created, 0, "scroll reuses retained eager rows");
      }
      report.results.push({ seed: count === 1 ? "small" : count === 200 ? "big" : "fixedViewport2000", tabs: count, launchElapsedMs, scrollElapsedMs, startup, scroll, before: snapshot, after, realizationBefore, realizationAfter });
      writeFileSync(join(out, "report.json"), JSON.stringify(report, null, 2));
      console.log(`${count} tabs: ${JSON.stringify({ launchElapsedMs, scrollElapsedMs, startup, scroll })}`);
    } finally { await app.quit(); }
  }
} finally { server.close(); }
