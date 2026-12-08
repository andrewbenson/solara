import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { pageProbe } from "../../../scripts/lib/page-probe.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error(`usage: node zoom-popover-test.mjs <Debug Solara.app> [--keep-data]

The zoom popover over a local page, under the legacy shell and then the native shell. Both open it through the native controls probe and check the native card's placement (236 wide,
8 from the page's right and top, the 48 pt bar plus its 0.5 border), fades in over PopoverMetrics.open, Zoom In
clicked through the window zooms the tab and keeps it open, and a click on the page outside the card dismisses it
without changing the zoom or the active tab.`);
  process.exit(2);
}
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-zoom-popover-"));
const rep = reporter(join(scratch, "zoom-popover-test.log"), { name: "zoom-popover-test" });

const server = createServer((req, res) => {
  res.writeHead(200, { "content-type": "text/html" });
  res.end(`<!doctype html><title>A</title><link rel="icon" href="data:,"><body>a</body>`);
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const pageUrl = `http://127.0.0.1:${server.address().port}/a`;
const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [{ id: "a", url: pageUrl, title: "A" }],
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
});

let app;
const driver = () => pageProbe(app);
const readZoom = () => driver().run("zoom", { windowId: "w1", tabId: "a" });
const click = ([x, y]) => app.probe("input.click", { windowId: "w1", x, y, asKey: true });
const nativeFrame = (frame) => frame && [frame.x, frame.y, frame.width, frame.height];
const untilSnapshot = async (what, accept, ms = 5000) => {
  const deadline = Date.now() + ms;
  let last;
  while (Date.now() < deadline) {
    last = await app.snapshot().catch((e) => ({ error: e.message }));
    if (!last.error && accept(last)) return last;
    await sleep(100);
  }
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};
const near = (a, b) => a && b && a.length === b.length && a.every((v, i) => Math.abs(v - b[i]) <= 0.5);
const areas = {};

try {
  for (const nativeShell of [false, true]) {
    const tag = nativeShell ? "native" : "legacy";
    app = await launch(resolve(appArg), {
      data: join(scratch, `data-${tag}`), fresh: true, session: fixture, onboarded: true, probe: true,
      env: { SOLARA_NATIVE_WINDOW_LAYOUT: nativeShell ? "1" : "0" },
      ready: false,
    });
    const page = await app.page(pageUrl);
    try {
      const deadline = Date.now() + 10000;
      let loaded = false;
      while (Date.now() < deadline && !loaded) {
        loaded = await page.eval("document.readyState === 'complete' && document.body?.textContent === 'a'");
        if (!loaded) await sleep(80);
      }
      if (!loaded) throw new Error("The Chromium zoom fixture did not finish loading");
    } finally {
      page.close();
    }
    await untilSnapshot("page A", (state) => state.tabs.some((tab) => tab.id === "a" && tab.title === "A"), 15000);

    await rep.check(`${tag}-opens`, async () => {
      await app.probe("pane.controls", { windowId: "w1", kind: "zoom" });
      await untilSnapshot("zoom open", (state) => state.windows.some((w) =>
        w.overlays.some((o) => o.kind === "zoom" && o.tabId === "a" && o.opacity === 1)));
      const z = await readZoom();
      areas[tag] = z.frame;
      const [x, y, w] = areas[tag];
      const want = [x + w - 8 - 236, y + 8, 236, 49];
      if (!near(z.card, want)) throw new Error(`card ${z.card}, expected native placement ${want}`);
      const snapshot = await untilSnapshot("the native zoom", (state) => state.windows.some((w) => w.id === "w1" && w.overlays.some((o) => o.kind === "zoom" && o.tabId === "a" && o.opacity === 1)));
      const overlay = snapshot.windows.find((w) => w.id === "w1")?.overlays.find((o) => o.kind === "zoom" && o.tabId === "a");
      if (!overlay.visible || !near(nativeFrame(overlay.frame), z.card) || !near(nativeFrame(overlay.area), z.frame) ||
        !overlay.controls.some((c) => c.id === "Zoom In (⌘+)" && near(nativeFrame(c.frame), z.controls[c.id])))
        throw new Error(`native zoom ${JSON.stringify(overlay)} vs ${JSON.stringify(z)}`);
      if ((await app.probe("storeUnavailable.state")).reactNativeStarted) throw new Error("the zoom driver started React Native");
      return { card: z.card };
    });

    {
      await rep.check(`${tag}-zoom-in-keeps-it-open`, async () => {
        const before = await app.snapshot();
        const previousZoom = before.tabs.find(({ id }) => id === "a").zoom;
        const { queued } = await driver().run("zoomClick", { windowId: "w1", tabId: "a" });
        if (!queued) throw new Error("Zoom In did not receive the pointer sequence");
        const snapshot = await untilSnapshot("native tab zoom", (state) =>
          state.tabs.some((tab) => tab.id === "a" && tab.zoom > previousZoom) &&
          state.windows.some((w) => w.overlays.some((o) => o.kind === "zoom" && o.tabId === "a" && o.visible)));
        const zoom = snapshot.tabs.find((tab) => tab.id === "a").zoom;
        if (!(await readZoom()).card) throw new Error("Zoom In closed the popover");
        return { zoom };
      });

      await rep.check(`${tag}-click-away`, async () => {
        const before = (await app.snapshot()).tabs.find((tab) => tab.id === "a").zoom;
        const [x, y, w, h] = areas[tag];
        await click([Math.round(x + w / 3), Math.round(y + h / 2)]);
        const snapshot = await untilSnapshot("native zoom dismissed", (state) =>
          !state.windows.some((window) => window.overlays.some((o) => o.kind === "zoom" && o.tabId === "a" && o.visible)));
        const after = { zoom: snapshot.tabs.find((tab) => tab.id === "a").zoom,
          active: snapshot.windows.find((window) => window.id === "w1").selectedTabId };
        if (after.zoom !== before || after.active !== "a") throw new Error(`click-away changed ${JSON.stringify(after)} (zoom was ${before})`);
        return after;
      });
    }
    await app.quit();
    app = null;
  }
  await rep.check("same-page-area", async () => {
    if (!near(areas.legacy, areas.native)) throw new Error(`legacy layout's area ${areas.legacy}, the native shell's ${areas.native}`);
    return areas.legacy;
  });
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
