import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { createServer } from "node:http";
import { copyFileSync, existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { inflateSync } from "node:zlib";
import { devtools, launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { command, closeDriver, stripTools, workspace } from "../../../scripts/lib/workspace-probe.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error("usage: node windowing-test.mjs <Debug Solara.app> [--port=<DevTools port>] [--keep-data] [--no-recording]");
  process.exit(2);
}
const appPath = resolve(appArg);
const port = args.find((a) => a.startsWith("--port="))?.slice(7);
const keep = args.includes("--keep-data");
const noRecording = args.includes("--no-recording");
const scratch = mkdtempSync(join(tmpdir(), "ac-windowing-"));
const data = join(scratch, "data");
const rep = reporter(join(scratch, "windowing-test.log"), { name: "windowing-test" });

const page = (bg, ink, title) => `<!doctype html><title>${title}</title><body style="margin:0;background:${bg};color:${ink};font:22px Georgia">
  <h1 style="font:900 110px/1 Helvetica;text-align:center;margin:40px 0">${title.toUpperCase()}</h1>
  ${Array.from({ length: 60 }, (_, i) => `<p style="margin:0 40px 18px">Paragraph ${i}: members who stop answering are noticed again.</p>`).join("")}</body>`;
const server = createServer((req, res) => {
  const blue = req.url.startsWith("/blue");
  res.writeHead(200, { "content-type": "text/html" });
  res.end(req.url === "/moving" ? page("#592d3e", "#f1faee", "Moving page")
    : blue ? page("#1d3557", "#f1faee", "Blue post") : page("#ece6da", "#141210", "Official gazette"));
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const base = `http://127.0.0.1:${server.address().port}`;

const screen = JSON.parse(spawnSync("osascript", ["-l", "JavaScript", "-e",
  'ObjC.import("AppKit"); JSON.stringify($.NSScreen.mainScreen.visibleFrame)'], { encoding: "utf8", timeout: 5000 }).stdout);
const { origin: { x: screenX, y: screenY }, size: { width: screenWidth, height: screenHeight } } = screen;
const firstWidth = Math.max(720, Math.min(1000, screenWidth - 780));
const firstHeight = Math.max(460, Math.min(700, screenHeight - 40));
const secondWidth = 720;
const secondHeight = 460;

const tab = (id, windowId, url, createdAt) => ({ id, windowId, url, title: url ? id : "", createdAt, lastActiveAt: createdAt });
const fixture = () => session({
  profiles: [{ id: "default", name: "Personal", color: "plum" }],
  settings: { tabLayout: "sidebar" },
  windows: [
    { id: "w1", tabIds: ["n1", "g1", "b1", "n2"], activeTabIds: { default: "g1" }, frame: [screenX + 20, screenY + 20, firstWidth, firstHeight] },
    { id: "w2", tabIds: ["m1"], activeTabIds: { default: "m1" }, frame: [screenX + screenWidth - secondWidth - 20, screenY + 40, secondWidth, secondHeight] },
  ],
  focusedWindowId: "w2",
  tabs: [tab("n1", "w1", "", 1), tab("g1", "w1", `${base}/gazette`, 2), tab("b1", "w1", `${base}/blue`, 3), tab("n2", "w1", "", 4), tab("m1", "w2", `${base}/moving`, 5)],
});

let app = null;
const drive = (method, ...args) => command(app, method, ...args);
const lifecycle = () => closeDriver(app, "inventory");
const event = (number, event) => closeDriver(app, "event", { number, event }).then(reply => reply.value);
const tracePages = async (seconds, closing = "") => {
  const { trace, count, frames } = await app.probe("window.tracePages", { windowId: "w1", seconds, closing }, { timeout: 10000 });
  while (frames.length < count) {
    const next = await app.probe("window.tracePages", { trace, offset: frames.length });
    assert.ok(next.frames.length, "native frame trace continues");
    frames.push(...next.frames);
  }
  assert.equal(frames.length, count);
  return frames;
};
const capture = async (windowId, path) => {
  const { artifact } = await app.probe("view.capture", { windowId }, { timeout: 19000 });
  copyFileSync(join(app.data, artifact), path);
  return true;
};
const switchTabs = async (order, seconds, delay) => {
  const trace = tracePages(seconds);
  const start = performance.now();
  for (const [i, id] of order.entries()) {
    await sleep(Math.max(0, start + delay + i * 400 - performance.now()));
    await drive("activate", id);
  }
  return trace;
};
const warmUp = async (first, second) => {
  await drive("activate", "b1");
  await sleep(first);
  await drive("activate", "g1");
  await sleep(second);
};

const actual = (id) => lifecycle().then(({ windows }) => windows.find((w) => w.id === id));
const win = (id) => actual(id).then((w) => w.number);
const act = (id, a) => win(id).then((n) => event(n, a));
const closeWindowsBut = async ids => {
  for (const id of Object.keys((await workspace(app)).windows)) if (!ids.includes(id)) await drive("closeWindow", id);
  await sleep(500);
};

const rowPoint = async (windowId, tabId) => {
  const { frame: row } = await app.probe("sidebar.row", { windowId, id: tabId });
  assert.ok(row?.width > 0 && row.height > 0, `${tabId} has a laid-out sidebar row in ${windowId}`);
  const point = [Math.round(row.x + row.width / 2), Math.round(row.y + row.height / 2)];
  const hit = await act(windowId, "hit:" + point.join(","));
  assert.match(hit, /\bTabRowView\b/, `${tabId}'s sidebar row is hittable`);
  return point;
};

const recorderSource = join(dirname(fileURLToPath(import.meta.url)), "windowing-rec.swift");
const recorder = join(scratch, "windowing-rec");
let noScreen = null;

const screenLocked = () =>
  /<key>CGSSessionScreenIsLocked<\/key>\s*<true\/>/.test(spawnSync("ioreg", ["-n", "Root", "-d1", "-a"], { encoding: "utf8", timeout: 5000 }).stdout ?? "");

const ENTRANCE_FRAMES = 20;

async function record(seconds, during, number) {
  const file = join(data, `frames-${Date.now()}.jsonl`);
  const child = spawn(recorder, [String(app.pid), String(seconds), file, ...(number ? [String(number)] : [])], { stdio: ["ignore", "pipe", "pipe"] });
  let said = "";
  child.stdout.on("data", (d) => (said += d));
  child.stderr.on("data", (d) => rep.log(`recorder: ${String(d).trim()}`));
  const done = new Promise((r) => child.on("exit", r));
  for (const start = Date.now(); !said.includes("started") && Date.now() - start < 8000; await sleep(20)) if (child.exitCode !== null) break;
  try {
    if (said.includes("started")) await sleep(300);
    await during();
    const deadline = setTimeout(() => child.kill("SIGKILL"), (seconds + 10) * 1000);
    deadline.unref();
    const exit = await done;
    clearTimeout(deadline);
    if (exit !== 0 || !existsSync(file)) {
      rep.log(`recorder on ${number ?? "display"}: ${said.trim() || "no output"}`);
      return null;
    }
    const display = said.match(/^started ([\d.-]+) ([\d.-]+) ([\d.]+) ([\d.]+)/m)?.slice(1).map(Number);
    const frames = readFileSync(file, "utf8").split("\n").filter(Boolean).map((l) => {
      const f = JSON.parse(l);
      return { t: f.t, w: f.w, h: f.h, g: Buffer.from(f.g, "base64") };
    });
    return frames.length > 1 && display ? Object.assign(frames, { display, window: number != null }) : null;
  } finally {
    if (child.exitCode === null) child.kill("SIGKILL");
  }
}

function regionOf(frame, frames, { left, top, right, bottom }) {
  const [x, y, width, height] = frames.display;
  const { w, h } = frames[0];
  if (frames.window) frame = [0, 0, width, height];
  const x0 = Math.round((frame[0] + left - x) * w / width);
  const y0 = Math.round((height - frame[1] - frame[3] + top - y) * h / height);
  const x1 = Math.round((frame[0] + frame[2] - right - x) * w / width);
  const y1 = Math.round((height - frame[1] - bottom - y) * h / height);
  assert.ok(x0 >= 0 && y0 >= 0 && x1 <= w && y1 <= h && x0 < x1 && y0 < y1,
    `capture region outside recorded display: ${JSON.stringify({ frame, display: frames.display, inset: [left, top, right, bottom] })}`);
  return { x: x0, y: y0, w: x1 - x0, h: y1 - y0 };
}
const crop = (f, r) => {
  const out = new Uint8Array(r.w * r.h);
  for (let y = 0; y < r.h; y++) for (let x = 0; x < r.w; x++) out[y * r.w + x] = f.g[(r.y + y) * f.w + r.x + x] ?? 0;
  return out;
};
const diff = (a, b) => { let s = 0; for (let i = 0; i < a.length; i++) s += Math.abs(a[i] - b[i]); return s / a.length; };
const mean = (a) => a.reduce((s, v) => s + v, 0) / a.length;
const sd = (c) => { const m = mean(c); return Math.sqrt(c.reduce((s, v) => s + (v - m) ** 2, 0) / c.length); };

function glitches(frames, r, tolerance = 4) {
  const crops = frames.map((f) => crop(f, r));
  const runs = [];
  for (let i = 0; i < crops.length; i++) {
    if (runs.length && diff(crops[i], crops[runs.at(-1).at]) < 1) runs.at(-1).n++;
    else runs.push({ at: i, n: 1 });
  }
  const resting = runs.filter((run) => run.n >= 3).map((run) => crops[run.at]);
  const found = runs.filter((run) => run.n < 3 && resting.every((s) => diff(crops[run.at], s) > tolerance));
  return Object.assign(found.map((run) => ({ t: frames[run.at].t, frames: run.n })), { crops: [...resting, ...found.map((run) => crops[run.at])] });
}

function dump(name, crops, r) {
  const shown = crops.slice(0, 48);
  const width = shown.length * (r.w + 1);
  const out = Buffer.alloc(width * r.h, 255);
  shown.forEach((c, i) => { for (let y = 0; y < r.h; y++) for (let x = 0; x < r.w; x++) out[y * width + i * (r.w + 1) + x] = c[y * r.w + x]; });
  const file = join(scratch, `windowing-${name}.pgm`);
  writeFileSync(file, Buffer.concat([Buffer.from(`P5 ${width} ${r.h} 255\n`), out]));
  rep.log(`frames judged: ${file}`);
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
      assert.equal(buf[at + 16], 8, "8-bit");
      channels = { 2: 3, 6: 4 }[buf[at + 17]];
    } else if (type === "IDAT") idat.push(buf.subarray(at + 8, at + 8 + length));
    at += 12 + length;
  }
  const raw = inflateSync(Buffer.concat(idat));
  const stride = width * channels;
  const out = Buffer.alloc(stride * height);
  for (let y = 0; y < height; y++) {
    const filter = raw[y * (stride + 1)];
    for (let x = 0; x < stride; x++) {
      const v = raw[y * (stride + 1) + 1 + x];
      const a = x >= channels ? out[y * stride + x - channels] : 0;
      const b = y ? out[(y - 1) * stride + x] : 0;
      const c = x >= channels && y ? out[(y - 1) * stride + x - channels] : 0;
      const p = a + b - c, pa = Math.abs(p - a), pb = Math.abs(p - b), pc = Math.abs(p - c);
      const pred = [0, a, b, (a + b) >> 1, pa <= pb && pa <= pc ? a : pb <= pc ? b : c][filter];
      out[y * stride + x] = (v + pred) & 255;
    }
  }
  return { width, height, channels, data: out };
}
function snapshotGrey(path, width, [x0, y0, x1, y1]) {
  const png = readPng(path);
  const scale = png.width / width;
  const r = { w: Math.round((x1 - x0) / 8), h: Math.round((y1 - y0) / 8) };
  const out = new Uint8Array(r.w * r.h);
  for (let y = 0; y < r.h; y++)
    for (let x = 0; x < r.w; x++) {
      const i = (Math.floor((y0 + y * 8 + 4) * scale) * png.width + Math.floor((x0 + x * 8 + 4) * scale)) * png.channels;
      out[y * r.w + x] = Math.round(0.2126 * png.data[i] + 0.7152 * png.data[i + 1] + 0.0722 * png.data[i + 2]);
    }
  return Object.assign(out, { r });
}

async function newWindowInProcess(ids) {
  const shots = [join(data, "new-window-shown.png"), join(data, "new-window-settled.png")];
  const chrome = async () => (await closeDriver(app, "chrome")).windows;
  const before = new Set((await chrome()).map(w => w.window));
  const start = Date.now();
  const id = await drive("createWindow", {});
  let at = null;
  while (Date.now() - start < 3000) {
    const w = (await chrome()).find(w => !before.has(w.window));
    if (w?.alpha === 1) {
      at = Date.now() - start;
      await capture(id, shots[0]);
      break;
    }
    await sleep(16);
  }
  await sleep(1500);
  const shown = { id, at, saved: at !== null && await capture(id, shots[1]), frame: (await actual(id))?.frame };

  assert.ok(shown.id && !ids.includes(shown.id), "a new window");
  assert.ok(shown.at !== null, "the window never turned opaque");
  assert.ok(shown.saved, "devSnapshotWindow failed");
  const box = [8, 40, 180, shown.frame[3] - 40];
  const [first, settled] = shots.map((path) => snapshotGrey(path, shown.frame[2], box));
  const off = diff(first, settled);
  rep.log(`opaque ${shown.at} ms after openWindow; its sidebar then ${off.toFixed(1)} levels from settled (in-process snapshots)`);
  if (off >= 6) dump("new-window", [first, settled], first.r);
  assert.ok(off < 6, `opaque ${shown.at} ms after opening, its sidebar ${off.toFixed(1)} levels from the settled window`);
}

const untilSnapshot = async (what, accept, ms = 5000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    last = await app.snapshot().catch((error) => ({ error: error.message }));
    if (!last.error && last.consistent && accept(last)) return last;
    await sleep(100);
  }
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};
async function check(name, fn) {
  const t0 = Date.now();
  try {
    const skip = await fn();
    rep.record(name, { ms: Date.now() - t0, skip: skip || undefined });
  } catch (error) {
    rep.record(name, { ms: Date.now() - t0, error });
  }
}

