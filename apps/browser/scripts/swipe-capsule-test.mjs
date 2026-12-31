import { isDeepStrictEqual } from "node:util";
import assert from "node:assert/strict";
import { cpSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { command, workspace, closeDriver, registrations, pager } from "../../../scripts/lib/workspace-probe.mjs";
import { fixturePage } from "../../../scripts/lib/fixture-html.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error(`usage: node swipe-capsule-test.mjs <Debug Solara.app> [--keep-data]

Native navigation swipe geometry, cancellation, history selection and haptics on local pages in both tab layouts.

With pane roots and the page pool on (SOLARA_SHELL_PANES=1 SOLARA_NATIVE_PAGES_POOL=1), a back swipe on the page goes
back (a tracked one and a discrete one), and the same swipe over the native extension side panel or over docked\nDevTools starts nothing and stays put.`);
  process.exit(2);
}
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-swipe-capsule-"));
const rep = reporter(join(scratch, "swipe-capsule-test.log"), { name: "swipe-capsule-test" });

const server = createServer((req, res) => {
  res.writeHead(200, { "content-type": "text/html" });
  res.end(fixturePage(req.url.slice(1)));
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const url = (n) => `http://127.0.0.1:${server.address().port}/${n}`;
const ext = join(scratch, "ext");
cpSync(resolve(import.meta.dirname, "../../../packages/solaracore/scripts/fixtures/ext"), ext, { recursive: true });
const manifest = JSON.parse(readFileSync(join(ext, "manifest.json"), "utf8"));
delete manifest.content_scripts;
delete manifest.declarative_net_request;
writeFileSync(join(ext, "manifest.json"), JSON.stringify({ ...manifest, name: "Side panel", side_panel: { default_path: "panel.html" }, permissions: ["sidePanel"] }));
writeFileSync(join(ext, "panel.html"), `<!doctype html><meta charset="utf-8"><title>Panel</title><body>panel</body>`);

const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [{ id: "a", url: url("one") }],
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
});

const timed = (steps) => steps.map((s) => ({ dy: 0, ...s, timestampMs: s.atMs }));
const push = Array.from({ length: 8 }, (_, i) => ({ phase: "changed", dx: 20, atMs: 16 * (i + 1) }));
const kept = timed([{ phase: "began", dx: 0, atMs: 0 }, ...push, ...Array.from({ length: 18 }, (_, i) => ({ phase: "changed", dx: 1, atMs: 200 + 100 * i })), { phase: "cancelled", dx: 0, atMs: 2000 }]);
const held = timed([{ phase: "began", dx: 0, atMs: 0 }, ...push, { phase: "ended", dx: 0, atMs: 2000 }]);

const title = async () => (await workspace(app)).tabs.a.title;

let app = null;

let captureIndex = 0;

const until = async (what, body, ms = 8000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    last = await body().catch((e) => ({ error: String(e.message ?? e) }));
    if (last && !last.error) return last;
    await sleep(100);
  }
  throw new Error(`${what}: never true (last ${JSON.stringify(last)})`);
};
const near = (a, b) => Array.isArray(a) && Array.isArray(b) && a.length === b.length && a.every((v, i) => Number.isFinite(v) && Number.isFinite(b[i]) && Math.abs(v - b[i]) <= 0.5);
const untilSnapshot = async (what, accept, ms = 5000) => {
  const end = Date.now() + ms;
  let last;
  while (end - Date.now() >= 1000) {
    if (!app.alive) throw new Error(`${what}: instance exited`);
    last = await app.snapshot({ windowId: "w1" }, { timeout: 1000 }).catch((error) => ({ error: error.message }));
    if (Date.now() >= end) break;

    if (!last.error && last.consistent && await accept(last.windows.find((w) => w.id === "w1"), last) && Date.now() < end) return last;
    await sleep(100);
  }
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};
const readHaptics = async () => {
  if (!app.alive) throw new Error("native haptics: instance exited");
  const { haptics, consistent } = await app.snapshot({}, { timeout: 1000 });
  assert.equal(consistent, true, "native haptics snapshot is consistent");
  assert.ok(haptics && Number.isSafeInteger(haptics.performed) && Number.isSafeInteger(haptics.suppressed) && haptics.suppressed >= 0,
    `invalid native haptics ${JSON.stringify(haptics)}`);
  assert.equal(haptics.performed, 0, `probe-driven haptic performed: ${JSON.stringify(haptics)}`);
  return haptics;
};
const got = {};

