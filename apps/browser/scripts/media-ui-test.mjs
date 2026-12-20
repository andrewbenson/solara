import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { inflateSync } from "node:zlib";
import { launch, reporter, screenLocked, screenLockedPending, session, sleep } from "../../../scripts/lib/instance.mjs";
import { fixturePage } from "../../../scripts/lib/fixture-html.mjs";
import { mediaPickerFrames } from "./lib/media-picker-frames.mjs";

let nativePollDeadline = null;
import { mediaProbe } from "../../../scripts/lib/media-probe.mjs";
import { pageProbe } from "../../../scripts/lib/page-probe.mjs";

const acceptSnapshot = async (deadline, accept, ...args) => {
  const previous = nativePollDeadline;
  nativePollDeadline = previous === null ? deadline : Math.min(previous, deadline);
  try {
    return await accept(...args);
  } finally {
    nativePollDeadline = previous;
  }
};

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg || args.some((arg) => arg.startsWith("--") && !["--shell", "--prompts", "--keep-data"].includes(arg))) {
  console.error(`usage: node media-ui-test.mjs <Debug Solara.app> [--shell | --prompts] [--keep-data]

The media controls on a local tone page: the sidebar player shows for a playing tab that isn't shown, its play
button pauses and plays, Close and Pause hides it and pauses without moving to the tab, a new play brings it back, Back
to Tab shows the tab and ends the player; the pinned tab's hover player scrolls a long title and ticks its time; the
CLI pill appears and hides while the toolbar slides. Cast and share pickers open at the expected size
and answer their buttons. Use --prompts for the capture fixtures.`);

  process.exit(2);
}
const shell = true;
const prompts = args.includes("--prompts");
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-media-ui-"));
const data = join(scratch, "data");
const rep = reporter(join(scratch, "media-ui-test.log"), { name: `media-ui-test${prompts ? " --prompts" : shell ? " --shell" : ""}` });

const LONG_TITLE = "A very long fixture track title that has to scroll in the hover player";
const tone = (() => {
  const rate = 8000;
  const n = rate * 120;
  const wav = Buffer.alloc(44 + n * 2);
  wav.write("RIFF", 0); wav.writeUInt32LE(36 + n * 2, 4); wav.write("WAVEfmt ", 8); wav.writeUInt32LE(16, 16);
  wav.writeUInt16LE(1, 20); wav.writeUInt16LE(1, 22); wav.writeUInt32LE(rate, 24); wav.writeUInt32LE(rate * 2, 28);
  wav.writeUInt16LE(2, 32); wav.writeUInt16LE(16, 34); wav.write("data", 36); wav.writeUInt32LE(n * 2, 40);
  for (let i = 0; i < n; i++) wav.writeInt16LE(Math.round(Math.sin((2 * Math.PI * 440 * i) / rate) * 33), 44 + i * 2);
  return wav;
})();
const server = createServer((req, res) => {
  if (req.url === "/tone.wav") {
    res.writeHead(200, { "content-type": "audio/wav", "content-length": String(tone.length) });
    return res.end(tone);
  }
  const name = req.url.slice(1) || "root";
  res.writeHead(200, { "content-type": "text/html" });
  if (name === "player")
    return res.end(`<!doctype html><title>Player</title><link rel="icon" href="data:,"><audio id="tone" src="/tone.wav" loop></audio>
<script>navigator.mediaSession.metadata = new MediaMetadata({ title: ${JSON.stringify(LONG_TITLE)}, artist: "Fixture Artist" });</script>`);
  res.end(fixturePage(name));
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const url = (name) => `http://127.0.0.1:${server.address().port}/${name}`;
const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "p" } }],
  tabs: [{ id: "p", url: url("player"), title: "Player", pinned: true, pinnedUrl: url("player") }, { id: "b", url: url("b"), title: "B" }],
  settings: { sidebarWidth: 190, sidebarMediaControls: true, warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false, searchSuggestions: false },
});

let app;
const media = () => mediaProbe(app, "w1", nativePollDeadline === null ? 5000 : 1000);
const drive = (...args) => media().drive(...args);
const settle = sleep;
const probe = (kind) => media().rows(kind);
const nativeOnly = async () => assert.equal((await app.probe("storeUnavailable.state")).reactNativeStarted, false);
const hover = (p) => media().hover("w1", p);
const click = (p) => media().click("w1", p);
const indicator = (shown) => drive("mediaIndicator", { shown });
const overlays = async () => JSON.parse((await media().surfaces()).panes);

const centre = (f) => [Math.round(f[0] + f[2] / 2), Math.round(f[1] + f[3] / 2)];

const playerShown = () => probe("media.sidebarPlayer").then((rows) => rows.length);
const firstRow = (kind) => probe(kind).then((rows) => rows[0] || null);
const playerSession = () => probe("media.nowPlaying").then((rows) => rows.find((row) => row.tabId === "p"));
const placement = (kind) => overlays().then((d) => ({ top: d.top, inCard: d.inCard, entry: Object.values(d.tabs).map((t) => t[kind]).find(Boolean) ?? null }));
const run = async (body) => {
  if (nativePollDeadline !== null && nativePollDeadline - Date.now() < 1000) throw new Error("native comparison has less than 1000 ms left");
  return body(await media().workspace());
};

