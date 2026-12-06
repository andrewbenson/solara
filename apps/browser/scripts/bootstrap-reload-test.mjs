import assert from "node:assert/strict";
import { createServer } from "node:http";
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { launch, session, sleep } from "../../../scripts/lib/instance.mjs";

const [binary, ...options] = process.argv.slice(2);
const baseline = options.includes("--baseline");
const legs = options.filter((option) => option !== "--baseline");
assert.ok(binary, "usage: bootstrap-reload-test.mjs <Debug app> [--baseline] [replica|legacy|native|inline|shell-less]");
const server = createServer((_request, response) => response.end("<title>Bootstrap fixture</title>"));
await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const base = `http://127.0.0.1:${server.address().port}`;
const fixture = session({
  tabs: [{ id: "a", url: `${base}/left` }, { id: "b", url: `${base}/right` }, { id: "c", url: `${base}/fallback` }],
  splits: [{ id: "split", windowId: "w1", tabIds: ["a", "b"], orientation: "horizontal", sizes: [0.5, 0.5] }],
  settings: { cliControl: false, warnBeforeQuitting: false },
});
const inventory = `
  return expo.modules.SolaraApp.devWindowLifecycle("inventory", false).then(({ windows }) =>
    windows.filter((w) => w.visible).map(({ id, number }) => [id, number]).sort(([a], [b]) => a.localeCompare(b)));
`;
const mounts = `
  const count = (name) => acPerf.findFibers(name).length;
  return { browser: count("NativeBrowserWindow") + count("LegacyWindow"),
    small: count("LittleSolaraWindow"), panes: globalThis.acPaneRoots?.count ?? 0,
    tabCount: Object.keys(ac.store.getState().tabs).length,
    owned: ac.native.status().active && !ac.native.status().frozen,
    detached: !!ac.detached, violations: ac.detached?.violations() ?? [] };
`;
const observers = `return expo.modules.SolaraStoreAdapter.devReplicaObservers?.() ?? -1;`;
const rendererURLs = [`${base}/left`, `${base}/right`];

async function rendererContexts(app, initialize) {
  return Promise.all(rendererURLs.map(async (url) => {
    const page = await app.page((target) => target.url === url);
    try {
      const deadline = Date.now() + 8000;
      while (Date.now() < deadline) {
        const context = await page.eval(`document.readyState === "complete" && document.title === "Bootstrap fixture" ? ({
          marker: ${initialize ? 'globalThis.bootstrapReloadMarker = Math.random()' : 'globalThis.bootstrapReloadMarker ?? null'},
          timeOrigin: performance.timeOrigin,
        }) : null`);
        if (context) return context;
        await sleep(50);
      }
      throw new Error(`Bootstrap fixture did not finish loading: ${url}`);
    } finally {
      page.close();
    }
  }));
}
const lanes = [
  { name: "replica", layout: "0", shell: "1", pool: "1", panes: "1", expectedRoots: true },
  { name: "legacy", layout: "0", shell: "1", pool: "1", panes: "1", expectedRoots: true },
  { name: "native", layout: "1", shell: "1", pool: "1", panes: "1", expectedRoots: false },
  { name: "inline", layout: "0", shell: "1", pool: "0", panes: "0", expectedRoots: false },
  { name: "shell-less", layout: "0", shell: "0", pool: "0", panes: "0", expectedRoots: false },
];

