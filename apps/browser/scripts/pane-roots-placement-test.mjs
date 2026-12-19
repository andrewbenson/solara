import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { inflateSync } from "node:zlib";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { command, workspace } from "../../../scripts/lib/workspace-probe.mjs";
import { placementPage } from "../../../scripts/lib/fixture-html.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error(`usage: node pane-roots-placement-test.mjs <Debug Solara.app> [--keep-data]

Compare native split overlays, page geometry, status motion and Site Controls across two fresh pooled-page launches.`);

  process.exit(2);
}
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-pane-roots-placement-"));
const rep = reporter(join(scratch, "pane-roots-placement-test.log"), { name: "pane-roots-placement-test" });

function readPng(buf) {
  let width = 0, height = 0, channels = 4;
  const idat = [];
  for (let at = 8; at < buf.length; ) {
    const length = buf.readUInt32BE(at), type = buf.toString("ascii", at + 4, at + 8);
    if (type === "IHDR") {
      width = buf.readUInt32BE(at + 8);
      height = buf.readUInt32BE(at + 12);
      channels = { 2: 3, 6: 4 }[buf[at + 17]];
    } else if (type === "IDAT") idat.push(buf.subarray(at + 8, at + 8 + length));
    at += 12 + length;
  }
  const raw = inflateSync(Buffer.concat(idat));
  const stride = width * channels;
  const data = Buffer.alloc(stride * height);
  for (let y = 0; y < height; y++) {
    const filter = raw[y * (stride + 1)];
    for (let x = 0; x < stride; x++) {
      const v = raw[y * (stride + 1) + 1 + x];
      const a = x >= channels ? data[y * stride + x - channels] : 0;
      const b = y ? data[(y - 1) * stride + x] : 0;
      const c = x >= channels && y ? data[(y - 1) * stride + x - channels] : 0;
      const p = a + b - c, pa = Math.abs(p - a), pb = Math.abs(p - b), pc = Math.abs(p - c);
      const pred = [0, a, b, (a + b) >> 1, pa <= pb && pa <= pc ? a : pb <= pc ? b : c][filter];
      data[y * stride + x] = (v + pred) & 255;
    }
  }
  return { width, height, channels, data };
}

function pixelDiff(pathA, pathB, scale, skips = []) {
  const A = readPng(readFileSync(pathA)), B = readPng(readFileSync(pathB));
  assert.deepEqual([A.width, A.height], [B.width, B.height], "capture dimensions");
  const masks = skips.map((rect) => rect.map((value) => value * scale));
  let max = 0, over = 0, x0 = Infinity, y0 = Infinity, x1 = -1, y1 = -1;
  for (let y = 0; y < A.height; y++)
    for (let x = 0; x < A.width; x++) {
      if (masks.some(([left, top, width, height]) => x >= left && x < left + width && y >= top && y < top + height)) continue;
      const i = (y * A.width + x) * A.channels, j = (y * B.width + x) * B.channels;
      let d = 0;
      for (let k = 0; k < 3; k++) d = Math.max(d, Math.abs(A.data[i + k] - B.data[j + k]));
      max = Math.max(max, d);
      if (d > 8) {
        over++;
        x0 = Math.min(x0, x), y0 = Math.min(y0, y), x1 = Math.max(x1, x), y1 = Math.max(y1, y);
      }
    }
  return { max, over, box: over ? [x0 / scale, y0 / scale, (x1 - x0 + 1) / scale, (y1 - y0 + 1) / scale] : null };
}

const server = createServer((req, res) => {
  res.writeHead(200, { "content-type": "text/html" });
  res.end(placementPage(req.url.slice(1)));
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const base = `http://127.0.0.1:${server.address().port}`;
const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [{ id: "a", url: `${base}/pa`, title: "PA" }, { id: "b", url: `${base}/pb`, title: "PB" }],
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
});

let app;
const STATES = ["split", "split-resized", "auto-hide"];
const got = [{}, {}];
const drive = (method, ...args) => command(app, method, ...args);
const placement = (action) => app.probe("pane.placement", { action }, { timeout: 5000 });
const controls = (kind) => app.probe("pane.controls", { kind, windowId: "w1" });
const overlayFrame = async (kind) => {
  const snap = await app.snapshot({ windowId: "w1", fields: ["windows.overlays"] });
  const row = snap.windows[0]?.overlays.find(o => o.tabId === "a" && o.kind === kind && o.visible);
  if (!row || (row.opacity ?? row.progress ?? 1) < 0.99) return null;
  const { x, y, width, height } = row.frame;
  return [x, y, width, height];
};