const until = async (what, body, ms = 8000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    last = await run(body).catch((e) => ({ error: String(e.message ?? e) }));
    if (last && !last.error) return last;
    await sleep(150);
  }
  throw new Error(`${what}: never true (last ${JSON.stringify(last)})`);
};
const untilSnapshot = async (what, accept, ms = 5000, windowId = "w1") => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    if (!app.alive) throw new Error(`${what}: app exited`);
    if (Math.min(end, nativePollDeadline ?? Infinity) - Date.now() < 1000) break;
    last = await app.snapshot({ windowId, fields: ["windows.media", "windows.mediaKinds", "windows.paneOverlays", "windows.hoverCard", "windows.selectedTabId", "windows.contentFrame"] }, { timeout: 1000 }).catch((error) => ({ error: error.message }));
    assert.ok(Buffer.byteLength(JSON.stringify(last)) + 256 < 64 * 1024, "native snapshot reply exceeds 64 KiB");
    if (Date.now() < end && !last.error && last.consistent && await acceptSnapshot(end, accept, last.windows.find((w) => w.id === windowId), last) && Date.now() < end) return last;
    await sleep(100);
  }
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};
const nearRect = (a, b) => Array.isArray(a) && Array.isArray(b) && a.length === b.length && a.every((v, i) => Number.isFinite(v) && Number.isFinite(b[i]) && Math.abs(v - b[i]) <= 0.5);
const mediaRow = (window, kind) => window?.media?.[kind]?.[0];
const selected = (state) => state.windows.find((w) => w.id === "w1")?.selectedTabId;

const sameMediaRows = (native, js, what) => {
  assert.equal(native?.length, js.length, `${what} row count`);
  for (let i = 0; i < js.length; i++) {
    const ours = native[i], theirs = js[i];
    for (const key of ["frame", "card"]) if (key in theirs) assert.ok(nearRect(ours[key], theirs[key]), `${what} ${key}`);
    for (const [key, frame] of Object.entries(theirs.frames ?? {})) assert.ok(nearRect(ours.frames?.[key], frame), `${what} ${key} frame`);
    for (const key of ["stopClipped", "shown", "corners", "artwork", "selected", "primary", "hovered", "labels"])
      if (key in theirs) assert.deepEqual(ours[key], theirs[key], `${what} ${key}`);
    for (const key of ["height", "titleOverflow", "artistOverflow"])
      if (key in theirs) assert.ok(Number.isFinite(ours[key]) && Math.abs(ours[key] - theirs[key]) <= 0.5, `${what} ${key}`);
  }
};
const readMedia = (kind) => run(async (state) => { return probe(kind); });
const crossCheckMedia = async (what, kind, rows, windowId = "w1", read = null) => {
  const state = await untilSnapshot(what, async (window) => {
    const live = read ? await read() : await readMedia(kind);
    try {
      sameMediaRows(window?.media?.[kind], live, what);
      sameMediaRows(window?.media?.[kind], rows, what);
      return true;
    } catch {
      return false;
    }
  }, 5000, windowId);
  sameMediaRows(state.windows.find((w) => w.id === windowId).media[kind], rows, what);
  return state;
};