try {
  for (const { name, layout, shell, pool, panes, expectedRoots } of lanes) {
    if (legs.length && !legs.includes(name)) continue;
    const replica = baseline || (process.env.SOLARA_TEST_SKIP_REPLICA ?? (name === "replica" ? "0" : "1")) !== "1";
    const app = await launch(binary, {
      data: join(mkdtempSync(join(tmpdir(), `ac-bootstrap-${name}-`)), "data"),
      onboarded: true, probe: true, files: { "session.json": fixture },
      env: {
        SOLARA_NATIVE_SHELL: shell, SOLARA_NATIVE_WINDOW_LAYOUT: layout, SOLARA_NATIVE_PAGES_POOL: shell,
        SOLARA_TAB_POOL: pool, SOLARA_SHELL_PANES: panes, SOLARA_TEST_SKIP_REPLICA: replica ? "0" : "1",
      },
    });
    try {
      await app.ready({ test: 'return !!globalThis.acPerf?.findFibers("WindowRoot")[0];' });
      const boot = await app.eval(mounts);
      assert.equal(await app.eval('return expo.modules.SolaraWindowShell.nativeLayout("w1");'), layout === "1");
      assert.deepEqual((await app.snapshot({ windowId: "w1" })).tabs.map(({ id }) => id).sort(), ["a", "b", "c"]);
      assert.equal(boot.owned, true, "Swift still owns the workspace");
      assert.equal(boot.tabCount, 3, "probe reads the restored workspace");
      assert.equal(boot.detached, !replica, "the requested replica route is active");
      assert.deepEqual(boot.violations, []);
      assert.equal(boot.browser, 1, "one browser guest");
      await app.eval(`
        return ac.shell.openWindow("settings", { kind: "settings", title: "Settings", focus: false })
          .then(() => ac.shell.openWindow("import", { kind: "import", title: "Import", focus: false }))
          .then(() => {
            if (!expo.modules.SolaraSettings.workspaceCommand("newLittleSolara", null, "w1")) throw new Error("Little Solara refused");
            return true;
          });
      `);
      await app.ready({ test: 'return acPerf.findFibers("LittleSolaraWindow").length === 1;' });
      const before = await app.eval(inventory);
      assert.equal(before.length, 4, JSON.stringify(before));
      for (const id of ["w1", "settings", "import"]) assert.ok(before.some(([windowId]) => windowId === id), id);
      await app.ready({ test: `return ${expectedRoots ? "(globalThis.acPaneRoots?.count ?? 0) >= 2" : "true"};` });
      const mountedBefore = await app.eval(mounts);
      const workspace = async () => {
        const snapshot = await app.snapshot({ windowId: "w1" });
        return {
          revision: snapshot.storeRevision,
          tabs: snapshot.tabs.map(({ id, windowId }) => [id, windowId]),
          splits: snapshot.splits,
          chromeRoots: snapshot.chromeWindows.filter(({ hasRoot }) => hasRoot)
            .map(({ window }) => window).sort((a, b) => a - b),
        };
      };
      const { revision: beforeRevision, ...beforeWorkspace } = await workspace();
      assert.ok(beforeWorkspace.chromeRoots.length > 0, "the browser has a native Chrome root");
      if (!baseline) assert.equal(await app.eval(observers), replica ? 1 : 0, "initial replica subscriptions");
      const renderersBefore = pool === "1" ? await rendererContexts(app, true) : null;
      await app.eval('globalThis.beforeBootstrapReload = true; ac.reload(); return true;');
      await app.ready({ test: 'return !globalThis.beforeBootstrapReload && !!globalThis.acPerf?.findFibers("LittleSolaraWindow")[0];' });
      if (renderersBefore) {
        const renderersAfter = await rendererContexts(app, false);
        const preserved = renderersAfter.map(({ marker, timeOrigin }, index) =>
          marker === renderersBefore[index].marker && timeOrigin === renderersBefore[index].timeOrigin);
        console.log(`RENDERER ${name}: left ${preserved[0] ? "preserved" : "reset"}, right ${preserved[1] ? "preserved" : "reset"}`);
      }
      assert.deepEqual(await app.eval(inventory), before, "reload retained all four physical windows");
      const { revision: afterRevision, ...afterWorkspace } = await workspace();
      assert.ok(afterRevision >= beforeRevision, "native store revision did not restart");
      assert.deepEqual(afterWorkspace, beforeWorkspace, "reload preserved the native split, tab ownership and Chrome roots");
      await app.ready({ test: `return (globalThis.acPaneRoots?.count ?? 0) === ${mountedBefore.panes};` });
      assert.deepEqual(await app.eval(mounts), mountedBefore, "reload remounted the same guests and preserved workspace ownership");
      if (!baseline) assert.equal(await app.eval(observers), replica ? 1 : 0, "reload retained one observer per active replica");
      if (layout === "1") {
        assert.equal(await app.eval('return expo.modules.SolaraWindowShell.devRefusePaneRoot("c", true);'), true);
        assert.equal(await app.eval('return expo.modules.SolaraStoreAdapter.devBenchActivateTabProbe("w1", "c");'), true);
        await app.ready({ test: 'return acPerf.findFibers("PaneFallbackSlot").length === 1;' });
        assert.equal((await app.eval(mounts)).tabCount, mountedBefore.tabCount);
      }
      assert.deepEqual((await app.eval(mounts)).violations, [], "no replica access through reload and fallback");
      console.log(`PASS ${name}: browser, Little Solara and utility windows survived bridge reload with ${baseline ? "the main-branch replica" : replica ? "one replica observer" : "zero replica access and observers"}`);
      if (!baseline && replica) {
        assert.equal(await app.eval("return expo.modules.SolaraStoreAdapter.freeze();"), true);
        await app.ready({ timeout: 5000, test: "return !ac.nativePages.ownsLive();" });
        assert.equal(await app.eval(observers), 0, "native freeze retires the replica observer");
        console.log("PASS native ownership loss: Swift and JS detached the replica without a bridge reload");
      }
    } catch (error) {
      app.keepData = true;
      console.error(`Instance log: ${app.log}`);
      throw error;
    } finally {
      await app.quit();
    }
  }
} finally {
  server.closeAllConnections();
  server.close();
}
