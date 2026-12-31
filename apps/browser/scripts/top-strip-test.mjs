import { workspace, command, registrations, closeDriver, gesture, stripTools } from "../../../scripts/lib/workspace-probe.mjs";
import assert from "node:assert/strict";
import { assertDockTrace } from "./top-strip-dock.mjs";
import { screenMatrix, failedConditions, downloadSamples } from "./top-strip-support.mjs";
import { sidebarSession, assertSidebarPosition } from "./sidebar-position-test.mjs";
import { copyFileSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { validateNativeWork, validateWindowContract } from "./perf/native-work.mjs";
import { isDeepStrictEqual } from "node:util";
import { inflateSync } from "node:zlib";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg || args.includes("--help")) {
  console.error(
    "usage: node top-strip-test.mjs <Debug Solara.app> [--keep-data] [--only=reference|native|trailing|dock]\n\nThe top tab strip with pinned tabs, groups (expanded, collapsed, one holding a nested folder) and a split, across two fresh native launches: every item's span at the strip's middle within 0.5 pt of reference's, the store's strip entries, a click on a tab selects it, a click on a group's chip collapses it, hovering moves nothing, the two strips' pixels compared, every tooltip and VoiceOver name along the strip, the docked profile and downloads controls and the drop glow (pixels, and the glow's fade frame for frame), and the peek over a hidden strip: its slide in and out frame for frame at 30 fps, its downloads button holding it out, and a press in it reaching only what was pressed, not the address field under it. --only=dock checks command-path hide/show/reversal against the dock slide at the display rate, native per-row geometry, reference projected motion columns, actual strip/card/button endpoints and settle-to-peek admission; run once with SOLARA_NATIVE_WINDOW_LAYOUT=0 and once with =1. --only=trailing checks the leading profile slot and trailing-control frames with many tabs across window widths, acted Spaces fullscreen, profile switches, one-letter and long names, and the absent slot for a single unnamed profile; SOLARA_NATIVE_WINDOW_LAYOUT defaults to 0 for this regression.",
  );
  process.exit(args.includes("--help") ? 0 : 2);
}
const appPath = resolve(appArg);
const keep = args.includes("--keep-data");
const only = args.find((a) => a.startsWith("--only="))?.slice(7);
const scratch = mkdtempSync(join(tmpdir(), "ac-top-strip-"));
const rep = reporter(join(scratch, "top-strip-test.log"), { name: "top-strip-test" });

const tab = (id, extra = {}) => ({ id, url: `https://${id}.example/`, title: `Tab ${id}`, lastActiveAt: id === "t1" ? 9 : 1, ...extra });
const fixture = () =>
  session(sidebarSession({
    settings: { tabLayout: "top", appearance: "light" },
    profiles: ["Personal", "Work"],
    windows: [{ id: "w1", activeTabIds: { default: "t1", work: "k1" }, frame: [80, 80, 1600, 800] }],
    tabs: ["p1", "p2"]
      .map((id) => tab(id, { pinned: true }))
      .concat(["t1", "g1a", "g1b", "g2a", "g2b", "s1a", "s1b", "f0", "fa", "fb"].map((id) => tab(id)), [tab("t2", { muted: true })], ["k1", "k2", "k3"].map((id) => tab(id, { profileId: "work" }))),
    groups: [
      { id: "g1", windowId: "w1", profileId: "default", name: "Work", icon: null, color: "blue", collapsed: false, pinned: false, tabIds: ["g1a", "g1b"], createdAt: 1 },
      { id: "g2", windowId: "w1", profileId: "default", name: "", icon: null, color: null, collapsed: true, pinned: false, tabIds: ["g2a", "g2b"], createdAt: 2 },
      { id: "g3", windowId: "w1", profileId: "default", name: "Reading", icon: "symbol:book", color: "green", collapsed: false, pinned: false, tabIds: ["f0", "fa", "fb"], createdAt: 3 },
      { id: "g3c", windowId: "w1", profileId: "default", name: "Docs", icon: null, color: null, collapsed: false, pinned: false, parentId: "g3", tabIds: ["fa", "fb"], createdAt: 4 },
    ],
    splits: [{ id: "s1", windowId: "w1", tabIds: ["s1a", "s1b"], orientation: "horizontal", sizes: [0.5, 0.5] }],
  }));

const stripPointKind = (hit) => /WindowDragRegion/.test(hit) || /NativeLayoutStrip(?:Row|DropView)$/.test(hit.split(" < ")[0]) ? "drag" : /SwipeArea/.test(hit) ? "swipe" : "item";

const capture = async (app, path) => {
  const { artifact } = await app.probe("view.capture", { windowId: "w1" });
  copyFileSync(join(app.data, artifact), path);
  return path;
};
const shellOf = app => app.probe("layout.fixture", { windowId: "w1", action: "describe" });
const range = (start, end, step = 1) => Array.from({ length: Math.ceil((end - start) / step) }, (_, i) => start + i * step);
const bands = { t1: "#2b6cb0", g1a: "#f6e05e", t2: "#1a202c" };
async function pageReady(app, id) {
  let since = null;
  for (const end = Date.now() + 15000; Date.now() < end; await sleep(100)) {
    const ready = (await registrations(app)).some(p => p.tabId === id && p.ready);
    if (ready && (await workspace(app)).live[id]?.isLoading === false) {
      since ??= Date.now();
      if (Date.now() - since >= 500) return;
    } else since = null;
  }
  throw new Error(id + " navigation did not settle");
}

const STRIP_FIELDS = ["root.hostedKinds", "root.swipeSimulation", "root.haptics",
  ...["profileId", "selectedTabId", "tabIds", "topStrip", "stripPoints", "overlays", "dropTargets", "hoverLayout"].map((key) => "windows." + key), "windows.shell"];
const nativeSnapshot = (app, args = {}, options = {}) => app.snapshot({ windowId: "w1", topStrip: true, fields: STRIP_FIELDS, ...args }, options);
let waitFailure = 0;

function failWait(what, failed, state, args) {
  const path = join(scratch, `wait-failure-${++waitFailure}.json`);
  writeFileSync(path, JSON.stringify({ what, failed, args, state }, null, 2));
  throw new Error(`${what}: failed conditions: ${failed.join("; ")}; last snapshot: ${path}`);
}

async function untilSnapshot(app, what, accept, ms = 8000, args = {}) {
  const end = Date.now() + ms;
  let state;
  let failed;
  do {
    assert.ok(app.alive, `${what}: the owned instance exited`);
    try { state = await nativeSnapshot(app, args, { timeout: Math.max(1, Math.min(1000, end - Date.now())) }); }
    catch (error) { failWait(what, [`snapshot request succeeded (${error.message})`], state, args); }
    let conditions;
    try { conditions = accept(state.windows?.find((w) => w.id === "w1"), state); }
    catch (error) { failWait(what, [`condition evaluation succeeded (${error.message})`], state, args); }
    failed = failedConditions({ "snapshot consistent": () => state.consistent, ...conditions });
    if (!failed.length) return state;
    await sleep(50);
  } while (Date.now() < end);
  failWait(what, failed, state, args);
}

async function pointSamples(app, points, labels = false) {
  const rows = [];
  for (let at = 0; at < points.length; at += 4) {
    const chunk = points.slice(at, at + 4);
    if (labels) await preparePointLabels(app);
    const state = await untilSnapshot(app, "native point samples", (w) => ({
      "w?.stripPoints?.length === chunk.length": () => w?.stripPoints?.length === chunk.length
    }), 8000, { stripPoints: chunk, stripLabels: labels, topStrip: false, fields: ["windows.stripPoints"] });
    rows.push(...state.windows.find((w) => w.id === "w1").stripPoints);
  }
  return rows;
}

async function preparePointLabels(app) {
  await stripTools(app).act("w1", "mouse:moved:600,500");
}

function nativeWindow(state) { return state.windows.find((w) => w.id === "w1"); }

function compareItems(a, b) {
  assert.deepEqual(a.keys, b.keys);
  assert.ok(Math.abs(a.chip - b.chip) <= 0.5);
  assert.ok(Math.abs(a.scrolled - b.scrolled) <= 0.5);
  assert.equal(a.items.length, b.items.length);
  for (let i = 0; i < a.items.length; i++) {
    const ours = a.items[i], theirs = b.items[i];
    assert.deepEqual([ours.id, ours.kind], [theirs.id, theirs.kind]);
    for (const key of ["x", "y", "width", "height", "windowX", "windowY"]) assert.ok(Math.abs(ours[key] - theirs[key]) <= 0.5, `${ours.kind}/${ours.id} ${key}`);
    assert.equal(ours.alpha, theirs.alpha);
  }
}

async function nativeCapture(app, legacy, band = 42) {
  if (!legacy) return null;
  const capture = await app.probe("view.capture", { windowId: "w1" });
  assert.equal(capture.consistent, true, "native capture is consistent around the PNG");
  assert.match(capture.artifact, /^\.solara-probe-window-[a-f0-9-]+\.png$/);
  const path = join(app.data, capture.artifact);
  const ours = readPng(path), theirs = readPng(legacy);
  assert.deepEqual([ours.width, ours.height], [capture.width, capture.height]);
  assert.deepEqual([ours.width, ours.height], [theirs.width, theirs.height]);
  assert.equal(capture.scale, 2);
  assert.ok(stripDiff(ours, theirs, 0, band).share < 0.01, "native capture matches the JS window capture");
  return path;
}