const until = async (what, body, ms = 8000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    last = await body().catch((e) => ({ error: String(e.message ?? e) }));
    if (last && !last.error) return last;
    await sleep(120);
  }
  throw new Error(`${what}: never true (last ${JSON.stringify(last)})`);
};
const untilSnapshot = async (what, accept, ms = 8000) => {
  const end = Date.now() + ms;
  let last;
  do {
    last = await app.snapshot({ windowId: "w1" });
    assert.equal(last.schema, 1);
    if (last.consistent && accept(last)) return last;
    await sleep(80);
  } while (Date.now() < end);
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};
const near = (a, b) => a && b && a.length === b.length && a.every((v, i) => Math.abs(v - b[i]) <= 0.5);
const overlayMasks = ({ find, pill }) => [find, [0, pill[1] - 4, pill[0] + pill[2] + 8, pill[3] + 8]];
function compareSplitFrames(first, second) {
  for (const key of ["find", "pill"]) assert.ok(near(first[key], second[key]), `${key}: ${first[key]} vs ${second[key]}`);
  for (const id of ["a", "b"]) {
    for (const key of ["frame", "renderer"]) {
      assert.ok(near(first.pages[id][key], second.pages[id][key]), `${id} ${key}: ${first.pages[id][key]} vs ${second.pages[id][key]}`);
    }
    const [a, b] = [first.pages[id].viewport, second.pages[id].viewport];
    assert.ok(a.every((size, index) => Math.abs(size - b[index]) <= 1), `${id} renderer viewports: ${a} vs ${b}`);
  }
}