try {
  const prefix = "native-input-";
  for (const layout of ["sidebar", "top", "repeat"]) {
    const tag = prefix + layout;

    app = await launch(resolve(appArg), {
      data: join(scratch, `data-${tag}`), fresh: true, onboarded: true, probe: true,
      session: { ...fixture, settings: { ...fixture.settings, tabLayout: layout === "repeat" ? "sidebar" : layout } },

    });
    await until("page ONE", async () => (await title()) === "ONE", 15000);
    for (const page of ["two", "three"]) {
      await command(app, "navigate", "a", url(page), { userInitiated: true });
      await until(`page ${page}`, async () => (await title()) === page.toUpperCase(), 15000);

    }
    await sleep(600);
    const shown = (s) => s.native?.frame;

    const gestureSample = async (steps, at) => {
      const capture = join(scratch, `${tag}-${++captureIndex}.png`);
      const sampling = sleep(at).then(async () => {
        const state = await app.snapshot({ windowId: "w1" });
        const native = state.windows.find(w => w.id === "w1").paneOverlays.tabs.a.swipe;
        const { artifact } = await app.probe("view.capture", { windowId: "w1" });
        cpSync(join(app.data, artifact), capture);
        return { native, area: native.area, snapshot: capture };
      });

      const action = app.probe("input.swipe", { windowId: "w1", x: 400, y: 400, steps, ignorePreference: true });
      const [sampled, result] = await Promise.all([sampling, action]);
      if (result.eventCount !== steps.length || !result.where.target) throw new Error(`native gesture ${JSON.stringify(result)}`);
      await sleep(100);
      return sampled;
    };

    await rep.check(`${tag}-confirmed-capsule`, async () => {
      const running = gestureSample(kept, 620);
      let probe;
      {
        await sleep(620);
        const state = await untilSnapshot("confirmed native capsule", (window) => {
          const read = window?.paneOverlays?.tabs?.a?.swipe;
          return read?.shown && read.active && read.confirmed;
        });
        probe = state.windows.find((window) => window.id === "w1").paneOverlays.tabs.a.swipe;
      }
      const s = await running;
      if (probe && (!near(probe.frame, s.native?.frame) || !near(probe.area, s.native?.area) || probe.confirmed !== s.native?.confirmed))
        throw new Error(`confirmed native probe ${JSON.stringify(probe)} differs from sample ${JSON.stringify(s.native)}`);
      const frame = shown(s);
      if (!frame) throw new Error(`no capsule mid-gesture: ${JSON.stringify(s)}`);
      const [, ay, , ah] = s.area;
      if (Math.abs(frame[2] - 82) > 0.5 || Math.abs(frame[3] - 82) > 0.5 || Math.abs(frame[1] - (ay + ah / 2 - 41)) > 0.5) throw new Error(`capsule ${frame} in ${s.area}`);
      if (!s.native?.confirmed) throw new Error(JSON.stringify(s.native));
      await sleep(500);
      if ((await title()) !== "THREE") throw new Error("cancelling navigated");
      await untilSnapshot("cancel keeps THREE", async (_, state) => (await title()) === "THREE" &&
        state.tabs.some((tab) => tab.id === "a" && tab.title === "THREE" && tab.url === url("three")));
      got[`${tag}-capsule`] = frame;
      return { frame, area: s.area };
    });

    await rep.check(`${tag}-destination-list`, async () => {
      const running = gestureSample(held, 950);
      let probe;
      {
        await sleep(950);
        const state = await untilSnapshot("native destination list", (window) => {
          const read = window?.paneOverlays?.tabs?.a?.swipe;
          return read?.shown && read.active && read.list >= 0.99;
        });
        probe = state.windows.find((window) => window.id === "w1").paneOverlays.tabs.a.swipe;
      }
      const s = await running;
      if (probe && (!near(probe.frame, s.native?.frame) || !near(probe.area, s.native?.area) || !isDeepStrictEqual(probe.items, s.native?.items)))
        throw new Error(`list native probe ${JSON.stringify(probe)} differs from sample ${JSON.stringify(s.native)}`);
      const frame = shown(s);
      if (!frame) throw new Error(`no list mid-gesture: ${JSON.stringify(s)}`);
      const [, ay, , ah] = s.area;
      const want = [200, 2 * 38 + 16];
      if (!near(frame.slice(2), want) || Math.abs(frame[1] - (ay + ah / 2 - 8 - 19)) > 0.5) throw new Error(`list ${frame} in ${s.area}`);
      assert.deepEqual(s.native?.items, ["TWO", "ONE"]);
      await until("back to TWO", async () => (await title()) === "TWO", 4000);
      await untilSnapshot("back to TWO", async (_, state) => (await title()) === "TWO" &&
        state.tabs.some((tab) => tab.id === "a" && tab.title === "TWO" && tab.url === url("two")));
      {
        await untilSnapshot("native capsule leaves card", window => !window?.paneOverlays?.inCard, 2000);

      }
      got[`${tag}-list`] = frame;
      return { frame };
    });
    await rep.check(`${tag}-no-haptics`, readHaptics);
    await app.quit();
    app = null;
  }
  app = await launch(resolve(appArg), {
    data: join(scratch, "data-pool"), fresh: true, session: fixture, onboarded: true, probe: true,

  });
  await until("page ONE", async () => (await title()) === "ONE", 15000);
  let number;
  await untilSnapshot("pooled window number", async (window) => {
    const browserId = (await registrations(app)).find(page => page.tabId === "a")?.ready?.browserId;
    number = browserId == null ? null : (await closeDriver(app, "popupEvents", { browserId })).number;
    return number != null && window?.chromeWindowNumber === number;
  });
  const back = timed([{ phase: "began", dx: 0, atMs: 0 }, ...push, { phase: "ended", dx: 0, atMs: 200 }]);
  const swipe = async (x, y, steps = back) => {
    if (!app.alive) throw new Error("swipe simulation baseline: instance exited");
    const baseline = await app.snapshot({}, { timeout: 1000 });
    assert.equal(baseline.consistent, true, "swipe simulation baseline is consistent");
    const before = baseline.swipeSimulation.count;
    const where = (await app.probe("input.swipe", { windowId: "w1", x, y, steps, ignorePreference: true })).where;

    await untilSnapshot("native swipe hit", (_, state) => state.swipeSimulation.count > before &&
      state.swipeSimulation.where.hit === where.hit && state.swipeSimulation.where.target === where.target &&
      state.swipeSimulation.where.window === where.window);
    return where;
  };
  const stays = async (what, x, y) => {
    const where = await swipe(x, y);
    await sleep(900);
    const now = await title();
    if (where.hit !== "RenderWidgetHostViewCocoa" || where.target || now !== "TWO") throw new Error(`${what}: hit ${where.hit}, target ${where.target}, page ${now}`);
    await untilSnapshot(`${what} keeps TWO`, async (_, state) => (await title()) === "TWO" &&
      state.tabs.some((tab) => tab.id === "a" && tab.url === url("two")));
    return where;
  };
  await command(app, "navigate", "a", url("two"), { userInitiated: true });
  await until("page TWO", async () => (await title()) === "TWO", 15000);

  await rep.check(`${prefix}pool-side-panel-swipe-stays`, async () => {
    cpSync(ext, join(app.data, "ext-a"), { recursive: true });
    const { id } = await app.probe("sidePanel.extension", { action: "install", fixture: "ext-a" });
    await app.probe("sidePanel.extension", { action: "refresh" });
    await until("the side panel opens", () => app.probe("sidePanel.fixture", { action: "open", windowId: "w1", extensionId: id }));

    await sleep(1200);
    const width = (await workspace(app)).settings.extensionSidePanelWidth ?? 360;
    const state = await app.snapshot({ windowId: "w1" });
    const bounds = state.windows.find((window) => window.id === "w1").shell.contract.bounds;
    const where = await stays("side panel", bounds[2] - width / 2, bounds[3] / 2);
    await app.probe("sidePanel.fixture", { action: "close", windowId: "w1", extensionId: null });
    await sleep(600);
    return where;
  });

  await rep.check(`${prefix}pool-devtools-swipe-stays`, async () => {
    await closeDriver(app, "devTools", { tabId: "a" });
    for (const end = Date.now() + 8000; !(await app.targets()).some((t) => t.url.startsWith("devtools://")); await sleep(150)) if (Date.now() > end) throw new Error("DevTools never opened");
    await sleep(1500);
    const state = await app.snapshot({ windowId: "w1" });
    const bounds = state.windows.find((window) => window.id === "w1").shell.contract.bounds;
    const scan = [];
    for (const fraction of [300, 600, 900, 1150].map((x) => x / 1280)) {
      const x = fraction * bounds[2];
      scan.push([x, (await swipe(x, bounds[3] / 2, [])).target]);
    }
    const devtools = scan.find(([, target]) => !target);
    if (!scan[0][1] || !devtools) throw new Error(`page and DevTools not both under the card: ${JSON.stringify(scan)}`);
    return { scan, where: await stays("DevTools", devtools[0], bounds[3] / 2) };
  });

  await rep.check(`${prefix}pool-page-swipe-goes-back`, async () => {
    const where = await swipe(300, 400);
    await until("back to ONE", async () => (await title()) === "ONE", 4000);
    await untilSnapshot("page swipe goes back", async (_, state) => (await title()) === "ONE" &&
      state.tabs.some((tab) => tab.id === "a" && tab.url === url("one")));
    return where;
  });

  await rep.check(`${prefix}pool-discrete-page-swipe-goes-back`, async () => {
    await command(app, "navigate", "a", url("two"), { userInitiated: true });
    await until("page TWO again", async () => (await title()) === "TWO", 15000);
    await sleep(500);
    const where = await swipe(300, 400, [{ phase: "swipe", dx: 3, atMs: 0 }]);
    await until("back to ONE", async () => (await title()) === "ONE", 4000);
    await untilSnapshot("discrete page swipe goes back", async (_, state) => (await title()) === "ONE" &&
      state.tabs.some((tab) => tab.id === "a" && tab.url === url("one")));
    return where;
  });
  await rep.check(`${prefix}pool-no-haptics`, readHaptics);
  await app.quit();
  app = null;

  await rep.check("native geometry matches across fresh sidebar launches", async () => {
    for (const k of ["capsule", "list"]) assert.ok(near(got[prefix + "sidebar-" + k], got[prefix + "repeat-" + k]), JSON.stringify(got));

    return got;
  });

  app = await launch(resolve(appArg), {
    data: join(scratch, "data-haptic-detent"), fresh: true, onboarded: true, probe: true,
    session: session({
      profiles: ["Personal", "Work"],
      windows: [{ id: "w1", frame: [80, 80, 1280, 800] }],
      tabs: [{ id: "a", profileId: "default", url: url("one") }, { id: "b", profileId: "work", url: url("one") }],
      settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
    }),

  });
  await rep.check("native-input-pager-ticks-a-quarter-of-the-way", async () => {
    const sidebar = await until("native sidebar pager", async () => {
      const { sidebar, snapshot } = (await pager(app, "w1")).description;
      return sidebar.native && !sidebar.hidden && sidebar.pageWidth > 0 && snapshot?.phase === "idle" && snapshot.position === 0 ? sidebar : null;
    }, 15000);
    const [x, y, width, height] = sidebar.frame;
    const ticksFor = async (positions) => {
      const before = await readHaptics();
      let at = 0;
      const moves = positions.map((position, index) => {
        const dx = -(position - at) * sidebar.pageWidth * 2;
        at = position;
        return { phase: "changed", dx, atMs: 16 * (index + 1) };
      });
      const steps = timed([{ phase: "began", dx: 0, atMs: 0 }, ...moves, { phase: "ended", dx: 0, atMs: 16 * positions.length + 250 }]);
      const result = await app.probe("input.swipe", { windowId: "w1", x: x + width / 2, y: y + height / 2, steps, ignorePreference: true });
      assert.equal(result.eventCount, steps.length);
      const { state } = await until("native pager settles at home", async () => {
        const now = await pager(app, "w1");
        return now.state?.phase === "idle" && now.state.position === 0 ? now : null;
      });
      const after = await readHaptics();
      return { ticks: after.suppressed - before.suppressed, selected: state.selected };
    };
    const got = {
      short: await ticksFor([0.08, 0.15]),
      quarter: await ticksFor([0.1, 0.35]),
      wandering: await ticksFor([0.35, 0.2, 0.35, 0.45]),
      twice: await ticksFor([0.35, 0.02, 0.35, 0.02]),
    };
    assert.deepEqual(got, { short: { ticks: 0, selected: 0 }, quarter: { ticks: 1, selected: 0 },
      wandering: { ticks: 1, selected: 0 }, twice: { ticks: 2, selected: 0 } });
    return got;
  });
  await rep.check("native-input-pager-detent-suppresses-haptic", async () => {
    const sidebar = await until("native sidebar pager", async () => {
      const { sidebar, snapshot } = (await pager(app, "w1")).description;

      return sidebar.native && !sidebar.hidden && sidebar.pageWidth > 0 && snapshot?.phase === "idle" && snapshot.position === 0 ? sidebar : null;
    }, 15000);
    const [x, y, width, height] = sidebar.frame;
    assert.ok(width > 0 && height > 0 && sidebar.pageWidth <= 1000, `unbounded pager ${JSON.stringify(sidebar)}`);
    const before = await readHaptics();
    const steps = timed([
      { phase: "began", dx: 0, atMs: 0 },
      { phase: "changed", dx: -sidebar.pageWidth, atMs: 16 },
      { phase: "changed", dx: -sidebar.pageWidth, atMs: 32 },
      { phase: "ended", dx: 0, atMs: 64 },
    ]);
    const result = await app.probe("input.swipe", { windowId: "w1", x: x + width / 2, y: y + height / 2, steps, ignorePreference: true });
    assert.equal(result.eventCount, steps.length);
    assert.ok(result.where.target, `pager swipe missed ${JSON.stringify(result)}`);
    await untilSnapshot("pager crosses detent", (window) => window?.profileId === "work");
    await until("native pager settles at Work", async () => {
      const { state } = await pager(app, "w1");
      return state?.phase === "idle" && state.position === 1;
    });

    const after = await readHaptics();
    assert.ok(after.suppressed > before.suppressed, `detent did not suppress a haptic: ${JSON.stringify({ before, after })}`);
    return { before, after, where: result.where };
  });
  await rep.check("native-input-pager-no-haptics", readHaptics);
  await app.quit();
  app = null;
} catch (e) {
  rep.record("run", { error: e });
} finally {
  await app?.quit().catch(() => {});
  server.close();
  if (!keep && rep.disposable) rmSync(scratch, { recursive: true, force: true });
}
const failed = rep.results.filter((r) => !r.ok);
console.log(`${rep.results.length - failed.length}/${rep.results.length} passed${failed.length ? `; log ${rep.logFile}` : ""}`);
process.exit(failed.length ? 1 : 0);