function readPng(path) {
  const buf = readFileSync(path);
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

function crop(png, left, right) {
  const width = (right - left) * 2;
  const data = Buffer.alloc(width * png.height * png.channels);
  for (let y = 0; y < png.height; y++) png.data.copy(data, y * width * png.channels, (y * png.width + left * 2) * png.channels, (y * png.width + right * 2) * png.channels);
  return { width, height: png.height, channels: png.channels, data };
}

function stripDiff(a, b, top, bottom, threshold = 24) {
  let differ = 0, total = 0, worst = 0;
  const columns = [];
  for (let y = top * 2; y < bottom * 2; y++)
    for (let x = 0; x < Math.min(a.width, b.width); x++) {
      const i = (y * a.width + x) * a.channels, j = (y * b.width + x) * b.channels;
      const d = Math.max(Math.abs(a.data[i] - b.data[j]), Math.abs(a.data[i + 1] - b.data[j + 1]), Math.abs(a.data[i + 2] - b.data[j + 2]));
      total++;
      if (d > threshold) {
        differ++;
        columns[x >> 1] = (columns[x >> 1] ?? 0) + 1;
      }
      worst = Math.max(worst, d);
    }
  const hot = columns.flatMap((n, x) => (n > 4 ? [x] : []));
  return { share: differ / total, worst, hot: hot.length ? `${hot[0]}..${hot.at(-1)} (${hot.length} columns)` : "" };
}

const SWIPE = [{ phase: "began", dx: 0, dy: 0 }, ...[-30, -30, -30, -30].map((dx) => ({ phase: "changed", dx, dy: 0 }))].map((step, i) => ({ ...step, atMs: i * 16, timestampMs: i * 16 }));
const LOOKS = ["paging", "flipped", "bands", "capture", "peek"];
const flick = [["began", 0], ["changed", -18], ["changed", -22], ["changed", -22], ["ended", 0]]
  .map(([phase, dx], i) => ({ phase, dx, dy: 0, atMs: i * 16, timestampMs: i * 16, dispatch: "app" }));

async function measure(label) {
  const data = join(scratch, label, "data");
  const app = await launch(appPath, { data, session: fixture(), probe: true });
  const { strip, act, scan, postDrag, file } = stripTools(app);
  const model = () => workspace(app);
  const windowState = async () => (await model()).windows.w1;
  const drive = (...args) => command(app, ...args);
  const toggle = async (wait = 600, id = "w1") => {
    await drive("toggleSidebar", id);
    await sleep(wait);
  };
  const show = async (wait = 400, id = "w1") => {
    await strip("show", "", 0, 0, id);
    await sleep(wait);
  };
  const live = async () => (await strip()).peek.live;
  const monitors = async () => (await strip()).peekMonitors;
  const closeDownloads = async () => {
    await drive("closePanel", "w1");
    await drive("setDownloadsOpen", "w1", false);
  };
  const swipe = (x, y, steps = flick) => gesture(app, "w1", x, y, steps);
  const prepare = async (look, on) => {
    if (look === "paging") {
      if (on) return swipe(700, 22, SWIPE);
      await swipe(700, 22, [{ phase: "changed", dx: 60, dy: 0, atMs: 0, timestampMs: 0 }, { phase: "ended", dx: 0, dy: 0, atMs: 16, timestampMs: 16 }]);
      return drive("switchProfile", "w1", "default");
    }
    if (look === "flipped") return drive("updateSettings", { appearance: on ? "dark" : "light" });
    if (look === "peek") {
      if (on) { await toggle(); await show(); }
      else { await strip("hide"); await toggle(); }
      return;
    }
    const ids = look === "bands" ? Object.keys(bands) : ["t1", "p1", "g1a"];
    const checkThemes = async () => {
      const state = await model();
      for (const id of ids) assert.equal(state.live[id]?.themeColor, bands[id]);
    };
    if (on) {
      const front = (await windowState()).activeTabIds.default;
      for (const id of [...ids, front]) {
        await drive("activate", id);
        await pageReady(app, id);
      }
    }
    if (look === "bands") {
      if (!on) await checkThemes();
      await drive("updateSettings", { extendWebsiteColor: on });
    }
    for (const id of ids) assert.ok(await strip(look === "bands" ? "theme" : "media", id, Number(on)));
    if (look === "bands" && on) { await sleep(900); await checkThemes(); }
  };

  try {
    await sleep(2500);
    const initial = await model();
    const appearance = { mode: initial.settings.appearance, dark: initial.ui.appDark };
    rep.log({ label, appearance });
    assert.deepEqual(appearance, { mode: "light", dark: false }, "both strip references start in light appearance");
    const viewportArgs = { topStrip: false, fields: ["windows.frame", "windows.shell"] };
    const restored = nativeWindow(await nativeSnapshot(app, viewportArgs));
    const matrix = screenMatrix(await strip("screen"), [1600]);
    const W = matrix.widths[0], H = matrix.height;
    rep.log({ label, screenMatrix: matrix });
    writeFileSync(join(scratch, `${label}-screen-matrix.json`), JSON.stringify(matrix, null, 2));
    if (matrix.skipped.length || H <= 500) {
      rep.record(`${label}: complete strip comparison`, { skip: `the complete fixture needs a 1600 pt width and height above 500 pt; screen visibleFrame is ${JSON.stringify(matrix.visibleFrame)}` });
      await app.quit();
      return null;
    }
    assert.equal(await strip("resize", "", W, H), true);
    const resized = nativeWindow(await untilSnapshot(app, `the actual strip fixture is ${W} by ${H}`, (w) => ({
      "Math.abs((w?.frame?.width ?? w?.frame?.[2]) - W) <= 0.5": () => Math.abs((w?.frame?.width ?? w?.frame?.[2]) - W) <= 0.5,
      "Math.abs(w?.shell?.contract?.bounds?.[2] - W) <= 0.5": () => Math.abs(w?.shell?.contract?.bounds?.[2] - W) <= 0.5,
      "Math.abs(w?.shell?.contract?.bounds?.[3] - H) <= 0.5": () => Math.abs(w?.shell?.contract?.bounds?.[3] - H) <= 0.5
    }),
    8000, viewportArgs));
    rep.log({ label, viewport: { restored: { frame: restored?.frame, bounds: restored?.shell?.contract?.bounds }, resized: { frame: resized.frame, bounds: resized.shell.contract.bounds } } });
    await assertSidebarPosition(app);
    const kinds = (await nativeSnapshot(app)).hostedKinds;
    const owned = (await shellOf(app)).nativeLayout;

    assert.equal(kinds.includes("topStrip"), !owned, `legacy topStrip factory admission: ${kinds}`);
    await untilSnapshot(app, "top strip admission", (_, state) => ({
      "state.hostedKinds.includes(\"topStrip\") === (!owned)": () => state.hostedKinds.includes("topStrip") === (!owned)
    }));
    const hello = await app.probe("probe.hello");
    assert.ok(hello.capabilities.includes("state.snapshot"));
    const layoutSnapshot = await nativeSnapshot(app);
    const shell = nativeWindow(layoutSnapshot).shell;
    validateWindowContract(shell.contract);
    validateNativeWork(shell.nativeWork);
    assert.equal(shell.contract.hostCounts.topStrip, 1, "one native top-strip host only on the native path");
    await rep.check("the strip's + selects its placeholder in page mode and toggles the Command Bar in Command Bar mode", async () => {
      const firstState = await model();
      const { newTabOpens, newTabPosition } = firstState.settings;
      const before = { newTabOpens, newTabPosition, profileId: firstState.windows.w1.profileId, active: firstState.windows.w1.activeTabIds.default };
      const made = [];
      try {
        await drive("switchProfile", "w1", "work");
        await drive("updateSettings", { newTabPosition: "bottom" });
        for (const opens of ["page", "commandBar"]) {
          await drive("updateSettings", { newTabOpens: opens });
          await drive("activate", "k1");
          const ready = await untilSnapshot(app, "the work strip's + is visible", (w) => ({
            "the Work profile is selected": () => w?.profileId === "work",
            "one + control is mounted": () => w?.topStrip?.items?.items.filter((item) => item.kind === "newTab").length === 1
          }));
          const button = nativeWindow(ready).topStrip.items.items.find((item) => item.kind === "newTab");
          assert.ok(button.windowX >= 0 && button.windowX + button.width <= W, "the + click is inside the actual window");
          await act("w1", `click:${button.windowX + button.width / 2},${button.windowY + button.height / 2}`);
          if (opens === "commandBar") {
            const poll = async (what, read, accept) => {
              const end = Date.now() + 8000;
              let last;
              while (Date.now() < end) {
                last = await read();
                if (accept(last)) return last;
                await new Promise((done) => setTimeout(done, 100));
              }
              assert.fail(`${what}: ${JSON.stringify(last)}`);
            };
            const barOpen = async () => {
              const state = await model();
              const p = state.windowUi.w1?.panel;
              return { open: p?.open === true && p?.newTab != null, active: state.windows.w1.activeTabIds.work, placeholders: Object.values(state.tabs).filter(t => t.newTabPlaceholder).length };
            };
            const opened = await poll("the strip's + opens the Command Bar over k1", barOpen, (got) => got.open);
            assert.deepEqual(opened, { open: true, active: "k1", placeholders: 0 }, "in Command Bar mode the strip's + toggles the bar as on main and makes no tab");
          await act("w1", `click:${button.windowX + button.width / 2},${button.windowY + button.height / 2}`);
            const closed = await poll("a second + closes the Command Bar", barOpen, (got) => !got.open);
            assert.deepEqual(closed, { open: false, active: "k1", placeholders: 0 }, "closing the bar leaves k1 selected and no placeholder");
            continue;
          }
          const selected = await untilSnapshot(app, "the + placeholder is selected without an ordinary strip item", (w) => ({
            "a new tab is selected": () => !!w?.selectedTabId && !["k1", "k2", "k3"].includes(w.selectedTabId),
            "the placeholder has no duplicate tab item": () => !w?.topStrip?.items?.items.some((item) => item.kind === "tab" && item.id === w.selectedTabId),
            "the + control remains unique": () => w?.topStrip?.items?.items.filter((item) => item.kind === "newTab").length === 1
          }));
          const first = nativeWindow(selected).selectedTabId;
          made.push(first);
          assert.equal((await model()).tabs[first]?.newTabPlaceholder, true);
          await app.probe("input.key", { windowId: "w1", key: "t", keyCode: 17, modifiers: ["command"] });
          const repeated = await untilSnapshot(app, "repeated Cmd-T keeps the prior empty strip row", (w) => ({
            "a fresh placeholder is selected": () => !!w?.selectedTabId && w.selectedTabId !== first && !["k1", "k2", "k3"].includes(w.selectedTabId),
            "the settled empty tab has a strip row": () => w?.topStrip?.items?.items.some((item) => item.kind === "tab" && item.id === first),
            "the new placeholder has no duplicate row": () => !w?.topStrip?.items?.items.some((item) => item.kind === "tab" && item.id === w.selectedTabId)
          }));
          const second = nativeWindow(repeated).selectedTabId;
          made.push(second);
          assert.notEqual((await model()).tabs[first]?.newTabPlaceholder, true);
          await drive("activate", "k1");
          assert.equal(!!(await model()).tabs[second], false, "leaving the strip's untouched placeholder discards it");
          await drive("closeTab", first);
        }
        return { settings: ["page", "commandBar"], tabs: made };
      } finally {
        await drive("activate", "k1");
        for (const id of made) if ((await model()).tabs[id]) await drive("closeTab", id);
        await drive("updateSettings", { newTabOpens, newTabPosition });
        await drive("switchProfile", "w1", before.profileId);
        await drive("activate", before.active);
      }
    });
    const xs = range(60, W - 90, 0.5);
    const hits = await scan("hit", xs, 21);
    const out = { width: W, height: H, spans: [] };
    let cur = null;
    hits.forEach((h, i) => {
      const on = /ContextMenuArea|ImageView|Symbol|FadeLabel|Strip(TabChip|PinnedCell|GroupHeader|FolderChip|SplitPart|IconButton|NewTabButton)/.test(h);
      const kind = /^SolaraUI.StripIconButton < NSView < SolaraUI.StripGroupView/.test(h) ? "groupClose" : h.split(/[ :<(]/)[0];
      if (on && !cur) cur = [xs[i], xs[i], kind];
      else if (on) cur[1] = xs[i];
      else if (cur) { out.spans.push(cur); cur = null; }
    });
    if (cur) out.spans.push(cur);
    const nativeSpans = [];
    let span = null;
    for (const row of await pointSamples(app, Array.from({ length: (W - 150) * 2 }, (_, i) => [60 + i / 2, 21]))) {
      const on = /ContextMenuArea|ImageView|Symbol|FadeLabel|Strip(TabChip|PinnedCell|GroupHeader|FolderChip|SplitPart|IconButton|NewTabButton)/.test(row.hit);
      const kind = /^SolaraUI.StripIconButton < NSView < SolaraUI.StripGroupView/.test(row.hit) ? "groupClose" : row.hit.split(/[ :<(]/)[0];
      if (on && !span) span = [row.x, row.x, kind];
      else if (on) span[1] = row.x;
      else if (span) { nativeSpans.push(span); span = null; }
    }
    if (span) nativeSpans.push(span);
    assert.deepEqual(nativeSpans, out.spans, "the native snapshot sees the same hit spans");
    {
      ({ items: out.items, keys: out.keys } = await strip());

      const state = await untilSnapshot(app, "native strip items", (w) => ({
        "!!w?.topStrip?.items": () => !!w?.topStrip?.items
      }));
      const observed = nativeWindow(state).topStrip;
      compareItems(observed.items, out.items);
      assert.deepEqual(observed.keys, out.keys);
    }
    const png = join(scratch, label + ".png");
    out.snapshot = await capture(app, png);

    await nativeCapture(app, out.snapshot);
    out.looks = {};
    for (const look of LOOKS) {
      const shot = join(scratch, label + "-" + look + ".png");
      await prepare(look, true);
      await sleep(900);
      out.looks[look] = await capture(app, shot);

      await nativeCapture(app, out.looks[look], look === "peek" ? 56 : 42);
      if (look === "peek") {
        out.peekHit = await act("w1", "hit:200,22");
        assert.equal((await pointSamples(app, [[200, 22]]))[0].hit, out.peekHit);
      }
      await prepare(look, false);
      await sleep(600);
    }

    await toggle();
    await strip("tracePeek");
    await sleep(50);
    await show(500);
    const peekShown = await live();

    await untilSnapshot(app, "peek shown", (w) => ({
      "w?.topStrip?.peek?.live === true": () => w?.topStrip?.peek?.live === true,
      "w.topStrip.peek.live === peekShown": () => w.topStrip.peek.live === peekShown
    }));
    await strip("hide");
    await sleep(600);
    out.peekMotion = await strip("peek");

    {
      const state = await untilSnapshot(app, "native peek trace and hidden state", (w) => ({
        "w?.topStrip?.peek?.live === false": () => w?.topStrip?.peek?.live === false,
        "w.topStrip.peekTrace?.length > 3": () => w.topStrip.peekTrace?.length > 3
      }), 8000, { stripTrace: "peek", fields: ["windows.topStrip"] });
      assert.deepEqual(nativeWindow(state).topStrip.peekTrace, out.peekMotion.slice(-128));
    }
    await drive("toggleSidebar", "w1");
    await sleep(600);
    await toggle();
    await show();
    out.peekHeld = { hit: await act("w1", `hit:${W - 31},27`) };

    await untilSnapshot(app, "native hit before the click", (w) => ({
      "!w.topStrip.downloadsOpen": () => !w.topStrip.downloadsOpen,
      "w.stripPoints.some((p) => p.x === W - 31 && p.y === 27 && p.hit === out.peekHeld.hit)": () => w.stripPoints.some((p) => p.x === W - 31 && p.y === 27 && p.hit === out.peekHeld.hit)
    }), 8000, { stripPoints: [[W - 31, 27]] });
    await act("w1", `click:${W - 31},27`);
    await sleep(400);
    const held = await strip();
    Object.assign(out.peekHeld, { open: held.downloadsOpen, panel: held.panelOpen });
    writeFileSync(join(scratch, `${label}-peek-held.json`), JSON.stringify(out.peekHeld, null, 2));
    assert.equal(out.peekHeld.open, true, `peek downloads click opens the list: ${JSON.stringify(out.peekHeld)}`);
    await untilSnapshot(app, "native downloads open", (w) => ({
      "w.topStrip.downloadsOpen === out.peekHeld.open": () => w.topStrip.downloadsOpen === out.peekHeld.open,
      "w.topStrip.panelOpen === out.peekHeld.panel": () => w.topStrip.panelOpen === out.peekHeld.panel
    }), 8000);
    await drive("closePanel", "w1");
    await strip("hide");
    await sleep(500);
    out.peekHeld.heldLive = await live();
    {
      writeFileSync(join(scratch, "native-peek-held.json"), JSON.stringify(out.peekHeld, null, 2));
      await untilSnapshot(app, `downloads hold peek after hide (${JSON.stringify(out.peekHeld)})`, (w) => ({
        "w?.topStrip?.peek?.live === out.peekHeld.heldLive": () => w?.topStrip?.peek?.live === out.peekHeld.heldLive,
        "w.overlays.some((o) => o.kind === \"downloads\" && o.visible)": () => w.overlays.some((o) => o.kind === "downloads" && o.visible)
      }));
    }
    await drive("setDownloadsOpen", "w1", false);
    await sleep(800);
    out.peekHeld.afterClose = await live();
    await untilSnapshot(app, "closed downloads release peek before strip restore", (w) => ({
      "w?.topStrip?.peek?.live === out.peekHeld.afterClose": () => w?.topStrip?.peek?.live === out.peekHeld.afterClose,
      "!w.overlays.some((o) => o.kind === \"downloads\" && o.visible)": () => !w.overlays.some((o) => o.kind === "downloads" && o.visible)
    }));
    await drive("toggleSidebar", "w1");
    await sleep(600);
    await toggle();
    await show();
    out.peekPress = { presses: [] };
    await act("w1", "mouse:moved:600,22");
    const ax = await scan("ax", range(0, W), 22);
    const matches = range(0, W).filter(x => ax[x].split(" < ")[0].startsWith("AXRadioButton|g1a.example|"));
    const peekTabX = matches.length ? (matches[0] + matches.at(-1)) / 2 : null;

    assert.ok(Number.isFinite(peekTabX), "the live peek exposes the g1a tab's accessibility span");
    const press = async (x, y) => {
      await act("w1", `mouse:down:${x},${y}`);
      await sleep(100);
      await act("w1", `mouse:up:${x},${y}`);
      await sleep(500);
      const s = await strip();
      return { panel: s.panelOpen, active: (await windowState()).activeTabIds.default, downloads: s.downloadsOpen };
    };

    for (const [x, y, what] of [[peekTabX, 22, "tab"], [W - 31, 27, "downloads"]]) {
      const hit = await act("w1", `hit:${x},${y}`);
      await untilSnapshot(app, `${what} native hit before press`, (w) => ({
        "(w?.topStrip?.peek?.live === true)": () => (w?.topStrip?.peek?.live === true),
        "w.stripPoints.some((p) => p.x === x && p.y === y && p.hit === hit)": () => w.stripPoints.some((p) => p.x === x && p.y === y && p.hit === hit)
      }), 8000, { stripPoints: [[x, y]] });
      const seen = { what, hit, ...await press(x, y) };
      out.peekPress.presses.push(seen);
      await untilSnapshot(app, `${what} native state after press`, (w) => ({
        "w?.selectedTabId === seen.active": () => w?.selectedTabId === seen.active,
        "w.topStrip.panelOpen === seen.panel": () => w.topStrip.panelOpen === seen.panel,
        "w.topStrip.downloadsOpen === seen.downloads": () => w.topStrip.downloadsOpen === seen.downloads
      }));
      await closeDownloads();
      await sleep(500);
      await show();
    }
    await drive("activate", "t1");
    await strip("hide");
    await sleep(700);
    out.peekPress.fieldHit = await act("w1", "hit:600,24");
    await untilSnapshot(app, "native address field hit before press", (w) => ({
      "(w?.topStrip?.peek?.live === false)": () => (w?.topStrip?.peek?.live === false),
      "w.stripPoints.some((p) => p.x === 600 && p.y === 24 && p.hit === out.peekPress.fieldHit)": () => w.stripPoints.some((p) => p.x === 600 && p.y === 24 && p.hit === out.peekPress.fieldHit)
    }), 8000, { stripPoints: [[600, 24]] });
    out.peekPress.field = (await press(600, 24)).panel;
    await untilSnapshot(app, "native address panel opens after press", (w) => ({
      "w.topStrip.panelOpen === out.peekPress.field": () => w.topStrip.panelOpen === out.peekPress.field
    }));
    await drive("closePanel", "w1");
    await sleep(400);
    await toggle();
    const peekSwipeBefore = await untilSnapshot(app, "before peek swipe", () => ({}));
    await toggle();
    await show();
    out.peekSwipe = { where: (await swipe(700, 22)).where };
    await sleep(700);
    Object.assign(out.peekSwipe, { profile: (await windowState()).profileId, live: await live() });

    await untilSnapshot(app, "peek swipe native profile, route and visibility", (w, state) => ({
      "state.swipeSimulation.count === peekSwipeBefore.swipeSimulation.count + 1": () => state.swipeSimulation.count === peekSwipeBefore.swipeSimulation.count + 1,
      "w?.profileId === out.peekSwipe.profile": () => w?.profileId === out.peekSwipe.profile,
      "state.swipeSimulation.where?.hit === out.peekSwipe.where.hit": () => state.swipeSimulation.where?.hit === out.peekSwipe.where.hit,
      "state.swipeSimulation.where?.target === out.peekSwipe.where.target": () => state.swipeSimulation.where?.target === out.peekSwipe.where.target,
      "(w?.topStrip?.peek?.live === out.peekSwipe.live)": () => (w?.topStrip?.peek?.live === out.peekSwipe.live)
    }));
    await drive("switchProfile", "w1", "default");
    await sleep(600);
    await strip("hide");
    await sleep(600);
    await toggle();
    const dropLink = async peek => {
      const win = await windowState();
      const seen = { before: { ...win, peekLive: await live() } };
      const x = peek ? 200 : W - 25, y = peek ? 27 : 21;
      seen.hit = await act("w1", `hit:${x},${y}`);
      seen.over = await file("w1", "move", x, y, { urls: ["https://dropped.example/"] });
      if (peek) {
        await sleep(100);
        seen.move = await file("w1", "move", 300, y);
      }
      await sleep(peek ? 300 : 200);
      seen.drop = await file("w1", "drop", peek ? 300 : x, y);
      await sleep(800);
      seen.state = { ...await windowState(), peekLive: await live() };
      const ids = seen.state.tabIds;
      seen.added = ids.find(id => !win.tabIds.includes(id)) ?? null;
      seen.after = seen.added ? ids[ids.indexOf(seen.added) - 1] ?? null : "none";
      return seen;
    };
    await toggle();
    await show();
    out.peekFile = await dropLink(true);

    const dropDiagnostics = join(scratch, `${label}-peek-drop.json`);
    if (!out.peekFile.added) {
      const snapshot = await app.snapshot({ windowId: "w1", topStrip: true, stripPoints: [[200, 27], [300, 27]],
        dropTargets: [200, 300].map((x) => ({ x, y: 27, type: "public.url" })),
        fields: [...STRIP_FIELDS, "windows.sidebarOpen", "root.fileDropResults", "root.fileDropSequence"] }, { timeout: 5000 }).catch((error) => ({ error: error.message }));
      writeFileSync(dropDiagnostics, JSON.stringify({ label, drop: out.peekFile, snapshot }, null, 2));
    }
    assert.ok(out.peekFile.added, `peek drop added a tab: ${JSON.stringify(out.peekFile)} (diagnostics ${dropDiagnostics})`);
    await untilSnapshot(app, "peek drop native order", (w, state) => {
      const added = state.tabs.find((t) => t.id === out.peekFile.added && t.url === "https://dropped.example/");
      return {
        "dropped tab exists with its expected URL": () => !!added,
        "dropped tab belongs to the window": () => !!added && w.tabIds.includes(added.id),
        "dropped tab follows the expected predecessor": () => !!added && (w.tabIds[w.tabIds.indexOf(added.id) - 1] ?? null) === out.peekFile.after,
      };
    }, 8000, { fields: [...STRIP_FIELDS, "tabs.url"] });
    await drive("closeTab", out.peekFile.added);
    await drive("activate", "t1");
    await toggle();
    out.peekFrames = {};
    for (const value of [0.25, 0.5, 0.75]) {
      const shot = join(scratch, `${label}-peek-${value}.png`);
      await toggle();
      await show();
      await strip("pin", "", value);
      await sleep(200);
      out.peekFrames[value] = await capture(app, shot);

      await nativeCapture(app, out.peekFrames[value], 80);
      await strip("pin", "", 1);
      await strip("hide");
      await sleep(600);
      await toggle();
    }
    const { points: downloadsPoints, verticalCount } = downloadSamples(W, H);
    const downloadEdges = (rows) => rows.flatMap((row, i) => i === 0 || i === verticalCount || row.hit !== rows[i - 1].hit ? [`${row.x},${row.y} ${row.hit}`] : []);
    const downloadsAt = async (x, y) => {
      await act("w1", `click:${x},${y}`);
      await sleep(100);
      await drive("closePanel", "w1");
      await sleep(600);
      const points = [];
      for (const [x, y] of downloadsPoints) points.push({ x, y, hit: await act("w1", `hit:${x},${y}`) });
      return downloadEdges(points);
    };
    await toggle();
    await show();
    out.downloadsAt = await downloadsAt(W - 31, 27);

    assert.deepEqual(downloadEdges(await pointSamples(app, downloadsPoints)), out.downloadsAt);
    await drive("setDownloadsOpen", "w1", false);
    await sleep(600);
    await toggle();
    const dockedBefore = await untilSnapshot(app, "before docked swipe", () => ({}));
    const dockXs = [...range(86, 230, 0.5), ...range(W - 118, W, 0.5)];
    const dockHits = await scan("hit", dockXs, 21);
    out.docked = { edges: [], downloadsHit: dockHits[dockXs.indexOf(W - 25)] };
    dockHits.forEach((hit, i) => {
      const kind = stripPointKind(hit);
      if (!i || kind !== stripPointKind(dockHits[i - 1])) out.docked.edges.push(dockXs[i] + " " + kind);
    });

    const dockedEdges = [];
    const dockedPoints = await pointSamples(app, [...Array.from({ length: 288 }, (_, i) => [86 + i / 2, 21]), ...Array.from({ length: 236 }, (_, i) => [W - 118 + i / 2, 21])]);
    for (const point of dockedPoints) {
      const kind = stripPointKind(point.hit);
      if (!dockedEdges.length || !dockedEdges.at(-1).endsWith(` ${kind}`)) dockedEdges.push(`${point.x} ${kind}`);
    }
    assert.deepEqual(dockedEdges, out.docked.edges);
    assert.equal(dockedPoints.find((p) => p.x === W - 25).hit, out.docked.downloadsHit);
    out.docked.swipe = (await swipe(W - 25, 21)).where;
    await sleep(600);
    out.docked.swipedTo = (await windowState()).profileId;

    await untilSnapshot(app, "docked swipe native profile and route", (w, state) => ({
      "state.swipeSimulation.count === dockedBefore.swipeSimulation.count + 1": () => state.swipeSimulation.count === dockedBefore.swipeSimulation.count + 1,
      "w?.profileId === out.docked.swipedTo": () => w?.profileId === out.docked.swipedTo,
      "state.swipeSimulation.where?.hit === out.docked.swipe.hit": () => state.swipeSimulation.where?.hit === out.docked.swipe.hit,
      "state.swipeSimulation.where?.target === out.docked.swipe.target": () => state.swipeSimulation.where?.target === out.docked.swipe.target
    }));
    await drive("switchProfile", "w1", "default");
    await sleep(600);
    const dockDrop = await dropLink(false);
    Object.assign(out.docked, { over: dockDrop.over, added: dockDrop.added, dropped: dockDrop.after });

    assert.ok(out.docked.added, "docked drop added a tab");
    await untilSnapshot(app, "docked drop native order", (w, state) => {
      const added = state.tabs.find((t) => t.id === out.docked.added && t.url === "https://dropped.example/");
      return {
        "dropped tab exists with its expected URL": () => !!added,
        "dropped tab belongs to the window": () => !!added && w.tabIds.includes(added.id),
        "dropped tab follows the expected predecessor": () => !!added && (w.tabIds[w.tabIds.indexOf(added.id) - 1] ?? null) === out.docked.dropped,
      };
    }, 8000, { fields: [...STRIP_FIELDS, "tabs.url"] });
    await drive("closeTab", out.docked.added);
    await drive("activate", "t1");
    await sleep(500);
    await preparePointLabels(app);
    const labelsAt = async kind => {
      const positions = range(60, W);
      const values = await scan(kind, positions, 21);
      return values.flatMap((v, i) => v !== (i ? values[i - 1] : null) ? [[positions[i], v]] : []);
    };
    out.labels = { tips: await labelsAt("tip"), ax: await labelsAt("ax") };

    const nativeLabels = { tips: [], ax: [] };
    for (const row of await pointSamples(app, Array.from({ length: W - 60 }, (_, i) => [60 + i, 21]), true)) {
      for (const [key, value] of [["tips", row.tip], ["ax", row.ax]]) if (!nativeLabels[key].length || nativeLabels[key].at(-1)[1] !== value) nativeLabels[key].push([row.x, value]);
    }
    assert.deepEqual(nativeLabels, out.labels, "native tooltip spans and AX labels match the JS read");
    out.dockedShots = {};
    const nameRun = out.labels.ax.findIndex(([, value]) => value.split(" < ")[0] === "AXButton|Personal|");
    assert.ok(nameRun >= 0, "the leading profile name has an accessibility frame");
    const nameX = (out.labels.ax[nameRun][0] + out.labels.ax[nameRun + 1][0]) / 2;
    assert.ok(nameX >= 86 && nameX < 230, "the profile name is beside the traffic lights");
    const move = (x, y) => act("w1", `mouse:moved:${x},${y}`);
    const rest = () => move(600, 400);
    const dockedLooks = [
      ["rest", rest, rest],
      ["hoverDownloads", () => move(W - 25, 21), rest],
      ["hoverName", () => move(nameX, 21), rest],
      ["pressDownloads", () => act("w1", `mouse:down:${W - 25},21`), async () => {
        await act("w1", `mouse:up:${W - 25},21`);
        await sleep(300);
        await closeDownloads();
      }],
      ["downloadsOpen", () => drive("setDownloadsOpen", "w1", true), () => drive("setDownloadsOpen", "w1", false)],
      ["glow", () => strip("glowOver", "", 1), () => strip("glowOver")],
    ];

    for (const [look, setup, undo] of dockedLooks) {
      const shot = join(scratch, `${label}-docked-${look}.png`);
      await setup();
      await sleep(500);
      out.dockedShots[look] = await capture(app, shot);

      if (look !== "pressDownloads") await nativeCapture(app, out.dockedShots[look]);
      await undo();
      await sleep(600);
    }

    out.glowMotion = {};
    for (const [name, hold] of [["full", 400], ["cut", 60]]) {
      await strip("traceGlow");
      await sleep(50);
      await strip("glowOver", "", 1);
      await sleep(hold);
      await strip("glowOver");
      await sleep(400);
      out.glowMotion[name] = (await strip("glow")).map(([t, x]) => [t * 1000, x]);

      {
        const state = await untilSnapshot(app, "native drop glow trace", (w) => ({
          "w?.topStrip?.glowTrace?.length > 3": () => w?.topStrip?.glowTrace?.length > 3
        }), 8000, { stripTrace: "glow", fields: ["windows.topStrip"] });
        assert.deepEqual(nativeWindow(state).topStrip.glowTrace.map(([t, x]) => [t * 1000, x]), out.glowMotion[name].slice(-128));
      }
    }
    out.dockedDownloadsAt = await downloadsAt(W - 25, 21);

    assert.deepEqual(downloadEdges(await pointSamples(app, downloadsPoints)), out.dockedDownloadsAt);
    await drive("setDownloadsOpen", "w1", false);
    await sleep(600);
    {
      out.hiddenTop = { points: [] };
      await drive("toggleSidebar", "w1");
    await sleep(800);
      for (const [x, y] of [[600, 2], [600, 24], [W - 31, 27]]) {
        const point = { x, y, hit: await act("w1", `hit:${x},${y}`) };
        const beforeDrag = await untilSnapshot(app, "hidden top hit before drag", (w) => ({
          "w?.topStrip?.peek?.live === false": () => w?.topStrip?.peek?.live === false,
          "w.stripPoints.some((p) => p.x === x && p.y === y && p.hit === point.hit)": () => w.stripPoints.some((p) => p.x === x && p.y === y && p.hit === point.hit)
        }), 8000, { stripPoints: [[x, y]], fields: [...STRIP_FIELDS, "root.fileDropSequence"] });
        assert.doesNotMatch(point.hit, /StripPeek|SolaraHostedView|FileDropView|SwipeArea/, `the click at ${x},${y} reaches ${point.hit}`);
        point.drag = await file("w1", "move", x, y, { urls: ["https://dropped.example/"] });
        const destination = /^(\S+) ([0-9]+)$/.exec(point.drag);
        assert.ok(destination, `drag move result: ${point.drag}`);
        assert.doesNotMatch(point.drag, /FileDropView/, `the drop at ${x},${y} goes to ${point.drag}`);
        const target = nativeWindow(await app.snapshot({ windowId: "w1", dropTargets: [{ x, y, type: "public.url" }] })).dropTargets[0];
        assert.ok(Object.hasOwn(target, "view") && Array.isArray(target.chain), `drop target result: ${JSON.stringify(target)}`);
        const duringDrag = await untilSnapshot(app, "hidden top drop during move", (w, state) => ({
          "w?.topStrip?.peek?.live === false": () => w?.topStrip?.peek?.live === false,
          "state.fileDropSequence === beforeDrag.fileDropSequence + 1": () => state.fileDropSequence === beforeDrag.fileDropSequence + 1,
          "state.fileDropResults.some((r) => r.sequence === beforeDrag.fileDropSequence + 1 && r.windowId === \"w1\" && r.phase === \"move\" && r.result === point.drag)": () => state.fileDropResults.some((r) =>
            r.sequence === beforeDrag.fileDropSequence + 1 && r.windowId === "w1" && r.phase === "move" && r.result === point.drag),
          "w.dropTargets.length === 1": () => w.dropTargets.length === 1
        }),
          8000, { dropTargets: [{ x, y, type: "public.url" }], tabDrag: true, fileDropAfter: beforeDrag.fileDropSequence,
            fields: [...STRIP_FIELDS, "root.fileDropSequence", "root.fileDropResults"] });
        assert.deepEqual(nativeWindow(duringDrag).dropTargets, [{ x, y, type: "public.url", view: target.view, chain: target.chain }]);
        await file("w1", "cancel", x, y);
        const before = await untilSnapshot(app, "before hidden top swipe", () => ({}));
        point.swipe = (await swipe(x, y)).where;
        await sleep(500);
        point.profile = (await windowState()).profileId;
        point.live = await live();

        await untilSnapshot(app, "hidden top swipe and peek visibility", (w, state) => ({
          "state.swipeSimulation.count === before.swipeSimulation.count + 1": () => state.swipeSimulation.count === before.swipeSimulation.count + 1,
          "w?.profileId === point.profile": () => w?.profileId === point.profile,
          "state.swipeSimulation.where?.hit === point.swipe.hit": () => state.swipeSimulation.where?.hit === point.swipe.hit,
          "state.swipeSimulation.where?.target === point.swipe.target": () => state.swipeSimulation.where?.target === point.swipe.target,
          "w?.topStrip?.peek?.live === point.live": () => w?.topStrip?.peek?.live === point.live
        }));
        assert.doesNotMatch(String(point.swipe?.hit), /StripPeek|SolaraHostedView|FileDropView|SwipeArea/, `the swipe at ${x},${y} hits ${point.swipe?.hit}`);
        assert.equal(point.profile, "default", `the swipe at ${x},${y} paged the strip's profiles`);
        assert.equal(point.live, false, "the peek stayed hidden");
        out.hiddenTop.points.push(point);
        await drive("switchProfile", "w1", "default");
    await sleep(300);
      }
      await drive("toggleSidebar", "w1");
    await sleep(600);

      out.peekHover = {};
      await toggle();
      await show(500);
      out.peekHover.shown = await live();

      await untilSnapshot(app, "native peek shown", (w) => ({
        "w?.topStrip?.peek?.live === out.peekHover.shown": () => w?.topStrip?.peek?.live === out.peekHover.shown
      }));
      await move(300, 24);
      await sleep(150);
      await move(520, 30);
      await sleep(500);
      Object.assign(out.peekHover, { overStrip: await live(), hit: await act("w1", "hit:520,30") });

      await untilSnapshot(app, "native peek stays under hover", (w) => ({
        "w?.topStrip?.peek?.live === out.peekHover.overStrip": () => w?.topStrip?.peek?.live === out.peekHover.overStrip,
        "w.stripPoints.some((p) => p.x === 520 && p.y === 30 && p.hit === out.peekHover.hit)": () => w.stripPoints.some((p) => p.x === 520 && p.y === 30 && p.hit === out.peekHover.hit)
      }), 8000, { stripPoints: [[520, 30]] });
      await move(520, 160);
      await sleep(600);
      Object.assign(out.peekHover, { away: await live(), afterHide: await monitors() });

      await untilSnapshot(app, "native peek hidden after hover", (w) => ({
        "w?.topStrip?.peek?.live === out.peekHover.away": () => w?.topStrip?.peek?.live === out.peekHover.away,
        "w.topStrip.peekMonitors === out.peekHover.afterHide": () => w.topStrip.peekMonitors === out.peekHover.afterHide
      }));
      await show(500);
      out.peekHover.whileOut = await monitors();
      await untilSnapshot(app, "native peek monitors while out", (w) => ({
        "w?.topStrip?.peek?.live === true": () => w?.topStrip?.peek?.live === true,
        "w.topStrip.peekMonitors === out.peekHover.whileOut": () => w.topStrip.peekMonitors === out.peekHover.whileOut
      }));
      await toggle(700);
      out.peekHover.afterStripBack = await monitors();
      const stripRestored = await untilSnapshot(app, "native peek monitors after strip restore", (w) => ({
        "w?.topStrip?.peekMonitors === out.peekHover.afterStripBack": () => w?.topStrip?.peekMonitors === out.peekHover.afterStripBack
      }));
      const w2 = await drive("createWindow", { frame: [200, 160, Math.min(1200, W), Math.min(700, H)] });
      out.peekHover.w2 = w2;
      await sleep(2500);
      await toggle(600, w2);
      await show(500, w2);
      out.peekHover.secondOut = await monitors();

      await untilSnapshot(app, "native second window peek monitors", (_, state) => ({
        "state.windows.some((w) => w.id === out.peekHover.w2 && w.topStrip?.peek?.live === true && w.topStrip.peekMonitors === out.peekHover.secondOut)": () => state.windows.some((w) => w.id === out.peekHover.w2 && w.topStrip?.peek?.live === true &&
        w.topStrip.peekMonitors === out.peekHover.secondOut)
      }), 8000, { windowId: out.peekHover.w2 });
      await drive("closeWindow", w2);
      await sleep(1500);
      out.peekHover.afterClose = await monitors();
      const final = await untilSnapshot(app, "native peek monitors after second window closes", (w, state) => ({
        "w?.topStrip?.peekMonitors === out.peekHover.afterClose": () => w?.topStrip?.peekMonitors === out.peekHover.afterClose,
        "!state.windows.some((w) => w.id === out.peekHover.w2)": () => !state.windows.some((w) => w.id === out.peekHover.w2)
      }), 8000, { windowId: undefined });
      assert.equal(nativeWindow(stripRestored).topStrip.peekMonitors, out.peekHover.afterStripBack, "native peek monitors after strip restore");
      assert.equal(nativeWindow(final).topStrip.peekMonitors, out.peekHover.afterClose, "native peek monitors after second window closes");
      await rest();
    }
    const t2 = out.spans.filter(([, , k]) => k !== "SolaraUI.StripNewTabButton").at(-1);
    await act("w1", `click:${t2[0] + 70},21`);
    await sleep(400);
    out.clicked = (await model()).windows.w1.activeTabIds.default;
    await untilSnapshot(app, "clicked native tab", (w) => ({
      "w?.selectedTabId === out.clicked": () => w?.selectedTabId === out.clicked
    }));
    const open = (await strip()).groupSizes.g1;
    await strip("traceGroup", "g1");
    await drive("updateGroup", "g1", { collapsed: true });
    await sleep(800);
    out.motion = { open, samples: await strip("group") };

    {
      const state = await untilSnapshot(app, "native group trace", (w) => ({
        "w?.topStrip?.groupTrace?.length > 3": () => w?.topStrip?.groupTrace?.length > 3
      }), 8000, { stripTrace: "group", fields: ["windows.topStrip"] });
      const trace = nativeWindow(state).topStrip.groupTrace;
      const captured = trace.filter(([t]) => t <= out.motion.samples.at(-1)[0]);
      assert.deepEqual(captured, out.motion.samples, "the native trace holds every JS collapse sample, from the first to the last read");
    }
    await drive("updateGroup", "g1", { collapsed: false });
    await untilSnapshot(app, "native restored group width", (w) => ({
      "Number.isFinite(out.motion.open)": () => Number.isFinite(out.motion.open),
      "w?.topStrip?.groupSizes.g1 === out.motion.open": () => w?.topStrip?.groupSizes.g1 === out.motion.open
    }));

    const tabRun = out.labels.ax.findIndex(([, value]) => value.startsWith("AXRadioButton|t1.example|"));
    const groupEndRun = out.labels.ax.findIndex(([, value]) => value.startsWith("AXButton|Close Group|"));
    assert.ok(tabRun >= 0 && groupEndRun >= 0, "the drag source and group end have accessibility frames");
    const dragStart = (out.labels.ax[tabRun][0] + out.labels.ax[tabRun + 1][0]) / 2;
    const dragEnd = out.labels.ax[groupEndRun + 1][0] + 15;
    await strip("traceSlot", "g1a,g1b");
    await postDrag("w1", [dragStart, dragStart + 10, dragEnd, ...Array(4).fill(dragEnd)].map(x => x + ",21").join(";"));
    await sleep(150 + 74 * 16 + 700);
    const tabIds = (await windowState()).tabIds;
    out.room = { moved: tabIds.indexOf("t1") > tabIds.indexOf("g1b"), tabIds, samples: await strip("slot") };

    const dragged = await untilSnapshot(app, "dragged native order", (w) => ({
      "w.tabIds.includes(\"t1\")": () => w.tabIds.includes("t1"),
      "w.tabIds.includes(\"g1b\")": () => w.tabIds.includes("g1b"),
      "(w.tabIds.indexOf(\"t1\") > w.tabIds.indexOf(\"g1b\")) === out.room.moved": () => (w.tabIds.indexOf("t1") > w.tabIds.indexOf("g1b")) === out.room.moved
    }));
    assert.deepEqual(nativeWindow(dragged).tabIds, out.room.tabIds);
    {
      const state = await untilSnapshot(app, "native slot trace", (w) => ({
        "w?.topStrip?.slotTrace?.length > 3": () => w?.topStrip?.slotTrace?.length > 3
      }), 8000, { stripTrace: "slot", fields: ["windows.topStrip"] });
      assert.deepEqual(nativeWindow(state).topStrip.slotTrace, out.room.samples.slice(-128));
    }
    await drive("placeTabs", ["t1"], { pinned: false, beforeId: "g1a" });
    await sleep(500);
    const haptics = await untilSnapshot(app, "final native haptics", () => ({}), 8000, { fields: ["root.haptics"] });
    assert.equal(haptics.haptics.performed, 0, "hidden drag and swipe paths performed no haptic");
    return { ...out, act, drive, strip, app };
  } catch (e) {
    await app.quit();
    throw e;
  }
}

async function trailingControls() {
  const layout = "1";

  const app = await launch(appPath, {
    probe: true,
    data: join(scratch, "trailing", "data"),
    session: session(sidebarSession({
      settings: { tabLayout: "top" },
      profiles: ["Personal", "Work"],
      windows: [{ id: "w1", profileId: "work", frame: [80, 80, 1000, 800] }],
      tabs: ["default", "work"].flatMap((profileId) => Array.from({ length: 24 }, (_, i) => ({
        id: `${profileId}-${i}`, profileId, url: "about:blank", title: `Tab ${i + 1}`,
      }))),
    })),
    env: { SOLARA_NATIVE_TOP_STRIP: "1", SOLARA_NATIVE_WINDOW_LAYOUT: layout },
  });
  const { strip } = stripTools(app);
  const drive = (...args) => command(app, ...args);
  const evidence = [];
  const matrices = [];
  let visibleFrame;
  let height;
  const widthsFor = (requested, context) => {
    const matrix = { context, ...screenMatrix(visibleFrame, requested) };
    matrices.push(matrix);
    rep.log({ screenMatrix: matrix });
    for (const width of matrix.skipped) rep.record(`${context}: ${width} pt width`, { skip: `screen visibleFrame supports at most ${matrix.maximum} pt` });
    return matrix.widths;
  };
  const resize = async width => assert.equal(await strip("resize", "", width, height), true);
  const maxX = (rect) => rect[0] + rect[2];
  const maxY = (rect) => rect[1] + rect[3];
  const contains = (outer, inner) => inner[0] >= outer[0] - 0.5 && inner[1] >= outer[1] - 0.5 && maxX(inner) <= maxX(outer) + 0.5 && maxY(inner) <= maxY(outer) + 0.5;
  const frame = (rect, allowEmpty = false) => Array.isArray(rect) && rect.length === 4 && rect.every(Number.isFinite) && rect[2] >= (allowEmpty ? 0 : 0.01) && rect[3] > 0;
  const read = async (title, width, fullscreen) => {
    const deadline = Date.now() + 8000;
    const what = `strip controls title=${JSON.stringify(title)} width=${width} height=${height} fullscreen=${fullscreen}`;
    let last;
    let previous;
    let failed = ["snapshot received"];
    while (deadline - Date.now() >= 1000) {
      assert.ok(app.alive, `${what}: the owned instance exited`);
      let shell;
      try {
        last = await app.snapshot({ windowId: "w1", topStrip: true, fields: ["windows.profileId", "windows.topStrip", "windows.shell"] }, { timeout: 1000 });
      } catch (error) { failWait(what, [`snapshot request succeeded (${error.message})`], last); }
      try {
        shell = await shellOf(app);
      } catch (error) { failWait(what, [`window presentation request succeeded (${error.message})`], last); }
      const window = nativeWindow(last);
      last.presentation = shell?.layout;
      const controls = window?.topStrip?.controls;
      failed = failedConditions({
        "snapshot consistent": () => last.consistent,
        [`profile title equals ${JSON.stringify(title)}`]: () => controls?.title === title,
        [`strip container width equals ${width}`]: () => Math.abs(controls?.container?.[2] - width) <= 0.5,
        [`window content height equals ${height}`]: () => Math.abs(window?.shell?.contract?.bounds?.[3] - height) <= 0.5,
        [`window fullscreen equals ${fullscreen}`]: () => shell?.layout?.windowFullscreen === fullscreen,
        "window is not transitioning": () => shell?.layout?.windowTransitioning === false,
        ...Object.fromEntries(["container", "host", "downloads", "strip"].map((key) => [`${key} has a finite nonempty frame`, () => frame(controls?.[key])])),
        "profile slot has a finite frame": () => frame(controls?.profileSlot, true),
        "strip contains a tab": () => window?.topStrip?.items?.items?.some((item) => item.kind === "tab"),
      });
      const current = [controls, window?.topStrip?.items];
      if (!failed.length && isDeepStrictEqual(current, previous)) return window;
      if (!failed.length) failed = ["controls and tab frames are unchanged across consecutive snapshots"];
      previous = failed.length === 1 && failed[0] === "controls and tab frames are unchanged across consecutive snapshots" ? current : undefined;
      await sleep(50);
    }
    failWait(what, failed, last);
  };
  const check = async (title, width, fullscreen) => {
    const window = await read(title, width, fullscreen);
    const controls = window.topStrip.controls;
    const tabs = window.topStrip.items.items.filter((item) => item.kind === "tab");
    const firstTab = tabs.reduce((first, item) => item.windowX < first.windowX ? item : first);
    const leading = fullscreen ? 8 : 86;
    evidence.push({ title, width, fullscreen, controls, firstTab, chip: window.topStrip.items.chip });
    rep.log(evidence.at(-1));
    assert.equal(window.shell.contract.nativeLayout, layout === "1", "the requested window layout owns the strip");
    for (const key of ["container", "host", "downloads", "strip"]) {
      assert.ok(frame(controls[key]), `${key} has an actual native frame: ${JSON.stringify(controls)}`);
    }
    assert.ok(contains(controls.host, controls.downloads), `downloads stays inside its host: ${JSON.stringify(controls)}`);
    assert.ok(contains(controls.container, controls.downloads), `downloads stays inside the window: ${JSON.stringify(controls)}`);
    assert.ok(Math.abs(maxX(controls.downloads) - (maxX(controls.container) - 8)) <= 0.5, `downloads stays anchored at the 8 pt right inset: ${JSON.stringify(controls)}`);
    assert.ok(maxX(controls.strip) <= controls.downloads[0] + 0.5, `the tab viewport leaves room for trailing tools: ${JSON.stringify(controls)}`);
    assert.ok(Math.abs(controls.profileSlot[0] - leading) <= 0.5, `the profile slot starts at the leading inset: ${JSON.stringify(controls)}`);
    if (title) {
      assert.ok(frame(controls.profile), `the visible name has an actual frame: ${JSON.stringify(controls)}`);
      assert.ok(contains(controls.host, controls.profile) && contains(controls.container, controls.profile), `the name stays inside the strip: ${JSON.stringify(controls)}`);
      assert.ok(Math.abs(controls.profile[0] - leading) <= 0.5, `the name follows the lights or full-screen leading inset: ${JSON.stringify(controls)}`);
      if (fullscreen) {
        assert.ok(controls.profileSlot[2] >= 84 - 0.5, `a full-screen name reserves the 76 pt island plus 8 pt gap: ${JSON.stringify(controls)}`);
      } else {
        assert.ok(Math.abs(controls.profileSlot[2] - controls.profile[2] - 8) <= 0.5, `a windowed name reserves its measured width plus 8 pt: ${JSON.stringify(controls)}`);
      }
      assert.ok(maxX(controls.profile) <= firstTab.windowX + 0.5, `the name is left of the first tab: ${JSON.stringify({ controls, firstTab })}`);
      assert.ok(maxX(controls.profileSlot) <= firstTab.windowX + 0.5, `the first tab stays beyond the profile reservation: ${JSON.stringify({ controls, firstTab })}`);
      if (!fullscreen) {
        assert.equal(controls.trafficLights.length, 3, "the windowed row reports all traffic lights");
        assert.ok(controls.trafficLights.every((light) => frame(light) && maxX(light) <= controls.profile[0] + 0.5), `the name is right of every traffic light: ${JSON.stringify(controls)}`);
      }
      if (title.length > 30) {
        assert.ok(controls.profile[2] <= 140 + 0.5, "the long profile name truncates to its available room");
        if (!fullscreen && width === 360) assert.ok(Math.abs(controls.profile[2] - 86) <= 0.5, "the name yields room for a minimum-width tab in a narrow window");
        if (fullscreen && width === 280) assert.ok(Math.abs(controls.profile[2] - 84) <= 0.5, "the full-screen name yields room for a minimum-width tab");
      }
    } else {
      assert.equal(controls.profile, null, "there is no profile control for a hidden name");
      assert.equal(controls.profileSlot[2], 0, "a hidden name reserves no island slot");
      assert.ok(Math.abs(firstTab.windowX - leading) <= 0.5, `the first tab starts at the original leading edge: ${JSON.stringify({ controls, firstTab })}`);
    }
    assert.ok(tabs.every((item) => item.width >= 96 - 0.5), "profile names never shrink tabs below their 96 pt minimum");
    assert.equal(window.topStrip.keys.filter((key) => key.startsWith("tab:")).length, 24, "the strip retains all overflowing tabs");
  };
  try {
    visibleFrame = await strip("screen");
    height = screenMatrix(visibleFrame, [1000]).height;
    const initialWidth = Math.min(1000, Math.floor(visibleFrame[2]));
    await resize(initialWidth);
    await check("Work", initialWidth, false);
    let profileWidth;
    const inventory = await closeDriver(app, "inventory");
    const number = inventory.windows.find((window) => window.id === "w1")?.number;
    assert.ok(Number.isInteger(number), "the owned strip window has a native window number");
    const fullscreen = on => closeDriver(app, "event", { number, event: "fakeFullScreen:" + Number(on) + ":0" });
    for (const entered of [false, true, false]) {
      await fullscreen(entered);
      for (const width of widthsFor([800, 1000, 1600, 2000], `Work fullscreen=${entered}`)) {
        profileWidth = width;
        await resize(width);
        await check("Work", width, entered);
      }
    }
    await drive("switchProfile", "w1", "default");
    await check("Personal", profileWidth, false);
    await drive("switchProfile", "w1", "work");
    await check("Work", profileWidth, false);
    const title = "Work projects and research across all teams with a deliberately long profile name";
    await drive("updateProfile", "work", { name: title });
    for (const entered of [false, true]) {
      await fullscreen(entered);
      for (const width of widthsFor([entered ? 280 : 360, 800, 1600], `long name fullscreen=${entered}`)) {
        await resize(width);
        await check(title, width, entered);
      }
    }
    await drive("updateProfile", "work", { name: "W" });
    for (const entered of [false, true]) {
      await fullscreen(entered);
      for (const width of widthsFor([800], `one-letter name fullscreen=${entered}`)) {
        await resize(width);
        await check("W", width, entered);
      }
    }
    await drive("deleteProfile", "default");
    await drive("updateProfile", "work", { name: "" });
    for (const entered of [false, true]) {
      await fullscreen(entered);
      for (const width of widthsFor([800, 1600], `hidden name fullscreen=${entered}`)) {
        await resize(width);
        await check("", width, entered);
      }
    }
    return { layout, samples: evidence.length, matrices };
  } finally {
    writeFileSync(join(scratch, "trailing-controls.json"), JSON.stringify(evidence, null, 2));
    writeFileSync(join(scratch, "trailing-screen-matrix.json"), JSON.stringify({ visibleFrame, height, matrices }, null, 2));
    await app.quit();
  }
}

async function dockMotion() {
  const layout = "1";

  const app = await launch(appPath, {
    probe: true,
    data: join(scratch, "dock", "data"),
    session: session(sidebarSession({
      settings: { tabLayout: "top", appearance: "light" },
      windows: [{ id: "w1", frame: [80, 80, 1000, 800] }],
      tabs: [{ id: "t1", url: "about:blank", title: "Dock trace" }],
    })),
    env: { SOLARA_NATIVE_WINDOW_LAYOUT: layout },
  });
  const evidence = { layout, legs: {} };
  const { strip } = stripTools(app);
  try {
    await sleep(2000);
    assert.equal((await shellOf(app)).nativeLayout, true);
    let fps;
    for (const leg of ["hide", "show", "reversal"]) {
      await strip("traceDock");
      if (leg === "reversal") await stripTools(app).request("reverseDock", { fps });
      else await command(app, "toggleSidebar", "w1");
      await sleep(800);
      const rows = await strip("dock");
      if (!fps) {
        const intervals = rows.slice(1).flatMap(([t], i) => rows[i][9] === 1 ? [t - rows[i][0]] : []);
        const median = intervals.toSorted((a, b) => a - b)[Math.floor(intervals.length / 2)];
        fps = [30, 60, 120].reduce((a, b) => Math.abs(median - 1000 / a) < Math.abs(median - 1000 / b) ? a : b);
        assert.ok(Math.abs(median - 1000 / fps) < 1000 / fps * 0.15, `unsupported display cadence ${median}`);
        Object.assign(evidence, { fps, intervals });
      }

      evidence.legs[leg] = rows;
      {
        const snapshot = await app.snapshot({ windowId: "w1", topStrip: true, stripTrace: "dock", fields: ["windows.topStrip"] }, { timeout: 2000 });
        assert.deepEqual(nativeWindow(snapshot).topStrip.dockTrace, rows, "snapshot returns the entire bounded dock trace");
      }
      rep.log({ leg, layout, ...assertDockTrace(rows, { fps, native: true, reversal: leg === "reversal" }) });
      const endpoint = await shellOf(app);
      evidence.legs[`${leg}Endpoint`] = endpoint;
      const shown = leg !== "hide";
      assert.equal(endpoint.card[1], shown ? 42 : 6, "shell card reaches the exact endpoint");
      assert.ok(endpoint.topStrip[1] === (shown ? 0 : -42), "shell strip reaches the exact endpoint");
      assert.equal(endpoint.trafficLights.length, 3, "all window buttons have actual frames");
      for (const { rect } of endpoint.trafficLights) {
        const [, y, , h] = rect;
        assert.equal(y + h / 2, shown ? 20.75 : -21.25, "actual window-button centre reaches the exact endpoint");

      }
    }
  } finally {
    writeFileSync(join(scratch, "dock-motion.json"), JSON.stringify(evidence, null, 2));
    await app.quit();
  }
}

if (only === "dock") {
  await rep.check("native dock slide, row geometry, endpoints and peek admission", dockMotion);

  if (!keep && rep.disposable) rmSync(join(scratch, "dock"), { recursive: true, force: true });
  rep.say(`dock-motion evidence: ${scratch}`);
  process.exit(rep.summary() ? 0 : 1);
}

if (only === "trailing") {
  await rep.check("horizontal tabs place the profile before tabs, reserve its island width only when shown, and keep trailing tools inside", trailingControls);
  if (!keep && rep.disposable) rmSync(join(scratch, "trailing"), { recursive: true, force: true });
  rep.say(`trailing-control evidence: ${scratch}`);
  process.exit(rep.summary() ? 0 : 1);
}

let reference = null;
let native = null;
try {
  if (only !== "native") {
    reference = await measure("reference");
    if (reference) {
      rep.log(`reference spans ${JSON.stringify(reference.spans)}`);
      await reference.app.quit();
    }
  }
  if (only !== "reference") {
    native = await measure("native");
    if (native) {
      rep.log(`native spans ${JSON.stringify(native.spans)}`);
      rep.log(`native items ${JSON.stringify(native.items)}`);
    }
  }
  if (native) {
    await rep.check("native strip entries are the store's", async () => {
      assert.deepEqual(native.keys.slice(0, 4), ["pinned:p1", "pinned:p2", "tab:t1:", "group:g1:0"]);
      assert.ok(native.keys.includes("folder:g3c:fa,fb:g3"), native.keys.join(" "));
      assert.ok(native.keys.includes("split:s1:s1a,s1b:"), native.keys.join(" "));
    });
    await rep.check("a click on a tab selects it", async () => assert.equal(native.clicked, "t2"));
    await rep.check("a click on a group's chip collapses it", async () => {
      const g1 = native.items.items.find((i) => i.kind === "groupChip" && i.id === "g1");
      await native.act("w1", `click:${g1.windowX + g1.width / 2},21`);
      await sleep(500);
      assert.equal((await workspace(native.app)).groups.g1.collapsed, true);

      await untilSnapshot(native.app, "collapsed native group", (w) => ({
        "w?.topStrip?.groups.some((g) => g.id === \"g1\" && g.collapsed)": () => w?.topStrip?.groups.some((g) => g.id === "g1" && g.collapsed)
      }));
      await native.drive("updateGroup", "g1", { collapsed: false });
    });
    await rep.check("hovering moves nothing", async () => {
      await untilSnapshot(native.app, "native expanded group before hover", (w) => ({
        "Number.isFinite(native.motion.open)": () => Number.isFinite(native.motion.open),
        "w?.topStrip?.groups.some((g) => g.id === \"g1\" && g.collapsed === false)": () => w?.topStrip?.groups.some((g) => g.id === "g1" && g.collapsed === false),
        "w.topStrip.groupSizes.g1 === native.motion.open": () => w.topStrip.groupSizes.g1 === native.motion.open
      }));
      const result = JSON.parse(await native.strip("hoverShifts"));
      assert.ok(result.hovered.length > 5, `hovered ${result.hovered.length}`);
      assert.deepEqual(result.shifts, []);
      const state = await untilSnapshot(native.app, "native hover targets", (w) => ({
        "w?.hoverLayout?.targets.length > 5": () => w?.hoverLayout?.targets.length > 5
      }), 8000, { hoverArea: "topStrip" });
      const baseline = nativeWindow(state).hoverLayout;
      assert.equal(baseline.targets.length, result.hovered.length);
      for (const target of baseline.targets) {
        assert.equal((await native.app.probe("input.hover", { windowId: "w1", area: "topStrip", target, on: true })).delivered, true);
        const during = await untilSnapshot(native.app, "hovered native frames", (w) => ({
          "!!w?.hoverLayout": () => !!w?.hoverLayout
        }), 8000, { hoverArea: "topStrip" });
        assert.deepEqual(nativeWindow(during).hoverLayout.frames, baseline.frames);
        assert.equal((await native.app.probe("input.hover", { windowId: "w1", area: "topStrip", target, on: false })).delivered, true);
      }
    });
  }
  if (reference && native) {
    assert.deepEqual([native.width, native.height], [reference.width, reference.height], "reference and native strip comparisons use identical screen-fitting viewports");
    await rep.check("every item spans where reference's does, within 0.5 pt", async () => {
      const show = (s) => s.map(([a, b, k]) => `${a}-${b} ${k}`).join("\n");
      const pressables = native.spans.filter(([, , k]) => k === "groupClose" || k === "SolaraUI.StripNewTabButton");
      assert.equal(pressables.length, 3, show(native.spans));
      const joined = (spans) => spans.reduce((out, s) => (out.length && s[0] - out.at(-1)[1] <= 1 ? (out.at(-1)[1] = s[1], out) : [...out, [...s]]), []);
      const ours = joined(native.spans.filter((s) => !pressables.includes(s)));
      const theirs = joined(reference.spans.filter(([, , k]) => k !== "groupClose" && k !== "SolaraUI.StripNewTabButton"));
      assert.equal(ours.length, theirs.length, `runs:\nrn\n${show(theirs)}\nnative\n${show(ours)}`);
      const off = ours.flatMap((s, i) => (Math.abs(s[0] - theirs[i][0]) > 0.5 || Math.abs(s[1] - theirs[i][1]) > 0.5 ? [`#${i} reference ${theirs[i]} native ${s}`] : []));
      assert.deepEqual(off, []);
    });
    await rep.check("a click on a tab selects it on reference too", async () => assert.equal(reference.clicked, "t2"));
    await rep.check("the peek's downloads button opens the list and holds the peek out until it closes, as on reference", async () => {
      rep.log(`peek held reference ${JSON.stringify(reference.peekHeld)} native ${JSON.stringify(native.peekHeld)}`);
      assert.match(native.peekHeld.hit, /^SolaraUI\.StripIconButton < SolaraUI\.StripControlsView/, `the native button is under the pointer: ${native.peekHeld.hit}`);
      assert.equal(native.peekHeld.panel, false, "the click presses only the native button, not the address field under it");
      for (const [name, seen] of [["reference", reference.peekHeld], ["native", native.peekHeld]]) {
        assert.equal(seen.open, true, `${name}: the click opened the downloads list`);
        assert.equal(seen.heldLive, true, `${name}: the open list holds the peek out`);
        assert.equal(seen.afterClose, false, `${name}: closing the list lets the peek go`);
      }
    });
    await rep.check("a press on a tab or the downloads button in the peek presses only that, on reference as on native, and the address field still takes its own press", async () => {
      for (const [name, seen] of [["reference", reference.peekPress], ["native", native.peekPress]]) {
        rep.log(`peek press ${name} ${JSON.stringify(seen)}`);
        const [tab, downloads] = seen.presses;
        assert.equal(tab.active, "g1a", `${name}: the press selected the tab (${tab.hit})`);
        assert.equal(downloads.downloads, true, `${name}: the press opened the downloads list (${downloads.hit})`);
        for (const at of seen.presses) assert.equal(at.panel, false, `${name}: the ${at.what} press also pressed the address field under the peek (${at.hit})`);
        assert.match(seen.fieldHit, /ToolbarUrlFieldView/, `${name}: the field is under the pointer with the peek hidden`);
        assert.equal(seen.field, true, `${name}: a press on the address field with the peek hidden opens the command panel`);
      }
    });
    await rep.check("a two-finger swipe on the peek's strip pages to the next profile, as on reference", async () => {
      rep.log(`peek swipe reference ${JSON.stringify(reference.peekSwipe)} native ${JSON.stringify(native.peekSwipe)}`);
      for (const [name, seen] of [["reference", reference.peekSwipe], ["native", native.peekSwipe]]) {
        assert.equal(seen.profile, "work", `${name}: the swipe paged to the next profile (${JSON.stringify(seen.where)})`);
        assert.equal(seen.live, true, `${name}: the peek stayed out`);
      }
    });
    await rep.check("a link dropped on the peek opens where reference's peek puts it", async () => {
      rep.log(`peek file reference ${JSON.stringify(reference.peekFile)} native ${JSON.stringify(native.peekFile)}`);
      assert.match(native.peekFile.over, /(?:FileDropView|NativeLayoutStripDropView) 1$/, `the drag is over the peek's drop area: ${native.peekFile.over}`);
      assert.match(native.peekFile.drop, /(?:FileDropView|NativeLayoutStripDropView) performed$/, "the peek's drop area accepted the link");
      assert.notEqual(reference.peekFile.after, "none", "reference opened the link");
      assert.equal(native.peekFile.after, reference.peekFile.after, "the link lands after the same tab");
      assert.notEqual(reference.peekFile.after, "t2", "reference puts it at the pointer, not at the end");
    });
    await rep.check("the downloads list opens from the peek's button where reference's does", async () => {
      const shown = (edges) => edges.filter((e) => !/^\d+,(60|64) /.test(e)).join("\n");
      assert.ok(reference.downloadsAt.length > 2, `reference's list shows: ${shown(reference.downloadsAt)}`);
      assert.equal(shown(native.downloadsAt), shown(reference.downloadsAt));
    });
    for (const value of [0.25, 0.5, 0.75]) {
      if (!reference.peekFrames?.[value] || !native.peekFrames?.[value]) continue;
      rep.log(`peek at ${value} pixel diff ${JSON.stringify(stripDiff(readPng(reference.peekFrames[value]), readPng(native.peekFrames[value]), 0, 80))}`);
      await rep.check(`the peek's pixels match at ${value * 100}%, shadow included`, async () => {
        const diff = stripDiff(readPng(reference.peekFrames[value]), readPng(native.peekFrames[value]), 0, 80);
        assert.ok(diff.share < 0.01, JSON.stringify(diff));
      });
    }
    await rep.check("every tooltip along the strip reads and spans as reference's", async () => {
      const show = (runs) => runs.map(([x, t]) => `${x} ${JSON.stringify(t)}`).join("\n");
      assert.ok(reference.labels.tips.filter(([, t]) => t).length > 15, `reference shows tooltips:\n${show(reference.labels.tips)}`);
      assert.deepEqual(native.labels.tips.map(([, t]) => t), reference.labels.tips.map(([, t]) => t), `the same tooltips in order:\nrn\n${show(reference.labels.tips)}\nnative\n${show(native.labels.tips)}`);
      const off = native.labels.tips.flatMap(([x, t], i) => (Math.abs(x - reference.labels.tips[i][0]) <= 1 ? [] : [`${JSON.stringify(t)} from ${x}, reference's from ${reference.labels.tips[i][0]}`]));
      assert.deepEqual(off, []);
    });
    await rep.check("VoiceOver finds every strip item by its name, the selected tab as selected, and the controls", async () => {
      const labels = native.labels.ax.map(([x, value]) => [x, value.split(" < ")[0]]);
      rep.log(`native ax ${labels.map(([x, value]) => `${x} ${value}`).join(" | ")}`);
      const expected = [
        "AXButton|Personal|",
        "AXRadioButton|Tab p1|0",
        "AXRadioButton|t1.example|1",
        "AXButton|Work|",
        "AXRadioButton|g1a.example|0",
        "AXButton|Close Group|",
        "AXButton|2 Tabs|",
        "AXRadioButton|Tab s1a|0",
        "AXRadioButton|Tab s1b|0",
        "AXButton|Docs|",
        "AXButton|Unmute|",
        "AXRadioButton|t2.example|0",
        "AXButton|New Tab|",
        "AXButton|Downloads|",
      ];
      let after = -1;
      for (const value of expected) {
        const at = labels.findIndex(([x, label]) => x > after && label === value);
        assert.ok(at >= 0, `${value} appears in order after x=${after}`);
        after = labels[at][0];
      }
    });
    await rep.check("the docked strip's controls take the same clicks, swipes and drops as reference's", async () => {
      rep.log(`docked reference ${JSON.stringify(reference.docked)}`);
      rep.log(`docked native ${JSON.stringify(native.docked)}`);
      assert.match(native.docked.edges[0], / item$/, "the row starts on the profile indicator");
      assert.match(native.docked.downloadsHit, /^SolaraUI\.StripIconButton < SolaraUI\.StripControlsView/, `the native button is under the pointer: ${native.docked.downloadsHit}`);
      assert.deepEqual(native.docked.edges, ["86 item", "160 drag", "168 item", "202 drag", "204 item", "1499 drag", "1558 item", "1592 drag", "1597 item"], "where the row drags the window, and where it takes clicks: the gaps between the profile chip and tabs, and the space after +, drag the window as in Dia");
      assert.deepEqual(native.docked.edges.slice(-3), reference.docked.edges.slice(-3), "the trailing controls take clicks where reference's do");
      assert.equal(native.docked.swipedTo, reference.docked.swipedTo, "a swipe over the controls pages profiles as on reference");
      assert.notEqual(reference.docked.swipedTo, "default", "reference pages on a swipe over its controls");
      assert.equal(native.docked.dropped, reference.docked.dropped, "a link dropped over the controls lands where reference puts it");
    });
    for (const look of ["rest", "hoverDownloads", "hoverName", "pressDownloads", "downloadsOpen", "glow"]) {
      if (!reference.dockedShots?.[look] || !native.dockedShots?.[look]) continue;
      await rep.check(`the docked strip's ${look} pixels match reference's`, async () => {
        const a = readPng(reference.dockedShots[look]), b = readPng(native.dockedShots[look]);
        const right = stripDiff(crop(a, reference.width - 50, reference.width), crop(b, native.width - 50, native.width), 0, 42, 8);
        const leading = stripDiff(crop(a, 78, 230), crop(b, 78, 230), 0, 42, 8);
        const whole = stripDiff(a, b, 0, 42);
        rep.log(`docked ${look} leading ${JSON.stringify(leading)} trailing ${JSON.stringify(right)} strip ${JSON.stringify(whole)}`);
        assert.ok(leading.share < 0.005, `${(leading.share * 100).toFixed(2)}% of the leading profile pixels differ (worst ${leading.worst}, ${leading.hot})`);
        assert.ok(right.share < 0.005, `${(right.share * 100).toFixed(2)}% of the controls' pixels differ (worst ${right.worst}, ${right.hot})`);
        if (look !== "rest") {
          const rest = readPng(reference.dockedShots.rest);
          const from = look === "hoverName" ? 78 : reference.width - 50;
          const to = look === "hoverName" ? 230 : reference.width;
          const changed = look === "glow" ? stripDiff(rest, a, 0, 42) : stripDiff(crop(rest, from, to), crop(a, from, to), 0, 42, 8);
          assert.ok(changed.share > 0.002, `reference's ${look} looks like its rest state (${JSON.stringify(changed)}), so this compares nothing`);
        }
        assert.ok(whole.share < 0.01, `${(whole.share * 100).toFixed(2)}% of the strip's pixels differ (worst ${whole.worst}, ${whole.hot})`);
      });
    }
    await rep.check("the downloads list opens from the docked button where reference's does", async () => {
      const shown = (edges) => edges.filter((e) => !/^\d+,(60|64) /.test(e)).join("\n");
      assert.ok(reference.dockedDownloadsAt.length > 2, `reference's list shows: ${shown(reference.dockedDownloadsAt)}`);
      assert.equal(shown(native.dockedDownloadsAt), shown(reference.dockedDownloadsAt));
    });
    await rep.check("the drop glow fades on reference's 140 ms out-quad, frame for frame at 30 fps, and turns back mid-fade as reference's does", async () => {
      const quad = (p) => 1 - Math.pow(1 - Math.min(1, Math.max(0, p)), 2);
      const fit = (samples, model) => {
        let best = null;
        const moving = samples[samples.findIndex(([, x]) => x > 0)]?.[0] ?? samples[1][0];
        for (let start = moving - 160; start <= moving + 20; start += 0.25) {
          const error = Math.max(...samples.filter(([t]) => t >= moving).map(([t, x]) => Math.abs(x - model(t - start))));
          if (!best || error < best.error) best = { start, error };
        }
        return best;
      };
      const at = (samples, t) => {
        const i = samples.findIndex(([u]) => u >= t);
        if (i <= 0) return i === 0 ? samples[0][1] : samples.at(-1)[1];
        const [ta, xa] = samples[i - 1], [tb, xb] = samples[i];
        return xa + ((xb - xa) * (t - ta)) / (tb - ta);
      };
      const show = (samples) => JSON.stringify(samples.map(([t, x]) => [Math.round(t), Math.round(x * 1000) / 1000]));
      assert.ok(native.glowMotion.full && native.glowMotion.cut, "the native glow can be traced");
      for (const name of ["full", "cut"]) {
        rep.log(`reference glow ${name} ${show(reference.glowMotion[name])}`);
        rep.log(`native glow ${name} ${show(native.glowMotion[name])}`);
      }
      const rising = (samples) => samples.slice(0, samples.findIndex(([, x]) => x >= 0.9999) + 1);
      const falling = (samples) => samples.slice(samples.findLastIndex(([, x]) => x >= 0.9999));
      const theirs = reference.glowMotion.full, ours = native.glowMotion.full;
      for (const [phase, pick, model] of [["in", rising, (ms) => quad(ms / 140)], ["out", falling, (ms) => 1 - quad(ms / 140)]]) {
        const a = fit(pick(theirs), model), b = fit(pick(ours), model);
        const frames = Array.from({ length: 4 }, (_, k) => Math.abs(at(pick(theirs), a.start + ((k + 1) * 1000) / 30) - at(pick(ours), b.start + ((k + 1) * 1000) / 30)));
        rep.log(`glow ${phase}: reference within ${a.error.toFixed(3)} of the curve, native within ${b.error.toFixed(3)}; 30 fps frames differ by ${frames.map((d) => d.toFixed(3)).join(" ")}`);
        assert.ok(pick(ours).length > 3, `${phase}: native traced ${pick(ours).length} samples`);
        assert.ok(b.error <= 0.02, `native's glow ${phase} is ${b.error.toFixed(3)} off reference's 140 ms out-quad`);
        assert.ok(Math.max(...frames) <= 0.05, `${phase}: a 30 fps frame differs by ${Math.max(...frames).toFixed(3)}`);
      }
      const peak = (samples) => Math.max(...samples.map(([, x]) => x));
      const cutRn = reference.glowMotion.cut, cutNative = native.glowMotion.cut;
      rep.log(`glow cut peaks: reference ${peak(cutRn).toFixed(3)} native ${peak(cutNative).toFixed(3)}`);
      assert.ok(peak(cutRn) > 0.05 && peak(cutRn) < 0.98 && peak(cutNative) > 0.05 && peak(cutNative) < 0.98, "both turned back mid-fade");
      const first = cutNative.findIndex(([, x]) => x > 0);
      const top = peak(cutNative);
      const turn = cutNative.findLastIndex(([, x]) => x === top);
      assert.ok(first > 0 && turn >= first && turn < cutNative.length - 1, `native's cut trace has an enter and a turn: ${show(cutNative)}`);
      const enter = cutNative[first - 1][0], leave = cutNative[turn][0];
      const rise = Math.max(...cutNative.slice(first - 1, turn + 1).map(([t, x]) => Math.abs(x - quad((t - enter) / 140))));
      const fall = Math.max(...cutNative.slice(turn).map(([t, x]) => Math.abs(x - top * (1 - quad((t - leave) / 140)))));
      rep.log(`glow cut: native entered at 0, turned at ${(leave - enter).toFixed(1)} ms and ${top.toFixed(3)}; rise within ${rise.toFixed(3)}, fall within ${fall.toFixed(3)}`);
      assert.ok(Math.abs(top - quad((leave - enter) / 140)) <= 0.02, `native turns back at ${top.toFixed(3)}, where the out-quad is ${quad((leave - enter) / 140).toFixed(3)} after ${(leave - enter).toFixed(1)} ms`);
      assert.ok(rise <= 0.02, `native's cut rises ${rise.toFixed(3)} off the 140 ms out-quad`);
      assert.ok(fall <= 0.02, `native's cut falls ${fall.toFixed(3)} off a 140 ms out-quad from where it turned`);
      assert.equal(cutNative.at(-1)[1], 0, "native's glow ends hidden");
    });
    await rep.check("the peek slides in and out on reference's 180 ms out-cubic, frame for frame at 30 fps", async () => {
      const show = (samples) => JSON.stringify(samples.map(([t, x]) => [Math.round(t), Math.round(x * 1000) / 1000]));
      rep.log(`reference peek ${show(reference.peekMotion)}`);
      rep.log(`native peek ${show(native.peekMotion)}`);
      const phases = (samples) => {
        const top = samples.findIndex(([, x]) => x >= 0.9999);
        const last = samples.findLastIndex(([, x]) => x >= 0.9999);
        return { in: samples.slice(0, top + 1).filter(([, x], i) => i === 0 || x > 0), out: samples.slice(last) };
      };
      const cubic = (p) => 1 - Math.pow(1 - Math.min(1, Math.max(0, p)), 3);
      const models = { in: (ms) => cubic(ms / 180), out: (ms) => 1 - cubic(ms / 180) };
      const fit = (samples, model) => {
        let best = null;
        const moving = samples[1][0];
        for (let start = moving - 200; start <= moving + 20; start += 0.25) {
          const error = Math.max(...samples.slice(1).map(([t, x]) => Math.abs(x - model(t - start))));
          if (!best || error < best.error) best = { start, error };
        }
        return best;
      };
      const at = (samples, t) => {
        const i = samples.findIndex(([u]) => u >= t);
        if (i <= 0) return i === 0 ? samples[0][1] : samples.at(-1)[1];
        const [ta, xa] = samples[i - 1], [tb, xb] = samples[i];
        return xa + ((xb - xa) * (t - ta)) / (tb - ta);
      };
      for (const phase of ["in", "out"]) {
        const theirs = phases(reference.peekMotion)[phase], ours = phases(native.peekMotion)[phase];
        assert.ok(theirs.length > 3 && ours.length > 3, `${phase}: traced reference ${theirs.length} native ${ours.length}`);
        const a = fit(theirs, models[phase]), b = fit(ours, models[phase]);
        const frames = Array.from({ length: 6 }, (_, k) => Math.abs(at(theirs, a.start + ((k + 1) * 1000) / 30) - at(ours, b.start + ((k + 1) * 1000) / 30)));
        rep.log(`peek ${phase}: reference within ${a.error.toFixed(3)} of the curve, native within ${b.error.toFixed(3)}; 30 fps frames differ by ${frames.map((d) => d.toFixed(3)).join(" ")}`);
        assert.ok(b.error <= 0.02, `native's slide ${phase} is ${b.error.toFixed(3)} off reference's 180 ms out-cubic`);
        assert.ok(Math.max(...frames) <= 0.05, `${phase}: a 30 fps frame differs by ${Math.max(...frames).toFixed(3)} of the slide`);
      }
    });
    await rep.check("a collapsing group closes on reference's spring, frame for frame", async () => {
      const ours = native.motion.samples, theirs = reference.motion.samples;
      rep.log(`reference motion ${JSON.stringify(theirs.map(([t, x]) => [Math.round(t), Math.round(x * 10) / 10]))}`);
      rep.log(`native motion ${JSON.stringify(ours.map(([t, x]) => [Math.round(t), Math.round(x * 10) / 10]))}`);
      assert.equal(native.motion.open, reference.motion.open, "the same open width");
      assert.ok(theirs.length > 3 && ours.length > 3, `traced: reference ${theirs.length} native ${ours.length}`);
      const omega = (2 * Math.PI) / 0.3, zeta = 0.82, damped = omega * Math.sqrt(1 - zeta * zeta);
      const fit = (samples) => {
        const from = samples[0][1], to = samples.at(-1)[1];
        const group = (ms) => (ms <= 0 ? from : to + (from - to) * Math.exp((-zeta * omega * ms) / 1000) * (Math.cos((damped * ms) / 1000) + ((zeta * omega) / damped) * Math.sin((damped * ms) / 1000)));
        let best = null;
        for (let start = 0; start <= 120; start += 0.25) {
          const error = Math.max(...samples.map(([t, x]) => Math.abs(x - group(t - start))));
          if (!best || error < best.error) best = { start, error };
        }
        return best;
      };
      const a = fit(theirs), b = fit(ours);
      rep.log(`motion: reference's spring starts at ${a.start} ms and keeps within ${a.error.toFixed(2)} pt of GROUP_SPRING; native's at ${b.start} ms, within ${b.error.toFixed(2)} pt`);
      assert.ok(Math.abs(ours.at(-1)[1] - theirs.at(-1)[1]) < 0.05, `both settle at the same width: reference ${theirs.at(-1)[1]} native ${ours.at(-1)[1]}`);
      assert.ok(a.error <= 2, `reference's own curve is ${a.error.toFixed(2)} pt off GROUP_SPRING`);
      assert.ok(b.error <= 2, `native's curve is ${b.error.toFixed(2)} pt off reference's GROUP_SPRING`);
      assert.ok(b.start - a.start <= 25, `native starts ${b.start - a.start} ms after reference: more than a frame and a half`);
    });
    await rep.check("the strip makes room for a dragged tab on reference's spring, frame for frame", async () => {
      const ours = native.room.samples, theirs = reference.room.samples;
      rep.log(`reference room ${JSON.stringify(theirs.map(([t, x]) => [Math.round(t), Math.round(x * 10) / 10]))}`);
      rep.log(`native room ${JSON.stringify(ours.map(([t, x]) => [Math.round(t), Math.round(x * 10) / 10]))}`);
      assert.ok(reference.room.moved && native.room.moved, `the tab landed past the group: reference ${reference.room.moved} native ${native.room.moved}`);
      assert.ok(theirs.length > 3 && ours.length > 3, `traced: reference ${theirs.length} native ${ours.length}`);
      const far = (samples) => samples.reduce((m, [, x]) => (Math.abs(x) > Math.abs(m) ? x : m), 0);
      assert.ok(Math.abs(far(theirs)) > 100 && Math.abs(far(ours) - far(theirs)) < 0.05, `the same room: reference ${far(theirs)} native ${far(ours)}`);
      const room = far(theirs);
      const slide = (t) => (t <= 0 ? 0 : room * (1 - (1 + 0.09 * t) * Math.exp(-0.09 * t)));
      const fit = (samples) => {
        let best = null;
        for (let start = -30; start <= 30; start += 0.25) {
          const error = Math.max(...samples.map(([t, x]) => Math.abs(x - slide(t - start))));
          if (!best || error < best.error) best = { start, error };
        }
        return best;
      };
      const a = fit(theirs), b = fit(ours);
      rep.log(`room: reference's spring starts at ${a.start} ms and keeps within ${a.error.toFixed(2)} pt of SLIDE; native's at ${b.start} ms, within ${b.error.toFixed(2)} pt`);
      assert.ok(a.error <= 2, `reference's own curve is ${a.error.toFixed(2)} pt off SLIDE`);
      assert.ok(b.error <= 2, `native's curve is ${b.error.toFixed(2)} pt off reference's SLIDE spring`);
      assert.ok(Math.abs(a.start - b.start) <= 25, `reference starts ${a.start - b.start} ms after native: more than a frame and a half`);
    });
    if (reference.snapshot && native.snapshot) {
      await rep.check("the strips' pixels match reference's", async () => {
        const diff = stripDiff(readPng(reference.snapshot), readPng(native.snapshot), 0, 42);
        rep.log(`pixel diff ${JSON.stringify(diff)}`);
        assert.ok(diff.share < 0.01, `${(diff.share * 100).toFixed(2)}% of the strip's pixels differ (worst ${diff.worst}, ${diff.hot})`);
      });
    }
    await rep.check("with the peek hidden, a drop, a swipe and a click at the top of the window reach what is under it", async () => {
      for (const at of native.hiddenTop.points) {
        rep.log(`hidden peek at ${at.x},${at.y}: ${JSON.stringify(at).slice(0, 400)}`);
        assert.doesNotMatch(at.hit, /StripPeek|SolaraHostedView|FileDropView|SwipeArea/, `the click at ${at.x},${at.y} reaches ${at.hit}`);
        assert.doesNotMatch(at.drag, /FileDropView/, `the drop at ${at.x},${at.y} goes to ${at.drag}`);
        assert.doesNotMatch(String(at.swipe?.hit), /StripPeek|SolaraHostedView|FileDropView|SwipeArea/, `the swipe at ${at.x},${at.y} hits ${at.swipe?.hit}`);
        assert.equal(at.profile, "default", `the swipe at ${at.x},${at.y} paged the strip's profiles`);
        assert.equal(at.live, false, "the peek stayed hidden");
      }
    });
    await rep.check("the peek stays out while the pointer is over its native strip, and slides away once it leaves the panel", async () => {
      const seen = native.peekHover;
      rep.log(`peek hover ${JSON.stringify(seen)}`);
      assert.equal(seen.shown, true, "the peek came out");
      assert.match(seen.hit, /^SolaraUI\.Strip/, `the pointer is over the native strip: ${seen.hit}`);
      assert.equal(seen.overStrip, true, "still out over the native strip");
      assert.equal(seen.away, false, "gone once the pointer left the panel");
      assert.deepEqual([seen.afterHide, seen.whileOut, seen.afterStripBack, seen.secondOut, seen.afterClose], [1, 1, 0, 1, 0], "one pointer monitor per window while its strip is hidden, none once the strip comes back or its window closes");
    });
    for (const look of LOOKS) {
      const bottom = look === "peek" ? 56 : 42;
      if (!reference.looks?.[look] || !native.looks?.[look]) continue;
      const name = `the strips' pixels match reference's, ${{ paging: "halfway through a swipe to the next profile", flipped: "in the other appearance", bands: "with website colour bands", capture: "with a tab sharing its screen, a pinned tab and a grouped tab on camera", peek: "in the peek over a hidden strip" }[look]}`;
      if (look === "peek") {
        await rep.check("the peek over a hidden strip holds the native strip", async () => assert.match(native.peekHit, /^SolaraUI\.Strip/, `the peek holds the native strip: ${native.peekHit}`));
        rep.log(`peek pixel diff ${JSON.stringify(stripDiff(readPng(reference.looks[look]), readPng(native.looks[look]), 0, bottom))}`);

      }
      await rep.check(name, async () => {
        const diff = stripDiff(readPng(reference.looks[look]), readPng(native.looks[look]), 0, bottom);
        rep.log(`${look} pixel diff ${JSON.stringify(diff)}`);
        assert.ok(diff.share < 0.01, `${(diff.share * 100).toFixed(2)}% of the strip's pixels differ (worst ${diff.worst}, ${diff.hot})`);
      });
    }
  }
} finally {
  if (native) {
    try { assert.equal((await untilSnapshot(native.app, "native haptics before quit", () => ({}), 8000, { fields: ["root.haptics"] })).haptics.performed, 0); }
    finally { await native.app.quit(); }
  }
  if (!keep && rep.disposable) for (const name of ["reference", "native", "reference.png", "native.png", ...LOOKS.flatMap((look) => [`reference-${look}.png`, `native-${look}.png`]), ...[0.25, 0.5, 0.75].flatMap((v) => [`reference-peek-${v}.png`, `native-peek-${v}.png`])]) rmSync(join(scratch, name), { recursive: true, force: true });
  else rep.say(`kept ${scratch}`);
}
process.exit(rep.summary() ? 0 : 1);