try {
  for (const panes of [0, 1]) {
    app = await launch(resolve(appArg), { data: join(scratch, "data-" + panes), fresh: true, session: fixture, onboarded: true, probe: true });
    const g = got[panes];
    await untilSnapshot("page pool capability", (s) => s.poolAvailable === true);

    const splitPages = async () => {
      const leaves = await until("split leaves", async () => {
        const { split } = await app.probe("layout.fixture", { action: "describe", windowId: "w1" });
        const rows = split?.leaves;
        return rows?.a && rows?.b && !rows.a.hidden && !rows.b.hidden ? rows : null;
      });

      return Object.fromEntries(await Promise.all([["a", "/pa"], ["b", "/pb"]].map(async ([id, path]) => {
        const page = await app.page((target) => target.url === base + path);
        try {
          const expected = leaves[id].window.slice(2);
          const renderer = await until(id + " Chromium view reaches its split frame", async () =>
            (await placement("layers")).find(entry => entry.key === id && entry.onScreen && entry.drawn &&
              entry.frame.slice(2).every((value, index) => Math.abs(value - expected[index]) <= 1)));

          const fits = (size) => size.every((value, index) => Math.abs(value - expected[index]) <= 1);
          const deadline = Date.now() + 8000;
          let viewport = await page.eval("[innerWidth, innerHeight]");
          while (!fits(viewport) && Date.now() < deadline) {
            await sleep(80);
            viewport = await page.eval("[innerWidth, innerHeight]");
          }
          assert.ok(fits(viewport), `${id} renderer viewport ${viewport} did not settle at ${expected}`);
          const pixel = await page.send("Page.captureScreenshot", { format: "png", clip: { x: 16, y: 16, width: 1, height: 1, scale: 1 } });
          assert.deepEqual([...readPng(Buffer.from(pixel.data, "base64")).data.subarray(0, 3)], [255, 255, 255], `renderer paints the fixture for ${id}`);
          return [id, { frame: leaves[id].window, renderer: renderer.frame, viewport }];
        } finally {
          page.close();
        }
      })));
    };
    const snap = async (state) => {
      const path = join(app.data, (await app.probe("view.capture", { windowId: "w1" })).artifact);

      const native = await app.probe("view.capture", { windowId: "w1" });
      assert.match(native.artifact, /^\.solara-probe-window-[0-9a-f-]{36}\.png$/);
      const nativePath = join(app.data, native.artifact);
      const image = readPng(readFileSync(nativePath));
      assert.equal(image.width, native.width);
      assert.equal(image.height, native.height);
      const snapshot = await untilSnapshot("capture geometry", (s) => !!s.windows[0]?.contentFrame);
      assert.equal(native.scale, snapshot.coordinateSpace.displayScale);
      assert.ok(Math.abs(image.width / native.scale - snapshot.windows[0].contentFrame.width) <= 0.5);
      assert.ok(Math.abs(image.height / native.scale - snapshot.windows[0].contentFrame.height) <= 0.5);
      const pixels = pixelDiff(path, nativePath, native.scale);
      assert.ok(pixels.max <= 8, `consecutive native captures ${state}: ${JSON.stringify(pixels)}`);
      g[state] = { ...g[state], shot: path, nativeShot: nativePath, scale: native.scale };
    };
    await until("pages", async () => { const { tabs } = await workspace(app); return tabs.a.title === "PA" && tabs.b.title === "PB"; }, 20000);

    await rep.check(`${panes}-split-overlays`, async () => {
      const id = await drive("createSplit", ["a", "b"]);
      const pages = await splitPages();
      await drive("activate", "a");
      await drive("setFind", "a", { open: true, query: "selectable" });
      assert.ok((await placement("status")).accepted);
      await controls("cliIndicatorOn");
      await untilSnapshot("the left pane is selected", (state) => state.windows[0]?.selectedTabId === "a");
      await sleep(1200);
      g.split = { find: await until("find bar", () => overlayFrame("find")), pill: await until("native CLI pill", () => overlayFrame("cliPill")), pages };
      await snap("split");

      await drive("updateSplit", id, { sizes: [0.35, 0.65] });
      await sleep(1000);
      g["split-resized"] = { find: await until("resized find", () => overlayFrame("find")), pill: await until("native CLI pill", () => overlayFrame("cliPill")) };
      g["split-resized"].pages = await splitPages();
      assert.ok(g["split-resized"].pages.a.frame[2] < g.split.pages.a.frame[2], "the left pane shrinks");
      assert.ok(g["split-resized"].pages.b.frame[2] > g.split.pages.b.frame[2], "the right pane grows");
      await snap("split-resized");
      await drive("separateSplit", id);
      await drive("activate", "a");
      await drive("setFind", "a", { open: false, query: "" });
      await controls("cliIndicatorOff");
      await sleep(800);
      return { split: g.split, resized: g["split-resized"] };
    });

    await rep.check(`${panes}-auto-hide`, async () => {
      await drive("updateSettings", { hideToolbarWhileScrolling: true });
      await sleep(800);
      assert.ok((await placement("down")).accepted);
      await sleep(1200);
      assert.ok((await placement("status")).accepted);
      await sleep(600);
      g["auto-hide"] = {};
      await snap("auto-hide");
      const start = await until("status bubble", () => overlayFrame("statusBubble"));
      const frames = await placement("reveal");
      assert.equal(frames.length, 40);
      const inset = start[1] + start[3] - frames[0][2];
      const shifts = frames.map(([bottom, viewportBottom, pageBottom]) => {
        assert.ok(Number.isFinite(bottom) && Number.isFinite(viewportBottom) && Number.isFinite(pageBottom), "status bubble and page remain mounted");
        assert.ok(Math.abs(bottom - pageBottom - inset) <= 1, "status bubble follows the visible page bottom");
        return bottom - viewportBottom - inset;
      });
      g["auto-hide"].shifts = shifts;
      await placement("clear");
      await drive("updateSettings", { hideToolbarWhileScrolling: false });
      await sleep(800);
      return true;
    });

    await rep.check(`${panes}-peek-draws-site-controls-once-every-frame`, async () => {
      await drive("updateSettings", { addressBar: "sidebar" });
      if ((await workspace(app)).windows.w1.sidebarOpen) await drive("toggleSidebar", "w1");
      await sleep(1200);
      await controls("siteControls");
      await until("site controls open", async () => (await placement("cards")).length === 1);
      const counts = await placement("peek");
      assert.equal(counts.length, 90);

      const bad = counts.filter(([n]) => n !== 1);
      if (bad.length) throw new Error(`Site Controls drawn ${JSON.stringify(counts.map(([n]) => n))} times per frame`);
      const besideFrames = counts.filter(([, b]) => b > 0).length;
      if (!besideFrames) throw new Error("the peek never moved Site Controls beside it");
      return { frames: counts.length, besideFrames };
    });

    await app.quit().catch(() => {});
    app = null;
  }

  await rep.check("status-bubble-rides-the-toolbar", async () => {
    const [off, on] = [got[0]["auto-hide"]?.shifts, got[1]["auto-hide"]?.shifts];
    if (!off || !on) throw new Error("no samples");
    const moved = (xs) => xs.filter((x) => typeof x === "number" && Math.abs(x) > 0.5).length;
    const extent = (xs) => Math.max(0, ...xs.filter((x) => typeof x === "number").map(Math.abs));
    if (!moved(off)) throw new Error(`the toolbar never moved the status bubble on first launch: ${JSON.stringify(off)}`);
    if (!moved(on) || Math.abs(extent(on) - extent(off)) > 1) throw new Error(`status shift off ${JSON.stringify(off)}, on ${JSON.stringify(on)}`);
    return { off: extent(off), on: extent(on), frames: [moved(off), moved(on)] };
  });

  for (const state of STATES) {
    await rep.check(`same-${state}`, async () => {
      const [off, on] = [got[0][state], got[1][state]];
      if (!off?.shot || !on?.shot) throw new Error(`missing ${state} snapshots`);
      assert.equal(off.scale, on.scale, "capture scales");
      if (on.pages) compareSplitFrames(off, on);
      const d = pixelDiff(off.shot, on.shot, on.scale, on.pages ? overlayMasks(on) : []);
      if (d.max > 8) throw new Error(`snapshots differ: ${JSON.stringify(d)}`);
      return { find: on.find, pill: on.pill, pixels: d };
    });
  }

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