async function nativeSwitches(order) {
  const samples = await switchTabs(order, 4, 200);

  assert.ok(samples.length > 20, "native page trace sampled the switch");
  assert.ok(order.every((id) => samples.some((frame) => frame.top === id && frame.topDrawn)), "each page drew on top");
  const missing = samples.filter((frame) => !order.includes(frame.top) || !frame.topDrawn);
  assert.deepEqual(missing.slice(0, 5), [], "every native sample shows a drawn Chromium page");
  rep.log(`native page trace: ${samples.length} samples; screen pixels unavailable`);
}

try {
  const built = spawnSync("swiftc", ["-O", recorderSource, "-o", recorder], { encoding: "utf8" });
  if (built.status !== 0) rep.log(`(no recorder: ${built.stderr.trim().split("\n")[0]})`);
  app = await launch(appPath, { data, port, session: fixture(), onboarded: true, probe: true, env: { SOLARA_DRAW_WINDOWS: "1" } });
  rep.log(`instance: pid ${app.pid}, DevTools port ${app.port}, data ${data}`);
  await sleep(2500);
  const initial = await untilSnapshot("initial native windows", (state) => ["w1", "w2"].every((id) => state.windows.some((w) => w.id === id)));
  const initialTabs = Object.fromEntries(initial.windows.map((w) => [w.id, w.tabIds]));
  assert.deepEqual(initialTabs.w1, ["n1", "g1", "b1", "n2"], "native w1 tab order");
  assert.deepEqual(initialTabs.w2, ["m1"], "native w2 tab order");
  const layout = (await app.probe("layout.fixture", { action: "describe", windowId: "w1" })).nativeLayout;
  if (process.env.SOLARA_NATIVE_WINDOW_LAYOUT != null) assert.equal(layout, process.env.SOLARA_NATIVE_WINDOW_LAYOUT === "1", "requested window layout");
  rep.log(`native window layout: ${layout}`);
  if (noRecording) noScreen = "screen recording disabled for this run";
  else if (!existsSync(recorder)) noScreen = "no frame recorder (swiftc failed)";
  else if (screenLocked()) noScreen = "needs unlocked screen: it is locked, WindowServer records nothing";
  else if (!(await record(0.8, async () => {}))) noScreen = "the recorder got no frames";
  if (noScreen) rep.log(`(frames can't be recorded: ${noScreen})`);
  const saveInProcess = async (name, windowId) => {
    if (!noScreen) return;
    const path = join(scratch, `${name}.png`);
    const saved = await capture(windowId, path).catch(() => false);
    rep.log(saved ? `in-process snapshot: ${path}` : `in-process snapshot unavailable: ${name}`);
  };
  await saveInProcess("initial-w1", "w1");
  await saveInProcess("initial-w2", "w2");

  await check("tab switches show the old page or the new one, never a blank or half-drawn page", async () => {
    await warmUp(1500, 1000);
    if (noScreen) return nativeSwitches(["g1", "b1", "g1", "b1", "g1"]);
    const { frame, number } = await actual("w1");
    const order = ["b1", "g1", "n2", "b1", "n1", "g1", "b1", "n2", "g1", "b1", "g1", "n1", "b1", "g1", "n2", "b1", "n2", "g1", "b1", "g1"];
    const frames = await record(9.5, async () => {
      const trace = [await switchTabs(order.slice(0, 10), 4.1, 100), await switchTabs(order.slice(10), 4.1, 100)];

      writeFileSync(join(scratch, "switch-frames.json"), JSON.stringify(trace));
    }, number);
    if (!frames) return nativeSwitches(["g1", "b1", "g1", "b1", "g1"]);
    const region = regionOf(frame, frames, { left: 240, top: 80, right: 24, bottom: 24 });
    const found = glitches(frames, region);
    if (found.length > 4) dump("tab-switches", found.crops, region);
    assert.ok(found.length <= 4, `${found.length} frames match neither tab: ${JSON.stringify(found)}`);
  });

  await check("a stalled tab shows its dark background until the new visit draws", async () => {
    if (noScreen) return rep.log("stalled visit needs window pixels");
    await drive("activate", "b1");
    await sleep(500);
    const target = (await app.targets()).find(t => t.type === "page" && t.url === base + "/blue");
    assert.ok(target);
    const cdp = await devtools(target);
    try {
      await cdp.eval(`{
        const marker = document.createElement("div");
        marker.id = "visit";
        marker.style = "position:fixed;inset:0;background:#888";
        document.body.append(marker);
        document.onvisibilitychange = () => {
          if (document.hidden) return;
          document.onvisibilitychange = null;
          const end = performance.now() + 500;
          while (performance.now() < end) {}
          marker.style.background = "#444";
        };
      }`);
      await sleep(400);
      const { frame, number } = await actual("w1");
      const frames = await record(2.6, async () => {
        await drive("activate", "g1");
        await sleep(850);
        await drive("activate", "b1");
      }, number);
      assert.ok(frames, "recorded the stalled return");
      const region = regionOf(frame, frames, { left: 260, top: 100, right: 50, bottom: 50 });
      const levels = frames.map(f => Math.round(mean(crop(f, region))));
      const away = levels.findIndex(v => v > 180);
      assert.ok(away > 0 && Math.abs(levels[0] - 136) < 5, "captured the first visit and the switch away");
      const back = levels.findIndex((v, i) => i > away && v <= 180);
      assert.ok(back > away, "captured the switch back");
      const returned = levels.slice(back);
      rep.log(`stalled return grey levels: ${returned.join(",")}`);
      assert.ok(returned.some(v => v < 60), "dark loading background");
      assert.ok(returned.every(v => v < 80), "no pixels from the previous visit");
      assert.ok(Math.abs(levels.at(-1) - 68) < 5, "fresh visit replaces the background");
    } finally {
      await cdp.eval("document.onvisibilitychange = null; document.getElementById('visit')?.remove()");
      cdp.close();
    }
  });

  await check("a new window shows up with its content", async () => {
    const ids = Object.keys((await workspace(app)).windows);
    try {
      if (noScreen) return await newWindowInProcess(ids);
      let frames;
      let created;
      frames = await record(2.5, async () => { created = await drive("createWindow", {}); });
      assert.ok(created && !ids.includes(created), "a new window");
      if (!frames) {
        await closeWindowsBut(ids);
        return await newWindowInProcess(ids);
      }
      const { frame } = await actual(created);
      const r = regionOf(frame, frames, { left: 8, top: 40, right: frame[2] - 180, bottom: 40 });
      const crops = frames.map((f) => crop(f, r));
      const first = crops.findIndex((c, i) => i > 0 && diff(c, crops[0]) > 4);
      assert.ok(first > 0, "the window never showed");
      const entrance = crops.slice(first, first + ENTRANCE_FRAMES).map((c) => diff(c, crops.at(-1)));
      const settled = entrance.findIndex((d) => d < 1);
      const backwards = entrance.findIndex((d, i) => i > 0 && d > entrance[i - 1] + 1.5);
      if (settled < 0 || backwards > 0) {
        rep.log(`frame ${first} of ${crops.length} first differs (${diff(crops[first], crops[0]).toFixed(1)} from the one before the window); then ${entrance.map((d) => d.toFixed(1)).join(", ")} from the settled one`);
        dump("new-window", [crops[0], ...crops.slice(Math.max(1, first - 2), first + ENTRANCE_FRAMES), crops.at(-1)], r);
      }
      assert.ok(settled >= 0, `still ${entrance.at(-1)?.toFixed(1)} levels from the settled window ${ENTRANCE_FRAMES} frames after it showed`);
      assert.ok(backwards < 0, `frame ${backwards} of the entrance moved away from the settled window (a blank or half-drawn frame)`);
    } finally {
      await closeWindowsBut(ids);
    }
  });

  await check("a tab torn off into a new window: its old window shows its next tab soon", async () => {
    const { frame: w1, number } = await actual("w1");
    await warmUp(800, 1200);
    const [x, row] = await rowPoint("w1", "g1");
    const ids = Object.keys((await workspace(app)).windows);
    const target = [w1[2] + 300, w1[3] - 50];
    const path = `${x},${row};${x},${row + 20};${w1[2] - 100},${row + 60};${target.join(",")};${target[0] + 2},${target[1] + 2};${target.join(",")}`;
    let frames, torn, native;
    const tear = async () => (await Promise.all([tracePages(3.5), act("w1", "drag:" + path)]))[0];

    const go = async () => { native = await tear(); };
    try {
      frames = noScreen ? (await go(), null) : await record(5, go, number);
      torn = (Object.values((await workspace(app)).windows).map(w => [w.id, w.tabIds])).find(([id]) => !ids.includes(id));
    } finally {
      await closeWindowsBut(ids);
    }
    assert.ok(torn && torn[1].includes("g1"), "g1 in a new window");
    const next = (await workspace(app)).windows.w1.activeTabIds.default;
    assert.ok(next !== "g1" && native.at(-1)?.top === next && native.at(-1).topDrawn, "w1 shows its next live page");
    if (!frames) return;
    const page = regionOf(w1, frames, { left: 240, top: 80, right: 24, bottom: 24 });
    const crops = frames.map((f) => crop(f, page));
    const blank = crops.filter((c) => sd(c) < 3);
    rep.log(`${blank.length} frames of w1's page blank`);
    if (blank.length > 5) dump("tear-off", crops.filter((c, i) => crops.slice(Math.max(0, i - 1), i + 2).some((n) => sd(n) < 3)), page);
    assert.ok(blank.length <= 5, `${blank.length} frames of w1's page blank`);
  });

  let drop = null;
  await check("a window's last tab dropped onto another window: the tab keeps its live page", async () => {
    const strips = async () => (await closeDriver(app, "strips")).strips.flatMap(s => s.tabs).filter(t => t.key === "m1").map(t => t.browser);
    const [browser] = await strips();
    assert.ok(browser, "m1 is live");
    const url = `${base}/moving`;
    const movingTargets = async () => (await app.targets()).filter((target) => target.type === "page" && target.url === url);
    const documents = await Promise.all((await movingTargets()).map(async (target) => {
      const cdp = await devtools(target);
      try {
        const nonce = await cdp.eval("window.transferNonce = document.title = 'moving-' + Math.random().toString(36).slice(2); window.transferNonce");
        return { id: target.id, nonce };
      } finally {
        cdp.close();
      }
    }));
    assert.ok(documents.length > 0 && documents.every(({ nonce }) => nonce), "the moving page stored a document nonce");
    const matched = await untilSnapshot("moving document", state => documents.some(doc => state.tabs.some(t => t.id === "m1" && t.title === doc.nonce)));
    const original = documents.find(doc => matched.tabs.some(t => t.id === "m1" && t.title === doc.nonce));
    await act("w2", "ns:front");
    await drive("setFocusedWindow", "w2");
    await sleep(300);

    const { frame: w2 } = await actual("w2");
    const { frame: w1, number: targetWindow } = await actual("w1");
    const source = await rowPoint("w2", "m1");
    const destination = await rowPoint("w1", "b1");
    const target = [w1[0] + destination[0] - w2[0], w2[1] + w2[3] - w1[1] - w1[3] + destination[1]];
    const path = [source, [source[0] + 10, source[1] + 6], [-60, source[1]], target, [target[0] + 2, target[1] + 2], target];
    let trace;
    const go = async () => {
      [trace] = await Promise.all([tracePages(3.5, "w2"), sleep(200).then(() => stripTools(app).postDrag("w2", path.map(point => point.join(",")).join(";")))]);

    };
    const frames = noScreen ? (await go(), null) : await record(4.5, go, targetWindow);
    const { state: drag } = await closeDriver(app, "dragState", { windowId: "w1" });

    drop = { frames, w1, samples: trace, ...drag };
    writeFileSync(join(scratch, "drop-frames.json"), JSON.stringify({ samples: trace, ...drag }));
    rep.log({ source, target, w1, w2, drag });
    const after = Object.values((await workspace(app)).windows).map(w => [w.id, w.tabIds]);
    assert.deepEqual(after.find(([id]) => id === "w2"), undefined, `w2 closed: ${JSON.stringify(after)}`);
    assert.ok(after.find(([id]) => id === "w1")[1].includes("m1"), `m1 in w1: ${JSON.stringify(after)}`);
    const native = await untilSnapshot("native drop ownership", (state) => !state.windows.some((w) => w.id === "w2") && state.windows.some((w) => w.id === "w1" && w.tabIds.includes("m1")) && state.tabs.some((t) => t.id === "m1" && t.windowId === "w1"));
    assert.equal(native.windows.find((w) => w.id === "w1")?.tabIds.includes("m1"), true, "native w1 owns m1");
    await sleep(800);
    assert.deepEqual(await strips(), [browser], "the same live tab, not a new one");
    const targetsAfter = await movingTargets();
    rep.log({ movingTargetBefore: original.id, movingTargetsAfter: targetsAfter.map(({ id }) => id) });
    const targetAfter = targetsAfter.find(({ id }) => id === original.id);
    assert.ok(targetAfter, "the move kept m1's DevTools target");
    const cdp = await devtools(targetAfter);
    try {
      assert.equal(await cdp.eval("window.transferNonce"), original.nonce, "the move kept the same live document");
    } finally {
      cdp.close();
    }
    await saveInProcess("after-drop-w1", "w1");
  });

  await check("a window's last tab dropped onto another window: the emptied window goes at once, the page shows at once", async () => {
    assert.ok(drop?.samples?.length > 20, "native trace sampled the drop");
    const { frames, w1, samples, transferStartedAt } = drop;
    assert.ok(Number.isFinite(transferStartedAt), "native drag transferred the tab");
    assert.ok(samples[0].sourceVisible && samples[0].sourceDrawn, "the source starts visible with its live page");
    const gone = samples.findIndex((frame) => !frame.sourceVisible);
    assert.ok(gone > 0, "the original AppKit window went away");
    assert.ok(samples.slice(0, gone).every((frame) => frame.sourceDrawn && frame.sourceAlpha >= 0.99), "the source stayed drawn and opaque until it closed");
    const moved = samples.findIndex((frame) => frame.top === "m1" && frame.topDrawn);
    assert.ok(moved >= 0, "the moved page drew on top in the destination");
    const closedAfter = (samples[gone].uptime - transferStartedAt) * 1000;
    const shownAfter = (samples[moved].uptime - samples[gone].uptime) * 1000;
    rep.log(`source hidden ${closedAfter.toFixed(0)} ms after the native drop; transferred page drawn ${shownAfter.toFixed(0)} ms from source close`);
    assert.ok(closedAfter >= 0 && closedAfter <= 150, "the original window closes immediately on the native drop");
    assert.ok(shownAfter <= 250, "the moved page draws within the page hold interval");
    assert.ok(samples.every((frame) => frame.topDrawn && ["b1", "m1"].includes(frame.top)), "the destination keeps showing a drawn page throughout the transfer");
    if (!frames) return;
    const page = regionOf(w1, frames, { left: 240, top: 80, right: 24, bottom: 24 });
    const pages = frames.map((f) => crop(f, page));
    const blank = pages.filter((c) => sd(c) < 3);
    if (blank.length > 1) dump("dropped-page", pages.filter((c, i) => pages.slice(Math.max(0, i - 1), i + 2).some((n) => sd(n) < 3)), page);
    assert.ok(blank.length <= 1, `${blank.length} frames of w1's page blank`);
  });
} finally {
  await app?.quit();
  server.close();
  if (!keep) rmSync(data, { recursive: true, force: true });
  else rep.say(`data: ${data}`);
}
process.exit(rep.summary() ? 0 : 1);