function readPng(path) {
  const buf = readFileSync(path);
  assert.deepEqual(buf.subarray(0, 8), Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), "PNG signature");
  let width = 0, height = 0, channels = 0;
  const idat = [];
  for (let at = 8; at < buf.length; ) {
    const length = buf.readUInt32BE(at), type = buf.toString("ascii", at + 4, at + 8);
    assert.ok(at + 12 + length <= buf.length, "PNG chunk bounds");
    if (type === "IHDR") {
      width = buf.readUInt32BE(at + 8);
      height = buf.readUInt32BE(at + 12);
      channels = { 2: 3, 6: 4 }[buf[at + 17]];
      assert.equal(buf[at + 16], 8, "PNG bit depth");
      assert.equal(buf[at + 20], 0, "noninterlaced PNG");
    } else if (type === "IDAT") idat.push(buf.subarray(at + 8, at + 8 + length));
    at += 12 + length;
  }
  assert.ok(width > 0 && height > 0 && channels, "RGB or RGBA PNG dimensions");
  const stride = width * channels;
  const raw = inflateSync(Buffer.concat(idat));
  assert.equal(raw.length, (stride + 1) * height, "PNG scanline size");
  const data = Buffer.alloc(stride * height);
  for (let y = 0; y < height; y++) {
    const filter = raw[y * (stride + 1)];
    assert.ok(filter <= 4, "PNG scanline filter");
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

function controlInk(image, frame, scale) {
  assert.ok(frame?.length === 4 && frame.every(Number.isFinite), "control frame");
  const [x, y, width, height] = frame;
  const left = Math.ceil((x + 2) * scale), top = Math.ceil((y + 2) * scale);
  const right = Math.floor((x + width - 2) * scale), bottom = Math.floor((y + height - 2) * scale);
  assert.ok(left >= 0 && top >= 0 && right <= image.width && bottom <= image.height && right > left && bottom > top, "control inside capture");
  const colors = new Map();
  for (let py = top; py < bottom; py++) for (let px = left; px < right; px++) {
    const at = (py * image.width + px) * image.channels;
    const color = Array.from(image.data.subarray(at, at + image.channels)).join(",");
    colors.set(color, (colors.get(color) ?? 0) + 1);
  }
  const background = [...colors].sort((a, b) => b[1] - a[1])[0][0].split(",").map(Number);
  let ink = 0;
  for (const [color, count] of colors) if (color.split(",").some((v, i) => Math.abs(Number(v) - background[i]) > 8)) ink += count;
  assert.ok(ink > 0, `control has no non-background ink: ${JSON.stringify(frame)}`);
  return ink;
}

const capturePlayerInk = async (state) => {
  const window = state.windows.find((w) => w.id === "w1");
  const row = mediaRow(window, "media.sidebarPlayer");
  assert.equal(row.corners, true, "corner controls are visible for capture");
  const capture = await app.probe("view.capture", { windowId: "w1" }, { timeout: 20000 });
  assert.match(capture.artifact, /^\.solara-probe-window-[a-f0-9-]+\.png$/);
  assert.ok(Number.isFinite(capture.scale) && capture.scale > 0, "capture scale");
  const image = readPng(join(app.data, capture.artifact));
  assert.deepEqual([image.width, image.height], [capture.width, capture.height], "decoded capture size");
  assert.deepEqual([image.width, image.height], [window.contentFrame.width, window.contentFrame.height].map((v) => Math.trunc(v * capture.scale)), "window content capture size");
  const ink = {};
  for (const name of ["play", "art", "seek", "title", "close", "mute"]) ink[name] = controlInk(image, row.frames[name], capture.scale);
  return { artifact: capture.artifact, scale: capture.scale, ink };
};

const inPage = async (expression) => {
  const page = await app.page(url("player"));
  try {
    return await page.eval(expression, { userGesture: true });
  } finally {
    page.close();
  }
};
const paused = async () => (await inPage("document.getElementById('tone').paused")) === true;
const pressPlayer = async (control) => {

  return run(async (state) => { return firstRow("media.sidebarPlayer").then((row) => { if (!row) throw new Error("no native player"); return click(centre(row.frames[control])); }).then(() => true); });
};

try {
  app = await launch(resolve(appArg), {
    data, fresh: true, session: fixture, onboarded: true, probe: true,
    env: { SOLARA_ALLOW_AUDIO: "1", SOLARA_NATIVE_SHELL: "1", SOLARA_SHELL_PANES: "1",
      SOLARA_NATIVE_PAGES_POOL: "1", SOLARA_TAB_POOL: "1" },
    switches: "--disable-audio-output --autoplay-policy=no-user-gesture-required --disable-media-route-providers-for-test",

  });
  await pageProbe(app).waitForWindows("w1");
  if (prompts && process.env.SOLARA_NATIVE_WINDOW_LAYOUT === "1") await rep.check("native-window-layout", async () => {
    const state = await until("native window layout", async (state) => { return drive("shellGeometry").then((state) => state?.nativeLayout ? state : { error: state?.legacyLayoutReason ?? "native window layout unavailable" }); });
    return { nativeLayout: state.nativeLayout };
  });

  await rep.check("native-kinds", async () => {
    const kinds = await run(async (state) => { return (await media().surfaces()).kinds; });
    const want = ["media.cliPill", "media.tabBadge", "media.sharePicker"];
    for (const kind of ["media.hoverPlayer", "media.sidebarPlayer"]) assert.ok(!kinds.includes(kind), `stale hosted player kind ${kind}`);
    const have = want.filter((k) => kinds.includes(k));
    if (have.length !== want.length) throw new Error(`native kinds missing: ${JSON.stringify(kinds)}`);
    await untilSnapshot("registered native media kinds", async (window) => {
      const live = await run(async (state) => { return (await media().surfaces()).kinds; });
      return !!window && want.every((kind) => window.mediaKinds.includes(kind) === live.includes(kind) && live.includes(kind) === kinds.includes(kind));
    });
    for (const kind of ["media.sidebarPlayer", "media.hoverPlayer", "media.cliPill", "media.castPicker", "media.sharePicker", "media.shareBar", "littleSolara.bar"]) {
      const rows = await run(async (state) => { return probe(kind); });
      await crossCheckMedia(`${kind} initial rows`, kind, rows);
    }
    return { kinds: have };
  });

  const share = (operation, args = {}) => drive("mediaCapture", { operation, tabId: "b", ...args });
  const pendingShare = async () => !(await share("state")).pending.b;
  const fixtureShare = (request) => async () => (await share("request", { json: JSON.stringify(request) })).ok;
  const fixtureBar = (target) => async () => (await share("bar", { target })).ok;

  const showCaptureTab = async () => {
    await run(async (state) => { await media().switchTab("b"); return true; });
    await until("picker tab selected", async (state) => { return state.windows.w1.activeTabIds[state.windows.w1.profileId] === "b"; });
    const page = await app.page(url("b"), { timeout: 5000 });
    try {
      await page.eval(`document.readyState === "complete" || new Promise((done) => addEventListener("load", () => done(true), { once: true }))`, { timeout: 5000 });
    } finally {
      page.close();
    }
    if (prompts) await until("pooled capture tab placed", async () => !!(await drive("shellGeometry")).split?.overlays?.b, 5000);
  };
  if (prompts) await rep.check("share-picker-escape-at-launch", async () => {
    const request = { id: "share-at-launch", origin: "https://meet.test", frameOrigin: null, audio: { tab: true, screen: false, window: null },
      sources: [{ id: "screen:fixture", kind: "screen", name: "Fixture Display", width: 1512, height: 982 }] };
    await showCaptureTab();
    await until("capture fixture page ready", fixtureShare(request), 5000);
    try {
      await until("share picker focused", async (state) => { return firstRow("media.sharePicker").then((r) => r && r.opacity > 0.99 && r.focused ? true : null); }, 5000);
      await run(async (state) => { return drive("keyPress", { press: { key: "\u001b", keyCode: 53, modifiers: [], send: true, asKey: true, wait: 30 } }).then(() => true); });
      await until("Escape cancels the first share picker after launch", pendingShare, 3000);
    } finally {
      await share("cancel");
      await media().switchTab("p");
    }
    return true;
  });

  await rep.check("sidebar-player-shows", async () => {
    await until("player page loaded", async (state) => { return state.tabs.p?.title === "Player" && !state.live.p?.isLoading; }, 15000);
    await inPage("document.getElementById('tone').play().then(() => true)");
    await until("session playing", async (state) => { return playerSession().then((row) => row?.playbackState === "playing" && row.controllable); }, 10000);
    await run(async (state) => { await media().switchTab("b"); return true; });
    const count = await until("sidebar player", async (state) => { return playerShown().then((n) => n || null); }, 6000);
    const rows = await run(async (state) => { return probe("media.sidebarPlayer"); });
    await crossCheckMedia("sidebar player rows and labels", "media.sidebarPlayer", rows);
    assert.equal(rows[0].labels.play, "Pause");
    assert.equal(rows[0].labels.close, "Close and Pause");
    assert.equal(rows[0].labels.art, "Back to Tab");
    if (rows[0].height !== 74) throw new Error(`player height ${rows[0].height}, expected 74`);
    await untilSnapshot("sidebar player", async (window) => {
      const live = await run(async (state) => { return probe("media.sidebarPlayer"); });
      const row = mediaRow(window, "media.sidebarPlayer");
      return row?.height === live[0]?.height && row?.height === rows[0].height && Object.keys(rows[0].frames).every((name) => nearRect(row.frames[name], live[0].frames[name]) && nearRect(row.frames[name], rows[0].frames[name]));
    });
    await nativeOnly();
    return { count, height: rows?.[0]?.height };
  });

  await rep.check("play-pause", async () => {
    await pressPlayer("play");
    await until("paused", async (state) => { return playerSession().then((row) => row?.playbackState === "paused"); }, 6000);
    if (!(await paused())) throw new Error("the page kept playing");
    const pausedRows = await run(async (state) => { return probe("media.sidebarPlayer"); });
    await crossCheckMedia("paused player labels", "media.sidebarPlayer", pausedRows);
    assert.equal(pausedRows[0].labels.play, "Play");
    await pressPlayer("play");
    await until("playing", async (state) => { return playerSession().then((row) => row?.playbackState === "playing"); }, 6000);
    const playingRows = await run(async (state) => { return probe("media.sidebarPlayer"); });
    await crossCheckMedia("playing player labels", "media.sidebarPlayer", playingRows);
    assert.equal(playingRows[0].labels.play, "Pause");
    return { paused: await paused() };
  });

  await rep.check("close-pauses", async () => {
    await run(async (state) => { return firstRow("media.sidebarPlayer").then((row) => hover(centre(row.frames.title))).then(() => true); });
    await until("corner buttons on hover", async (state) => { return firstRow("media.sidebarPlayer").then((row) => row?.corners || null); }, 3000);
    const rows = await run(async (state) => { return probe("media.sidebarPlayer"); });
    assert.equal(rows[0].corners, true);
    const state = await crossCheckMedia("hovered sidebar player rows", "media.sidebarPlayer", rows);
    const capture = await capturePlayerInk(state);
    await pressPlayer("close");
    await until("player gone", async (state) => { return playerShown().then((n) => n === 0); }, 4000);
    await sleep(500);
    const still = { paused: await paused(), shown: await run(async (state) => { return state.windows.w1.activeTabIds[state.windows.w1.profileId]; }) };
    if (!still.paused) throw new Error("closing the player left the video playing");
    if (still.shown !== "b") throw new Error(`closing the player moved to tab ${still.shown}`);
    await untilSnapshot("player closes without switching", async (window, state) =>
      selected(state) === await run(async (state) => { return state.windows.w1.activeTabIds[state.windows.w1.profileId]; }) && selected(state) === still.shown && window.media["media.sidebarPlayer"].length === 0);
    return { ...still, capture };
  });

  await rep.check("new-play-brings-it-back", async () => {
    await inPage("document.getElementById('tone').pause(), true");
    await until("paused", async (state) => { return playerSession().then((row) => row?.playbackState === "paused"); }, 6000);
    await inPage("document.getElementById('tone').play().then(() => true)");
    const count = await until("player again", async (state) => { return playerShown().then((n) => n || null); }, 6000);
    await untilSnapshot("player returns", async (window) => window?.media?.["media.sidebarPlayer"]?.length === await run(async (state) => { return playerShown().then((n) => n || null); }) && window?.media?.["media.sidebarPlayer"]?.length === count);
    return count;
  });

  await rep.check("back-to-tab", async () => {
    await pressPlayer("art");
    await until("tab shown", async (state) => { return state.windows.w1.activeTabIds[state.windows.w1.profileId] === "p"; }, 4000);
    await until("player ends", async (state) => { return playerShown().then((n) => n === 0); }, 4000);
    await untilSnapshot("back to playing tab", (window, state) => selected(state) === "p" &&
      window.media["media.sidebarPlayer"].length === 0);
    return { paused: await paused() };
  });

  if (screenLocked()) rep.record("hover-player", { skip: screenLockedPending });
  else await rep.check("hover-player", async () => {
    await run(async (state) => { await media().switchTab("b"); return true; });
    const row = await until("pinned tab anchor", async () => {
      const sidebar = JSON.parse((await drive("bookmarkSurfaces")).sidebar);
      const item = sidebar?.items.find((item) => item.tabIds?.includes("p"));
      return item && { x: item.x, y: item.y, width: item.w, height: item.h };
    }, 3000);
    await run(async (state) => { return hover([Math.round(row.x + row.width / 2), Math.round(row.y + row.height / 2)]); });

    const deadline = Date.now() + 3000;
    let first;
    do {
      first = await firstRow("media.hoverPlayer");
      if (!first) await sleep(16);
    } while (!first && Date.now() < deadline);
    assert.ok(first, "native hover player");
    const card = async () => JSON.parse((await media().surfaces()).hover);
    if (shell) {
      const shownCard = await until("the native column's hover player", async (state) => { return card().then((c) => c && c.kind === "player" && c.phase === "shown" ? c : null); }, 3000);
      await nativeOnly();
      await untilSnapshot("sidebar hover player card", async (window) => {
        const live = await run(async (state) => { return card().then((c) => c && c.kind === "player" && c.phase === "shown" ? c : null); });
        return window?.hoverCard?.kind === live?.kind && nearRect(window?.hoverCard?.frame, live?.frame)
          && window?.hoverCard?.kind === shownCard.kind && nearRect(window.hoverCard.frame, shownCard.frame);
      });
      const rows = await run(async (state) => { return probe("media.hoverPlayer"); });
      assert.ok(rows.length > 0, "native column hover player rows");
      await crossCheckMedia("native column hover player rows and labels", "media.hoverPlayer", rows);
      assert.equal(rows[0].labels.play, "Pause");
    }
    await crossCheckMedia("hover player initial rows and labels", "media.hoverPlayer", [first]);
    assert.equal(first.labels.play, "Pause");
    if (!(first.titleOverflow > 0)) throw new Error(`the long title doesn't overflow: ${JSON.stringify(first)}`);
    await sleep(2600);
    const later = (await run(async (state) => { return probe("media.hoverPlayer"); }))[0];
    await crossCheckMedia("hover player later rows and labels", "media.hoverPlayer", [later]);
    const max = Math.max(later.titleOverflow, later.artistOverflow);
    const expected = Math.max(0, Math.min(1, ((later.t - first.t - 1.5) * 30) / max));
    if (!(Math.abs(later.marquee - expected) <= 0.1)) throw new Error(`marquee at ${later.marquee}, expected near ${expected}`);
    if (!/^\d+:\d\d$/.test(first.elapsed) || !/^\d+:\d\d$/.test(later.elapsed) || later.elapsed === first.elapsed) throw new Error(`time stood still at ${later.elapsed}`);
    await untilSnapshot("hover player marquee", async (window) => {
      const live = (await run(async (state) => { return probe("media.hoverPlayer"); }))[0];
      const row = mediaRow(window, "media.hoverPlayer");
      return row?.titleOverflow === live?.titleOverflow && row?.titleOverflow === later.titleOverflow && row.elapsed >= first.elapsed
        && Math.abs(row.marquee - live.marquee) <= 0.1 && Math.abs(row.marquee - later.marquee) <= 0.1;
    });
    await drive("mediaHoverEnd");
    await until("hover player gone", async (state) => { return firstRow("media.hoverPlayer").then((r) => !r); }, 3000);
    if (shell) await until("hover player card hidden", async (state) => { return card().then((c) => !c || c.phase === "hidden"); }, 3000);
    await sleep(300);
    if (await paused()) throw new Error("hiding the hover player paused playback");
    const after = await run(async (state) => { return state.windows.w1.activeTabIds[state.windows.w1.profileId]; });
    if (after !== "b") throw new Error(`hiding the hover player moved to tab ${after}`);
    return { overflow: later.titleOverflow, marquee: later.marquee, expected, elapsed: [first.elapsed, later.elapsed] };
  });

  const inPane = async (kind, entry) => {
    if (!shell) return null;
    const where = await placement(entry);
    if (!where.entry) throw new Error(`no ${entry} in the pane overlays: ${JSON.stringify(where)}`);
    if (!where.top || !where.inCard) throw new Error(`the overlay container is not the card's top child: ${JSON.stringify(where)}`);
    await nativeOnly();
    await untilSnapshot(`${entry} pane placement`, async (window) => {
      const live = await placement(entry);
      const pane = window?.paneOverlays;
      const nativeEntry = pane && Object.values(pane.tabs ?? {}).map((tab) => tab[entry]).find(Boolean);
      return pane?.top === live.top && pane?.inCard === live.inCard && pane?.top === where.top && pane?.inCard === where.inCard && nativeEntry &&
        nearRect(nativeEntry.frame, live.entry?.frame) && nearRect(nativeEntry.frame, where.entry.frame);
    });
    return { inCard: true };
  };
  await rep.check("cli-pill-timing", async () => {

    const samples = await run(async () => {
      const out = [];
      const sample = (until) => performance.now() >= until ? Promise.resolve() : firstRow("media.cliPill").then((row) => { if (row) out.push(row); return settle(16); }).then(() => sample(until));
      await indicator(true);
      await sample(performance.now() + 260);
      await indicator(false);
      await sample(performance.now() + 320);
      return out;
    });
    const on = samples.filter((s) => s.shown);
    const off = samples.filter((s) => !s.shown);
    if (!on.length || !off.length) throw new Error(`no samples: ${JSON.stringify(samples.slice(0, 3))}`);
    const peak = Math.max(...on.map((s) => s.opacity));
    if (peak < 0.99) throw new Error(`never fully shown: ${peak}`);
    if (off.at(-1).opacity > 0.01) throw new Error(`still visible 320 ms after hiding: ${off.at(-1).opacity}`);
    if (on[0].opacity > 0.9) throw new Error(`appeared at once instead of animating in: ${on[0].opacity}`);
    const left = await run(async (state) => { return settle(100).then(() => firstRow("media.cliPill")) });
    if (left) throw new Error(`a hidden pill stays mounted: ${JSON.stringify(left)}`);
    await untilSnapshot("CLI pill unmounted", (window) => window?.media?.["media.cliPill"]?.length === 0);
    await run(async (state) => { return indicator(true).then(() => true); });
    try {
      const pill = await until("CLI pill row at rest", async (state) => { return firstRow("media.cliPill").then((r) => r && r.opacity > 0.99 ? r : null); }, 3000);
      await crossCheckMedia("CLI pill rows and labels at rest", "media.cliPill", [pill]);
      assert.equal(pill.shown, true);
      assert.equal(pill.stopClipped, false);
      assert.equal(pill.labels.stop, "Stop");
    } finally {
      await run(async (state) => { return indicator(false).then(() => true); });
      await sleep(320);
    }
    const pane = await (async () => {
      if (!shell) return null;
      await run(async (state) => { return indicator(true).then(() => true); });
      try {
        const where = await inPane("media.cliPill", "cliPill");
        await nativeOnly();
        return where;
      } finally {
        await run(async (state) => { return indicator(false).then(() => true); });
      }
    })();
    return { samples: samples.length, frame: on.at(-1).frame, peak, pane };
  });
  await rep.check("cli-pill-auto-hide", async () => {

    await drive("barSettings", { values: { hideToolbarWhileScrolling: true } });
    await indicator(true);
    try {
      await until("pill shown", async (state) => { return firstRow("media.cliPill").then((r) => r && r.opacity > 0.99 ? r : null); }, 3000);
      await sleep(600);
      const pill = await run(async (state) => { return firstRow("media.cliPill"); });
      await crossCheckMedia("CLI pill before toolbar slide", "media.cliPill", [pill]);
      const rest = pill.frame;
      await untilSnapshot("CLI pill frame", async (window) => {
        const live = await run(async (state) => { return firstRow("media.cliPill"); });
        const row = mediaRow(window, "media.cliPill");
        return row?.opacity > 0.99 && nearRect(row.frame, live?.frame) && nearRect(row.frame, rest);
      });
      const frames = [];
      const top = async () => (await drive("drawnPages")).views.find((v) => v.found && v.alpha > 0)?.y;
      const tops = [await top()];
      for (const direction of ["down", "up"]) {
        const w = (await media().workspace()).windows.w1;
        await drive("mediaScroll", { tabId: w.activeTabIds[w.profileId], direction });
        for (const until = performance.now() + 700; performance.now() < until; await sleep(8))
          frames.push((await firstRow("media.cliPill")).frame);
        tops.push(await top());
      }

      if (!prompts && (!(tops[1] < tops[0]) || tops[2] !== tops[0])) throw new Error(`the toolbar never hid and came back: page tops ${JSON.stringify(tops)}`);
      const off = frames.filter((f) => !nearRect(f, rest));
      if (off.length) throw new Error(`the pill moved off ${JSON.stringify(rest)} while the toolbar slid: ${JSON.stringify(off.slice(0, 5))}`);
      const slid = await run(async (state) => { return overlays().then((d) => d.tabs[state.windows.w1.activeTabIds[state.windows.w1.profileId]].cliPill.frame); });
      const tabId = await run(async (state) => { return state.windows.w1.activeTabIds[state.windows.w1.profileId]; });
      await untilSnapshot("CLI pill slot after toolbar slide", async (window) => {
        const live = await run(async (state) => { return overlays().then((d) => d.tabs[state.windows.w1.activeTabIds[state.windows.w1.profileId]].cliPill.frame); });
        return nearRect(window?.paneOverlays?.tabs?.[tabId]?.cliPill?.frame, live)
          && nearRect(window?.paneOverlays?.tabs?.[tabId]?.cliPill?.frame, slid);
      });
      return { rest, samples: frames.length, pageTops: tops, slot: slid };
    } finally {
    await drive("barSettings", { values: { hideToolbarWhileScrolling: false } });
    await indicator(false);
      await sleep(400);
    }
  });
  await showCaptureTab();
  const pickerWindow = await untilSnapshot("picker window geometry", (window) => window?.contentFrame?.width > 0);
  const pickerFrames = mediaPickerFrames(pickerWindow.windows.find((window) => window.id === "w1").contentFrame.width);
  const sameRect = (what, rect, want) => {
    if (!nearRect(rect, want)) throw new Error(`${what} popover at ${JSON.stringify(rect)}, expected ${JSON.stringify(want)}`);
  };
  const staysUp = async (kind) => {
    const gaps = await run(async (state) => { const out = [];
      const sample = (until) => performance.now() >= until ? Promise.resolve() : firstRow(kind).then((r) => { if (!r) out.push(Math.round(performance.now())); return settle(50); }).then(() => sample(until));
      return sample(performance.now() + 2700).then(() => out); }, 10000);
    if (gaps.length) throw new Error(`${kind} went missing ${gaps.length} times in its first 2.7 s`);
    return true;
  };
  const openPopover = async (kind, open) => {

    const samples = await run(async (state) => { const out = [];
      const sample = (until) => performance.now() >= until ? Promise.resolve() : firstRow(kind).then((r) => { if (r) out.push(r); return settle(8); }).then(() => sample(until));
      const opened = open();
      return Promise.resolve(opened).then(() => sample(performance.now() + 400)).then(() => out); }, 10000);
    const last = samples.at(-1);
    if (!last) throw new Error("no native popover");
    const moving = samples.filter((r) => r.opacity > 0.02 && r.opacity < 0.98);
    if (!moving.length) throw new Error(`the popover never animated in: ${JSON.stringify(samples.map((r) => r.opacity))}`);
    const hidden = samples.filter((r) => r.opacity <= 0.02);
    const shownAt = Math.min(...moving.map((r) => r.t));
    const span = Math.max(...moving.map((r) => r.t)) - (hidden.length ? Math.max(...hidden.map((r) => r.t)) : shownAt);
    const delay = shownAt - samples[0].t;
    if (span > 0.17) throw new Error(`open took ${span}s, RN's is 0.15: ${JSON.stringify(samples.map((r) => [Math.round((r.t - samples[0].t) * 1000), r.opacity, r.progress, r.height]))}`);
    if (delay > 0.05) throw new Error(`the popover waited ${delay}s before animating: ${JSON.stringify(samples.map((r) => [r.t - samples[0].t, r.opacity, r.height]))}`);
    for (const r of moving) {
      if (Math.abs(r.opacity - r.progress) > 0.08) throw new Error(`opacity ${r.opacity} at progress ${r.progress}`);
    }
    if (last.opacity < 0.999) throw new Error(`popover still at ${last.opacity} after 400 ms`);
    await crossCheckMedia(`${kind} rows and labels at rest`, kind, [last]);
    return { rect: last.card, frames: last.frames, height: last.height, labels: last.labels, animatedSamples: moving.length };
  };
  const CAST_SINKS = [
    { id: "s1", name: "Living Room", state: "available", routeId: "", modes: 1, icon: 0, status: "", issue: "" },
    { id: "s2", name: "Kitchen Speaker", state: "connected", routeId: "r2", modes: 1, icon: 2, status: "Casting Player", issue: "" },
  ];
  const castFixture = async (tabId = "b") => (await drive("mediaCast", { tabId, json: JSON.stringify(CAST_SINKS) })).ok;
  const castState = async () => JSON.parse((await drive("mediaCast")).json);
  await rep.check("cast-picker", async () => {
    const opened = await openPopover("media.castPicker", async () => assert.ok(await castFixture(), "native Cast fixture has a Chromium page"));
    sameRect("cast", opened.rect, pickerFrames.cast);
    assert.equal(opened.labels.done, "Done");
    assert.equal(opened.labels.stop1, "Stop");
    await untilSnapshot("cast picker card", async (window) => {
      const live = (await readMedia("media.castPicker"))[0];
      const row = mediaRow(window, "media.castPicker");
      return row?.opacity > 0.99 && nearRect(row.card, live?.card) && nearRect(row.card, opened.rect) &&
        Object.keys(opened.frames).every((name) => nearRect(row.frames[name], live.frames[name]) && nearRect(row.frames[name], opened.frames[name]));
    });
    const out = { rect: opened.rect, samples: opened.animatedSamples, pane: await inPane("media.castPicker", "castPicker") };
    if (shell) out.staysUp = await staysUp("media.castPicker");
    const state = () => run(async (state) => { return castState(); });
    await run(async (state) => { return firstRow("media.castPicker").then((r) => click(centre(r.frames.done))).then(() => true); });
    assert.equal((await state()).dialogs.b, undefined);
    await castFixture();
    await until("native Cast fixture reopened", async (state) => { return firstRow("media.castPicker").then((r) => r?.opacity > 0.99); });
    await run(async (state) => { return firstRow("media.castPicker").then((r) => click(centre(r.frames.sink0))).then(() => true); });
    await run(async (state) => { return firstRow("media.castPicker").then((r) => click(centre(r.frames.stop1))).then(() => true); });
    await run(async (state) => { return firstRow("media.castPicker").then((r) => click([Math.round(r.card[0] - 200), Math.round(r.card[1] + 100)])).then(() => true); });
    const after = await state();
    assert.deepEqual(after.fixtureActions, ["close", "start:s1", "stop:r2", "close"]);
    assert.equal(after.dialogs.b, undefined);
    out.actions = after.fixtureActions;
    return out;
  });

  const SHARE = {
    id: "share-fixture", origin: "https://meet.test", frameOrigin: null, audio: { tab: true, screen: false, window: null },
    sources: [
      { id: "screen:fixture", kind: "screen", name: "Fixture Display", width: 1512, height: 982 },
      { id: "window:fixture", kind: "window", name: "Fixture Notes", app: "Notes" },
    ],
  };
  const openShare = fixtureShare(SHARE);
  await rep.check("share-picker", async () => {
    const opened = await openPopover("media.sharePicker", openShare);
    sameRect("share", opened.rect, pickerFrames.share);
    assert.equal(opened.labels.share, "Share");
    assert.equal(opened.labels.cancel, "Cancel");
    await untilSnapshot("share picker card", async (window) => {
      const live = (await readMedia("media.sharePicker"))[0];
      const row = mediaRow(window, "media.sharePicker");
      return row?.opacity > 0.99 && nearRect(row.card, live?.card) && nearRect(row.card, opened.rect) &&
        Object.keys(opened.frames).every((name) => nearRect(row.frames[name], live.frames[name]) && nearRect(row.frames[name], opened.frames[name]));
    });
    const out = { rect: opened.rect, samples: opened.animatedSamples, pane: await inPane("media.sharePicker", "sharePicker") };
    if (shell) out.staysUp = await staysUp("media.sharePicker");
    await run(async (state) => { return firstRow("media.sharePicker").then((r) => click(centre(r.frames["tab:p"]))).then(() => true); });
    const picked = await until("tab selected", async (state) => { return firstRow("media.sharePicker").then((r) => r.selected === "tab:p" ? r : null); }, 3000);
    await crossCheckMedia("share picker selected rows and labels", "media.sharePicker", [picked]);
    out.focused = picked.focused;
    await untilSnapshot("share picker selection", async (window) => {
      const live = (await readMedia("media.sharePicker"))[0];
      const row = mediaRow(window, "media.sharePicker");
      return row?.selected === live?.selected && row?.selected === picked.selected && row.focused === live.focused && row.focused === picked.focused && !!row.frames.audio;
    });
    if (!picked.frames.audio) throw new Error("no tab audio checkbox for a tab");
    if (!picked.focused) throw new Error("the share picker doesn't hold focus for Escape and Enter");
    if (shell) {
      await run(async (state) => { await media().switchTab("p"); return true; });
      await until("share picker off screen", async (state) => { return firstRow("media.sharePicker").then((r) => !r || !r.focused ? true : null); }, 3000);
      await run(async (state) => { await media().switchTab("b"); return true; });
      const back = await until("share picker focused again", async (state) => { return firstRow("media.sharePicker").then((r) => r && r.focused ? r : null); }, 3000);
      out.refocused = back.focused;
      await run(async (state) => { return drive("keyPress", { press: { key: "\u001b", keyCode: 53, modifiers: [], send: true, asKey: true, wait: 30 } }).then(() => true); });
      await until("Escape cancels after the round trip", pendingShare, 3000);
      assert.equal(await run(openShare), true);
      await until("share picker reopened", async (state) => { return firstRow("media.sharePicker").then((r) => r && r.opacity > 0.99 && r.focused ? r : null); }, 3000);
    }
    await run(async (state) => { return firstRow("media.sharePicker").then((r) => click(centre(r.frames.cancel))).then(() => true); });
    await until("share request ends", pendingShare, 3000);
    assert.equal(await run(openShare), true);
    const again = await until("share picker again", async (state) => { return firstRow("media.sharePicker").then((r) => r && r.opacity > 0.99 ? r : null); }, 3000);
    const below = [Math.round(again.card[0] + again.card[2] / 2), Math.round(again.card[1] + again.card[3] + 40)];
    await run(async (state) => { return click(below).then(() => true); });
    await until("share request ends", pendingShare, 3000);
    assert.equal(await run(openShare), true);
    await until("picker focused before Return", async (state) => { return firstRow("media.sharePicker").then((r) => r?.focused && r?.opacity > 0.99); }, 3000);
    await run(async (state) => { return firstRow("media.sharePicker").then((r) => click(centre(r.frames["tab:p"]))).then(() => true); });
    await run(async (state) => { return drive("keyPress", { press: { key: "\r", keyCode: 36, modifiers: [], send: true, asKey: true, wait: 30 } }).then(() => true); });
    await until("Return answers the selected source", pendingShare, 3000);
    return out;
  });
  await rep.check("cli-pill-native-indicator", async () => {
    const set = indicator;
    await set(true);
    try {
      await nativeOnly();
      await until("native indicator is shown", async () => (await firstRow("media.cliPill"))?.shown, 3000);
      await sleep(1500);

      const pill = await until("the native pill shows after settling", async (state) => { return firstRow("media.cliPill").then((r) => r && r.opacity > 0.99 ? r : null); }, 5000);
      if (pill) await crossCheckMedia("native indicator rows after settling", "media.cliPill", [pill]);
      if (pill) await untilSnapshot("native indicator after settling", async (window) => {
        const live = await run(async (state) => { return firstRow("media.cliPill").then((r) => r && r.opacity > 0.99 ? r : null); });
        return nearRect(mediaRow(window, "media.cliPill")?.frame, live?.frame) && nearRect(mediaRow(window, "media.cliPill")?.frame, pill.frame);
      });
      await set(false);
      await until("native indicator is off", async () => !(await firstRow("media.cliPill"))?.shown, 3000);
      return { pill: pill ? pill.frame : null };
    } finally {
      await set(false).catch(() => {});
    }
  });
  const settledShareBar = (title) => async () => (await drive("shellGeometry")).shareBand?.ticking === true
    ? null : firstRow("media.shareBar").then((row) => row?.primary === title ? row : null);

  await rep.check("share-bar-state", async () => {
    await showCaptureTab();
    await until("share bar fixture page ready", fixtureBar("b"), 5000);
    try {
      const shared = await until("share bar primary", settledShareBar("Stop Sharing"), 5000);
      await crossCheckMedia("share bar shared rows and labels", "media.shareBar", [shared]);
      assert.equal(shared.labels.primary, "Stop Sharing");
      assert.equal(shared.labels.dismiss, "Dismiss");
      assert.equal(await run(fixtureBar("p")), true);
      const other = await until("share bar other tab primary", settledShareBar("Share This Tab Instead"), 5000);
      await crossCheckMedia("share bar other tab rows and labels", "media.shareBar", [other]);
      assert.equal(other.labels.primary, "Share This Tab Instead");
      return { shared: shared.primary, other: other.primary };
    } finally {
      await run(fixtureBar(""));
    }
  });
  await rep.check("small-bar-hover-state", async () => {
    const before = await run(async (state) => { return Object.keys(state.windows); });
    await drive("newLittleSolara");
    const id = await until("small window for bar hover", async (state) => { return Object.values(state.windows).find((w) => w.kind === "small" && !before.includes(w.id))?.id ?? null; }, 8000);
    try {
      await drive("closeCommandPanel", { windowId: id });
      const bar = await until("small bar field", async (state) => { return media().rows("littleSolara.bar", id).then((rows) => rows[0]?.frames.field?.[2] > 0 ? rows[0] : null); }, 5000);
      const field = bar.frames.field;
      await run(async (state) => { return drive("pointer", { windowId: id, x: field[0] + field[2] / 2, y: field[1] + field[3] / 2 }).then(() => true); });
      const hovered = await until("small bar hovered", async (state) => { return media().rows("littleSolara.bar", id).then((rows) => rows[0]?.hovered === true ? rows[0] : null); }, 3000);
      await crossCheckMedia("small bar hovered rows", "littleSolara.bar", [hovered], id, async () => [await run(async (state) => { return media().rows("littleSolara.bar", id).then((rows) => rows[0]?.hovered === true ? rows[0] : null); })]);
      await run(async (state) => { return drive("pointer", { windowId: id, x: field[0] + field[2] / 2, y: field[1] + field[3] + 20 }).then(() => true); });
      const left = await until("small bar hover leaves", async (state) => { return media().rows("littleSolara.bar", id).then((rows) => rows[0]?.hovered === false ? rows[0] : null); }, 3000);
      await crossCheckMedia("small bar unhovered rows", "littleSolara.bar", [left], id, async () => [await run(async (state) => { return media().rows("littleSolara.bar", id).then((rows) => rows[0]?.hovered === false ? rows[0] : null); })]);
      return { hovered: hovered.hovered, left: left.hovered };
    } finally {
      await pageProbe(app).closeWindow(id);
      await until("small fixture window closes", async (state) => { return !state.windows[id]; }, 5000);
    }
  });
  await rep.check("cast-picker-page-owners", async () => {
    const opens = async (owner, windowId, tabId) => {
      await until("Chromium lets Swift attach the Cast receipt", async (state) => { return castFixture(tabId); }, 12000);
      await until(`Cast picker in ${owner}`, async (state) => { return media().rows("media.castPicker", windowId).then((rows) => rows[0]?.opacity > 0.99); });
    };
    const closed = (tabId) => until("Cast receipt was retired", async (state) => { return castState().then((s) => !s.dialogs[tabId]); });
    await run(async (state) => { await media().switchTab("b"); return true; });
    const { id: peek } = await drive("openPeek", { tabId: "b", url: url("cast-peek") });
    try {
      await opens("Peek", "w1", peek);
    } finally {
      await run(async (state) => { await drive("peekAction", { operation: "dismiss", tabId: peek }); return true; });
    }
    await closed(peek);
    assert.equal(await run(async (state) => { return state.windows.w1.activeTabIds.default; }), "b");
    for (const options of [{ small: true }, { incognito: true }]) {
      const target = url("cast-other-window");
      const windowId = options.small ? await pageProbe(app).openLittle(target) : (await drive("mediaWindow", { url: target })).id;
      await pageProbe(app).waitForWindows(windowId);
      const tabId = await until("Cast page in the new window", async (state) => { return state.windows[windowId]?.tabIds[0]; });
      try {
        await opens(options.small ? "Little Solara" : "the private window", windowId, tabId);
        assert.deepEqual(await run(async (state) => { return media().rows("media.castPicker", "w1"); }), []);
      } finally {
        await pageProbe(app).closeWindow(windowId);
      }
      await closed(tabId);
    }
    return { peek, littleSolara: true, privateWindow: true };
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
