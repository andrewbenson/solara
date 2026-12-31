import { mediaProbe } from "../../../scripts/lib/media-probe.mjs";
import { pageProbe } from "../../../scripts/lib/page-probe.mjs";
import { escapeHtml } from "../../../scripts/lib/fixture-html.mjs";
import { jsLiteral } from "../../../scripts/lib/evalArgs.mjs";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { fixturePage } from "../../../scripts/lib/fixture-html.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
const keep = args.includes("--keep-data");
const pooled = args.includes("--pool");
const safe = args.includes("--safe");
if (!appArg || args.some((arg) => arg.startsWith("--") && !["--keep-data", "--pool", "--safe"].includes(arg))) {
  console.error(`usage: node media-stack-test.mjs <Debug Solara.app> [--pool] [--safe] [--keep-data]

The sidebar mini player stack across windows: two normal windows in different profiles and a private window. Both
normal windows show the same cross-profile stack, newest first, and each hides only the card for the tab it shows; a
private window shows only private videos. The ✕ on a card in one window pauses its video and removes the card in
every window, and playing it again brings it back. The resting stack peeks the older card 7 pt above the front one;
hovering opens it after 150 ms, rising 82 pt over 280 ms with a 30 ms stagger, and it closes 400 ms after the pointer
leaves; a click on the peeking edge opens it and Escape closes it. Motion is sampled from the cards' presentation
layers and judged at 60 fps. All pages run in the native page pool.`);
  process.exit(2);
}

const FRAME = 1000 / 60;
const scratch = mkdtempSync(join(tmpdir(), "ac-media-stack-"));
const data = join(scratch, "data");
const rep = reporter(join(scratch, "media-stack-test.log"), { name: `media-stack-test${pooled ? " --pool" : ""}` });
const tone = (() => {
  const rate = 8000, seconds = 120, samples = rate * seconds;
  const buf = Buffer.alloc(44 + samples * 2);
  buf.write("RIFF", 0); buf.writeUInt32LE(36 + samples * 2, 4); buf.write("WAVE", 8); buf.write("fmt ", 12);
  buf.writeUInt32LE(16, 16); buf.writeUInt16LE(1, 20); buf.writeUInt16LE(1, 22); buf.writeUInt32LE(rate, 24);
  buf.writeUInt32LE(rate * 2, 28); buf.writeUInt16LE(2, 32); buf.writeUInt16LE(16, 34); buf.write("data", 36); buf.writeUInt32LE(samples * 2, 40);
  for (let i = 0; i < samples; i++) buf.writeInt16LE(Math.round(Math.sin((2 * Math.PI * 440 * i) / rate) * 32), 44 + i * 2);
  return buf;
})();
let clipBytes = null;
const clip = () => {
  const path = join(scratch, "media", "clip.webm");
  if (!existsSync(path)) {
    mkdirSync(join(scratch, "media"), { recursive: true });
    execFileSync("ffmpeg", ["-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi", "-i", "testsrc=size=320x180:rate=30",
      "-f", "lavfi", "-i", "aevalsrc=0.001*sin(2*PI*440*t):s=48000", "-t", "30", "-c:v", "libvpx", "-b:v", "200k", "-c:a", "libopus",
      "-shortest", path], { stdio: "ignore" });
  }
  return (clipBytes ??= readFileSync(path));
};
const server = createServer((req, res) => {
  if (req.url === "/clip.webm") {
    const bytes = clip();
    res.writeHead(200, { "content-type": "video/webm", "content-length": String(bytes.length) });
    return res.end(bytes);
  }
  if (req.url === "/video-v" || req.url === "/video-w") {
    const name = req.url.slice(1);
    res.writeHead(200, { "content-type": "text/html" });
    return res.end(`<!doctype html><title>${escapeHtml(name)}</title><link rel="icon" href="data:,"><video id="v" src="/clip.webm" loop playsinline style="width: 320px; height: 180px"></video>
<script>navigator.mediaSession.metadata = new MediaMetadata({ title: ${jsLiteral(`Track ${name}`)}, artist: "Fixture Artist" });
const v = document.getElementById("v");
v.addEventListener("play", () => { navigator.mediaSession.playbackState = "playing"; });
v.addEventListener("pause", () => { navigator.mediaSession.playbackState = "paused"; });</script>`);
  }
  if (req.url === "/tone.wav") {
    res.writeHead(200, { "content-type": "audio/wav", "content-length": String(tone.length) });
    return res.end(tone);
  }
  const name = req.url.slice(1) || "root";
  res.writeHead(200, { "content-type": "text/html" });
  if (name.startsWith("player-"))
    return res.end(`<!doctype html><title>${escapeHtml(name)}</title><link rel="icon" href="data:,"><audio id="tone" src="/tone.wav" loop></audio>
<script>navigator.mediaSession.metadata = new MediaMetadata({ title: ${jsLiteral(`Track ${name}`)}, artist: "Fixture Artist" });
const tone = document.getElementById("tone");
tone.addEventListener("play", () => { navigator.mediaSession.playbackState = "playing"; });
tone.addEventListener("pause", () => { navigator.mediaSession.playbackState = "paused"; });</script>`);
  res.end(fixturePage(name));
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const url = (name) => `http://127.0.0.1:${server.address().port}/${name}`;
const fixture = session({
  profiles: ["Personal", "Work"],
  windows: [
    { id: "w1", profileId: "default", frame: [80, 80, 1100, 760], activeTabIds: { default: "a2", work: "c" } },
    { id: "w2", profileId: "work", frame: [300, 120, 1000, 700], activeTabIds: { work: "d2" } },
  ],
  tabs: [
    { id: "a", windowId: "w1", profileId: "default", url: url("player-a"), title: "player-a" },
    { id: "a2", windowId: "w1", profileId: "default", url: url("a2"), title: "A2" },
    { id: "c", windowId: "w1", profileId: "work", url: url("player-c"), title: "player-c" },
    { id: "d", windowId: "w2", profileId: "work", url: url("player-d"), title: "player-d" },
    { id: "d2", windowId: "w2", profileId: "work", url: url("d2"), title: "D2" },
    { id: "e", windowId: "w2", profileId: "work", url: url("player-e"), title: "player-e" },
    { id: "v", windowId: "w2", profileId: "work", url: url("video-v"), title: "video-v" },
    { id: "w", windowId: "w2", profileId: "work", url: url("video-w"), title: "video-w" },
  ],
  settings: { sidebarWidth: 220, sidebarMediaControls: true, warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false, searchSuggestions: false },
});

let app;
let media;
const drive = (...args) => media.drive(...args);
const act = (...args) => media.act(...args);
const hover = (...args) => media.hover(...args);
const click = (...args) => media.click(...args);
const settle = sleep;
const rows = async (windowId) => (await media.rows("media.sidebarPlayer", windowId)).filter((row) => !row.leaving);
const heldPiP = (windowId) => media.rows("media.pictureInPicture", windowId);
const allRows = (windowId) => media.rows("media.sidebarPlayer", windowId);
const ids = async (windowId) => (await rows(windowId)).map((row) => row.tabId);
const holderId = async () => (await drive("mediaPiP")).holder;
const sidebarPages = async (id) => JSON.parse((await media.surfaces(id)).sidebar);
const run = async (body) => body(await media.workspace());
const swipeSamples = async (sign, phase) => {
  const { out } = await drive("mediaSwipe", { mode: "swipe", sign, phase });
  const w = (await media.workspace()).windows.w1;
  return { samples: out, profile: w.profileId, shown: w.activeTabIds[w.profileId] };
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
const inPage = async (name, expression) => {
  const page = await app.page(url(name));
  try {
    return await page.eval(expression, { userGesture: true });
  } finally {
    page.close();
  }
};
const play = async (name) => {
  const started = await inPage(name, "Promise.race([document.getElementById('tone').play().then(() => 'played', (e) => 'rejected ' + e.name), new Promise((r) => setTimeout(() => r('pending ' + document.getElementById('tone').readyState + ' ' + document.visibilityState), 3000))])");
  const tab = ["a", "c", "d", "e"].map((id) => `player-${id}`).includes(name) ? name.slice(7) : null;
  if (tab) await until(`${tab} reports playing`, async (state) => { return media.rows("media.nowPlaying", "w1").then((rows) => rows.some((e) => e.tabId === tab && e.playbackState === "playing" && e.controllable && !e.removed) || null); }, 10000).catch((e) => { throw new Error(`${e.message} (play: ${started})`); });
  await sleep(50);
};
const paused = async (name) => (await inPage(name, "document.getElementById('tone').paused")) === true;
const stackIs = (windowId, want, ms = 6000) =>
  until(`${windowId} stack ${JSON.stringify(want)}`, async (state) => { return ids(windowId).then((got) => JSON.stringify(got) === JSON.stringify(want) ? got : media.rows("media.nowPlaying", "w1").then((np) => ({ error: JSON.stringify({ got, np: np.map((e) => [e.tabId, e.playbackState, e.controllable, e.removed, Math.round(e.touchedAt % 100000)]), w: Object.values(state.windows).map((w) => [w.id, w.profileId, w.activeTabIds, w.incognito]) }) }))); }, ms);
const centre = (f) => [Math.round(f[0] + f[2] / 2), Math.round(f[1] + f[3] / 2)];

const bezier = (x1, y1, x2, y2) => (x) => {
  let lo = 0, hi = 1;
  for (let i = 0; i < 40; i++) {
    const t = (lo + hi) / 2;
    const bx = 3 * (1 - t) ** 2 * t * x1 + 3 * (1 - t) * t ** 2 * x2 + t ** 3;
    if (bx < x) lo = t; else hi = t;
  }
  const t = (lo + hi) / 2;
  return 3 * (1 - t) ** 2 * t * y1 + 3 * (1 - t) * t ** 2 * y2 + t ** 3;
};
const rise = bezier(0.2, 0.9, 0.25, 1);
const track = (samples, id) => samples.map((frame) => frame.find((card) => card.id === id)).filter(Boolean).map((card) => ({ ...card, t: card.t * 1000 }));
const frames = (ms) => Math.round(ms / FRAME);
const firstMove = (series, from) => series.find((s) => Math.abs(s.py - from) > 0.5)?.t ?? null;
const cadence = (samples) => {
  const ts = samples.map((frame) => frame[0]?.t).filter(Number.isFinite).map((t) => t * 1000);
  const gaps = ts.slice(1).map((t, i) => t - ts[i]).sort((a, b) => a - b);
  return { samples: ts.length, median: gaps.length ? gaps[Math.floor(gaps.length / 2)] : Infinity, max: gaps.length ? gaps[gaps.length - 1] : Infinity };
};
const settledAt = (series, to) => {
  let at = null;
  for (const s of series) {
    if (Math.abs(s.py - to) <= 0.5) at ??= s.t;
    else at = null;
  }
  return at;
};

async function checkStack() {
  assert.ok((await drive("separateFixtureWindows", { target: "w2" })).separate);
  await rep.check("pages-load", async () => {
    for (const [tab, name] of [["a", "player-a"], ["c", "player-c"], ["d", "player-d"]]) {
      await media.switchTab(tab);
      await until(name + " audio fixture loaded", () => inPage(name, "!!document.getElementById('tone')"), 15000);
    }
    await media.switchTab("a2"); await media.switchTab("d2");
    return await until("fixture tabs shown", async (state) => { const s = state; return s.windows.w1.profileId === "default" && s.windows.w1.activeTabIds.default === "a2" && s.windows.w2.activeTabIds.work === "d2" || null; }, 5000);
  });

  await rep.check("shared-stack", async () => {
    await play("player-a");
    await stackIs("w1", ["a"]);
    await play("player-c");
    await play("player-d");
    const w1 = await stackIs("w1", ["d", "c", "a"]);
    const w2 = await stackIs("w2", ["d", "c", "a"]);
    const peeks = await run(async (state) => { return rows("w1").then((r) => r.map((row) => row.peeking)); });
    assert.deepEqual(peeks, [false, true, true]);
    return { w1, w2 };
  });

  await rep.check("profile-swipe-keeps-the-stack-still", async () => {
    const swipe = swipeSamples;

    const still = (label, result, rest, from, startCards) => {
      const moved = result.samples.filter((s) => s.pages.some(([, x, hidden]) => !hidden && Math.abs(x) > 1));
      assert.ok(moved.length > 0, `${label}: the pages moved during the swipe (${result.samples.length} samples)`);
      for (const s of result.samples) {
        assert.ok(s.player?.made && !s.player.hidden, `${label}: the stack is shown (${JSON.stringify(s.player)})`);
        assert.deepEqual([s.player.x, s.player.y, s.player.width, s.player.height], rest.frame, `${label}: the stack stays put (${JSON.stringify(s)})`);
        if (s.player.driver === from) assert.deepEqual(s.cards, startCards, `${label}: the cards stay put until the switch commits (${JSON.stringify(s)})`);
      }
      const last = result.samples.at(-1);
      assert.deepEqual(last.cards.map(([id]) => id), rest.all, `${label}: after the switch the stack is the same shared stack, whatever this profile shows (${result.shown})`);
      return { samples: result.samples.length, moved: moved.length, widest: Math.max(...moved.map((s) => Math.max(...s.pages.map(([, x]) => Math.abs(x))))),
        drivers: [...new Set(result.samples.map((s) => s.player.driver))], shown: result.shown, cards: last.cards.map(([id]) => id), end: last.cards };
    };
    const before = (await swipe(0, "cancelled")).samples.at(-1);
    const rest = { frame: [before.player.x, before.player.y, before.player.width, before.player.height], all: before.cards.map(([id]) => id) };
    const cancelled = await swipe(-1, "cancelled");
    assert.equal(cancelled.profile, "default", "a swipe that snaps back keeps the profile");
    const back = still("snap-back", cancelled, rest, "default", before.cards);
    assert.deepEqual(cancelled.samples.at(-1).cards, before.cards, "a snap-back leaves the cards where they were");
    const committed = await swipe(-1, "ended");
    assert.equal(committed.profile, "work", "a full swipe switches the profile");
    const forward = still("switch", committed, rest, "default", before.cards);
    const returned = await swipe(1, "ended");
    assert.equal(returned.profile, "default", "swiping back returns to the first profile");
    const home = still("switch back", returned, rest, "work", forward.end);
    assert.deepEqual(returned.samples.at(-1).cards, before.cards, "switching back restores the first profile's cards");
    await media.switchTab("a2");
    return { rest, back, forward, home };
  });

  await rep.check("front-video-on-screen-hides-the-stack-only-there", async () => {
    const shown = (id) => sidebarPages(id).then((pages) => pages.find((entry) => entry.player)?.player).then((p) => !!p?.made && !p.hidden && p.alpha > 0);
    await media.switchTab("a");
    const w1 = await stackIs("w1", ["d", "c", "a"]);
    await stackIs("w2", ["d", "c", "a"]);
    await media.switchTab("d");
    const w2 = await until("w2 hides its mini player while d, the front video, is on screen", async (state) => { return shown("w2").then((on) => on ? null : "hidden"); });
    await stackIs("w1", ["d", "c", "a"]);
    assert.equal(await run(async (state) => { return shown("w1"); }), true, "w1 keeps its mini player");
    await media.switchTab("a2"); await media.switchTab("d2");
    await until("w2 shows its mini player again", async (state) => { return shown("w2").then((on) => on || null); });
    await stackIs("w1", ["d", "c", "a"]);
    await stackIs("w2", ["d", "c", "a"]);
    return { w1, w2 };
  });

  await rep.check("private-shows-only-private", async () => {
    const { id: pw } = await drive("mediaWindow", { frame: [240, 140, 900, 600], url: url("player-x") });
    const { id: pw2 } = await drive("mediaWindow", { frame: [260, 160, 900, 600], url: url("x3") });
    try {
      await until("private page", async (state) => { return Object.values(state.tabs).some((t) => t.windowId === pw && !state.live[t.id]?.isLoading) || null; }, 15000);
      const deadline = Date.now() + 15000;
      let toneReady = false;
      while (Date.now() < deadline && !(toneReady = await inPage("player-x", "!!document.getElementById('tone')").catch(() => false))) await sleep(200);
      assert.ok(toneReady, "the private audio fixture loaded");
      await play("player-x");
      const px = await run(async (state) => { return state.windows[pw].tabIds[0]; });
      await pageProbe(app).openTab(pw, url("x2"));
      await until("private window shows another tab", async (state) => { const w = state.windows[pw]; return w.activeTabIds[w.profileId] !== px || null; }, 5000);
      const privateIds = await stackIs(pw, [px]);
      const second = await stackIs(pw2, [px]);
      const w1 = await stackIs("w1", ["d", "c", "a"]);
      const w2 = await stackIs("w2", ["d", "c", "a"]);
      return { private: privateIds, second, w1, w2 };
    } finally {
      await pageProbe(app).closeWindow(pw);
      await pageProbe(app).closeWindow(pw2);
      await until("private windows close", async (state) => { return (!state.windows[pw] && !state.windows[pw2]) || null; }, 5000);
    }
  });

  await rep.check("resting-peek", async () => {
    const r = await run(async (state) => { return rows("w1"); });
    const [front, second, third] = r;
    assert.equal(Math.round((front.py - second.py) * 10) / 10, 7);
    assert.equal(Math.round((front.py - third.py) * 10) / 10, 14);
    return { py: r.map((row) => row.py) };
  });

  await rep.check("resting-click-reaches-the-front-card", async () => {
    const r = await run(async (state) => { return rows("w1"); });
    assert.equal(r[0].tabId, "d");
    const p = centre(r[0].frames.play);
    const { json } = await drive("mediaSample", { mode: "restingClick", point: p });
    const after = JSON.parse(json).filter(row => !row.leaving).map(row => row.peeking);
    assert.deepEqual(after, [false, true, true], "the click opened the stack instead of reaching the front card");
    const end = Date.now() + 3000;
    let stopped = false;
    while (!stopped && Date.now() < end) { stopped = await paused("player-d"); if (!stopped) await sleep(150); }
    if (!stopped) throw new Error("play on the front card at rest didn't pause d");
    const profile = await run(async (state) => { return state.windows.w1.profileId; });
    assert.equal(profile, "default", "the card's play switched the window's profile");
    await run(async (state) => { return hover("w1", [600, 300]).then(() => settle(900)).then(() => true); });
    await play("player-d");
    await stackIs("w1", ["d", "c", "a"]);
    return { profile };
  });

  await rep.check("hover-opens-at-60fps", async () => {
    const r = await run(async (state) => { return rows("w1"); });
    const target = centre(r[0].frames.title);
    const { out, marks } = await drive("mediaSample", { mode: "hover", point: target });
    const pace = cadence(out);
    const other = await run(async (state) => { return rows("w2").then((r) => r.map((row) => row.peeking)); });
    assert.deepEqual(other, [false, true, true], "hovering w1's stack opened w2's");
    if (pace.median > FRAME) return { notMeasurable: `median sample gap ${pace.median.toFixed(1)} ms is over one 60 fps frame`, pace };
    const t0 = marks.hover * 1000;
    const front = track(out, r[0].tabId), second = track(out, r[1].tabId), third = track(out, r[2].tabId);
    const restSecond = r[1].py, restThird = r[2].py;
    const openSecond = r[0].py - 82, openThird = r[0].py - 164;
    const moveSecond = firstMove(second, restSecond), moveThird = firstMove(third, restThird);
    const doneSecond = settledAt(second, openSecond), doneThird = settledAt(third, openThird);
    assert.ok(front.every((s) => Math.abs(s.py - r[0].py) <= 0.5), "the front card stays put");
    assert.ok(moveSecond !== null && moveThird !== null, "older cards rise");
    const delay = frames(moveSecond - t0), stagger = frames(moveThird - moveSecond);
    const riseSecond = frames(doneSecond - moveSecond);
    const detail = JSON.stringify({ delay, stagger, moveSecond: moveSecond - t0, moveThird: moveThird - t0, doneSecond: doneSecond - t0, pace });
    assert.ok(stagger >= frames(30) - 1 && stagger <= frames(30) + 1, `stagger ${stagger} frames ${detail}`);
    assert.ok(delay >= frames(150) - 1 && delay <= frames(150 + 30) + 2, `open delay ${delay} frames ${detail}`);
    assert.ok(riseSecond <= frames(280) + 2 && riseSecond >= frames(280 * 0.6), `rise ${riseSecond} frames`);
    const mid = second.find((s) => s.t >= moveSecond + 140);
    assert.ok(mid, "a sample halfway through the rise");
    const progress = (restSecond - mid.py) / (restSecond - openSecond);
    const want = rise((mid.t - moveSecond) / 280);
    assert.ok(Math.abs(progress - want) <= 0.12, `curve progress ${progress} wants ${want}`);
    const peeks = await run(async (state) => { return rows("w1").then((r) => r.map((row) => row.peeking)); });
    assert.deepEqual(peeks, [false, false, false]);
    return { delay, stagger, riseSecond, doneThird: frames(doneThird - moveThird), progress, want, pace };
  });

  await rep.check("leave-closes-after-400ms", async () => {
    const r = await run(async (state) => { return rows("w1"); });
    const { out, marks } = await drive("mediaSample", { mode: "leave", point: [600, 300] });
    const pace = cadence(out);
    if (pace.median > FRAME) {
      await until("stack closed", async (state) => { return rows("w1").then((r) => r[1]?.peeking || null); }, 2000);
      return { notMeasurable: `median sample gap ${pace.median.toFixed(1)} ms is over one 60 fps frame`, pace };
    }
    const t0 = marks.leave * 1000;
    const second = track(out, r[1].tabId);
    const move = firstMove(second, r[1].py);
    assert.ok(move !== null, "the stack closes");
    const hold = frames(move - t0);
    assert.ok(hold >= frames(400 + 30) - 1 && hold <= frames(400 + 30) + 2, `close hold ${hold} frames`);
    const peeks = await run(async (state) => { return rows("w1").then((r) => r.map((row) => row.peeking)); });
    assert.deepEqual(peeks, [false, true, true]);
    return { hold, pace };
  });

  await rep.check("peek-click-opens-escape-closes", async () => {
    const top = await run(async (state) => { return rows("w1").then((r) => { const f = r[0].frames; return [Math.round(f.seek[0] + f.seek[2] / 2), Math.round(f.art[1] - 7.5 - 3)]; }); });
    const hit = await run(async (state) => { return act("w1", "hit:" + top[0] + "," + top[1]); });
    await run(async (state) => { return click("w1", top).then(() => true); });
    await until("stack open", async (state) => { return rows("w1").then((r) => r.every((row) => !row.peeking) || null); }, 2000);
    await run(async (state) => { return act("w1", "keys:0:\u001b:53").then(() => true); });
    await until("stack closed", async (state) => { return rows("w1").then((r) => r[1]?.peeking || null); }, 2000);
    await run(async (state) => { return hover("w1", [600, 300]).then(() => true); });
    return { top, hit };
  });

  await rep.check("close-pauses-everywhere", async () => {
    await run(async (state) => { return rows("w2").then((r) => hover("w2", centre(r[0].frames.title))).then(() => settle(700)).then(() => true); });
    await until("w2 corners", async (state) => { return rows("w2").then((r) => r[0]?.corners || null); }, 3000);
    const before = await run(async (state) => { return ids("w2"); });
    assert.equal(before[0], "d");
    await run(async (state) => { return rows("w2").then((r) => click("w2", centre(r[0].frames.close))).then(() => true); });
    await stackIs("w2", ["c", "a"]);
    await stackIs("w1", ["c", "a"]);
    const end = Date.now() + 3000;
    let stopped = false;
    while (!stopped && Date.now() < end) { stopped = await paused("player-d"); if (!stopped) await sleep(150); }
    if (!stopped) throw new Error("the ✕ left the video playing");
    const shown = await run(async (state) => { return state.windows.w2.activeTabIds.work; });
    assert.equal(shown, "d2", "the ✕ moved the window to another tab");
    await run(async (state) => { return hover("w2", [600, 300]).then(() => true); });
    await play("player-d");
    await stackIs("w2", ["d", "c", "a"]);
    await stackIs("w1", ["d", "c", "a"]);
    return { before, shown };
  });

  await rep.check("close-slides-out", async () => {
    await run(async (state) => { return rows("w1").then((r) => hover("w1", centre(r[0].frames.title))).then(() => settle(700)).then(() => true); });
    await until("w1 corners", async (state) => { return rows("w1").then((r) => r[0]?.corners || null); }, 3000);
    const r = await run(async (state) => { return rows("w1"); });
    const closing = r[0].tabId;
    const point = [Math.round(r[0].frames.close[0] + r[0].frames.close[2] / 2), Math.round(r[0].frames.close[1] + r[0].frames.close[3] / 2)];
    const { out, marks } = await drive("mediaSample", { mode: "press", point: point });
    const pace = cadence(out);
    const leaving = out.flatMap((frame) => frame.filter((card) => card.id === closing)).map((card) => ({ ...card, t: card.t * 1000 }));
    const gone = leaving.length ? leaving.length - 1 : -1;
    const slid = leaving.reduce((min, s) => Math.min(min, s.px - (r[0].px ?? 0)), 0);
    assert.ok(slid <= -20, `slid ${slid} pt`);
    const fade = gone >= 0 ? frames(leaving[gone].t - marks.up * 1000) : null;
    await run(async (state) => { return hover("w1", [600, 300]).then(() => true); });
    await play(`player-${closing}`);
    await stackIs("w1", ["d", "c", "a"]);
    if (pace.median > FRAME) return { notMeasurable: `median sample gap ${pace.median.toFixed(1)} ms is over one 60 fps frame`, slid, pace };
    assert.ok(fade !== null && fade <= frames(200) + 3, `fade ${fade} frames`);
    return { slid, fade, pace };
  });

  await rep.check("a-fourth-video-drops-the-oldest", async () => {
    await media.switchTab("e");
    const end = Date.now() + 15000;
    while (Date.now() < end && (await inPage("player-e", "!!document.getElementById('tone')").catch(() => false)) !== true) await sleep(200);
    await media.switchTab("d2");
    await until("w2 back on d2", async (state) => { return state.windows.w2.activeTabIds.work === "d2" || null; }, 3000);
    const before = await run(async (state) => { return { live: state.live.e ?? null, tab: state.tabs.e ? { url: state.tabs.e.url } : null }; });
    await play("player-e").catch(async (e) => { throw new Error(`${e.message}: ${JSON.stringify(before)}`); });
    const both = [await stackIs("w1", ["e", "d", "c"]), await stackIs("w2", ["e", "d", "c"])];
    await run(async (state) => { return rows("w1").then((r) => hover("w1", centre(r[0].frames.title))).then(() => settle(700)).then(() => true); });
    await until("w1 corners", async (state) => { return rows("w1").then((r) => r[0]?.corners || null); }, 3000);
    await run(async (state) => { return rows("w1").then((r) => click("w1", centre(r[0].frames.close))).then(() => hover("w1", [600, 300])).then(() => true); });
    const after = await stackIs("w1", ["d", "c", "a"]);
    await stackIs("w2", ["d", "c", "a"]);
    return { both, after };
  });

  await rep.check("card-click-goes-to-the-tab-in-its-profile", async () => {
    const r = await run(async (state) => { return rows("w1"); });
    const card = r.find((row) => row.tabId === "c");
    assert.ok(card, "c has a card in w1");
    if (r[0].tabId !== "c") {
      await run(async (state) => { return rows("w1").then((r) => hover("w1", centre(r[0].frames.title))).then(() => settle(700)).then(() => true); });
      await until("w1 open", async (state) => { return rows("w1").then((r) => r.every((row) => !row.peeking) || null); }, 2000);
    }
    await run(async (state) => { return rows("w1").then((r) => click("w1", centre(r.find((row) => row.tabId === "c").frames.art))).then(() => true); });
    const shown = await until("c shown in w1", async (state) => { const w = state.windows.w1; return w.profileId === "work" && w.activeTabIds.work === "c" ? { profile: w.profileId, tab: w.activeTabIds.work } : null; }, 4000);
    const shared = await run(async (state) => { return ids("w2"); });
    assert.notEqual(shared[0], "c", `c isn't the front card here: ${JSON.stringify(shared)}`);
    await stackIs("w1", shared);
    return { ...shown, shared };
  });
  await rep.check("picture-in-picture-from-the-card", async () => {
    const holder = () => run(async (state) => { return holderId(); });
    const state = () => run(async (state) => { return media.rows("media.nowPlaying", "w1").then((rows) => rows.find((e) => e.tabId === "v") || null); });
    const front = (id) => run(async (state) => { return rows(id).then((r) => r.find((row) => row.tabId === "v") || null); });
    await media.switchTab("v");
    const end = Date.now() + 15000;
    while (Date.now() < end && (await inPage("video-v", "!!document.getElementById('v')").catch(() => false)) !== true) await sleep(200);
    await media.switchTab("d2");
    await inPage("video-v", "(document.getElementById('v').play().catch(() => {}), true)");
    await until("v reports a playing video", async (state) => { return media.rows("media.nowPlaying", "w1").then((rows) => rows.some((e) => e.tabId === "v" && e.playbackState === "playing" && e.controllable && e.hasVideo) || null); }, 10000);
    const shownBefore = await run(async (state) => { return [state.windows.w1.activeTabIds[state.windows.w1.profileId], state.windows.w2.activeTabIds.work]; });
    const card = await until("v's card offers PiP", async (state) => { return rows("w1").then((r) => { const row = r[0]; return row?.tabId === "v" && row.frames.pip ? row : null; }); }, 4000);
    const out = { label: card.labels?.pip ?? null };
    await run(async (state) => { return rows("w1").then((r) => click("w1", centre(r[0].frames.pip))).then(() => true); });
    out.holder = await until("v holds the PiP", async (state) => { return holderId().then((h) => h === "v" ? h : null); }, 6000);
    out.playingInPiP = (await state())?.playbackState;
    await until("v owns native PiP", async (state) => { return heldPiP("w1").then((rows) => rows.v === "video"); }, 4000);
    const held = await until("both windows' cards offer Minimize", async (state) => { return Promise.all([rows("w1"), rows("w2")]).then(([a, b]) => { const x = a.find((r) => r.tabId === "v"), y = b.find((r) => r.tabId === "v"); const minimize = "Minimize Picture in Picture"; return x?.labels?.pip === minimize && y?.labels?.pip === minimize ? [x.labels.pip, y.labels.pip, x.subtitle, y.subtitle] : null; }); }, 4000);
    out.heldLabels = held.slice(0, 2);
    out.heldSubtitles = held.slice(2);
    out.shownAfter = await run(async (state) => { return [state.windows.w1.activeTabIds[state.windows.w1.profileId], state.windows.w2.activeTabIds.work]; });
    await run(async (state) => { return rows("w1").then((r) => click("w1", centre(r.find((row) => row.tabId === "v").frames.pip))).then(() => true); });
    out.afterMinimize = await until("the PiP minimized", async (state) => { return holderId().then((h) => h === "" ? "none" : null); }, 6000);
    await sleep(500);
    out.playingAfterMinimize = (await state())?.playbackState;
    await inPage("video-v", "(document.getElementById('v').pause(), true)");
    await until("v paused", async (state) => { return media.rows("media.nowPlaying", "w1").then((rows) => rows.some((e) => e.tabId === "v" && e.playbackState === "paused") || null); }, 6000);
    await run(async (state) => { return rows("w1").then((r) => click("w1", centre(r.find((row) => row.tabId === "v").frames.pip))).then(() => true); });
    out.pausedHolder = await until("paused v holds the PiP", async (state) => { return holderId().then((h) => h === "v" ? h : null); }, 6000);
    await sleep(800);
    out.pausedInPiP = (await state())?.playbackState;
    await run(async (state) => { return drive("mediaPiP", { minimize: true }).then(() => true); });
    out.flipsBack = await until("the card offers PiP again after a minimize elsewhere", async (state) => { return rows("w1").then((r) => { const row = r.find((x) => x.tabId === "v"); return row && row.labels?.pip === "Open in Picture in Picture" ? row.labels.pip : null; }); }, 4000);
    await run(async (state) => { return hover("w1", [600, 300]).then(() => true); });
    const want = { label: "Open in Picture in Picture", holder: "v", playingInPiP: "playing", afterMinimize: "none", playingAfterMinimize: "playing", pausedHolder: "v", pausedInPiP: "paused" };
    for (const [key, value] of Object.entries(want)) assert.equal(out[key], value, `${key} ${JSON.stringify(out)}`);
    assert.deepEqual(out.heldLabels, ["Minimize Picture in Picture", "Minimize Picture in Picture"], JSON.stringify(out));
    assert.ok(out.heldSubtitles.every((text) => !text.includes("In PiP")), `the subtitle shows only the profile in PiP: ${JSON.stringify(out.heldSubtitles)}`);
    assert.deepEqual(out.shownAfter, shownBefore, "entering PiP from the card switched tabs");
    assert.equal(out.flipsBack, "Open in Picture in Picture");
    await inPage("video-v", "(document.getElementById('v').disablePictureInPicture = true)");
    try {
      const opted = await front("w1");
      await run(async () => click("w1", centre(opted.frames.pip)).then(() => true));
      await until("opted-out paused video from the card", async () => (await holderId()) === "v", 6000);
      assert.equal(await inPage("video-v", "document.pictureInPictureElement?.disablePictureInPicture"), true);
      assert.equal((await state())?.playbackState, "paused");
      await media.switchTab("v");
      await sleep(900);
      assert.equal(await holderId(), "v");
      await media.switchTab("d2");
      await sleep(900);
      const card = await until("Minimize after showing the source", async () => {
        const row = await front("w1");
        return row?.labels?.pip === "Minimize Picture in Picture" && row;
      }, 4000);
      await click("w1", centre(card.frames.art));
      await until("Back to Tab from the sidebar", async state =>
        state.windows.w2.activeTabIds.work === "v" && (await holderId()) === "", 6000);
      assert.equal((await state())?.playbackState, "paused");
    } finally {
      await run(async () => drive("mediaPiP", { minimize: true }));
      await inPage("video-v", "(document.getElementById('v').disablePictureInPicture = false, true)");
    }
    await until("opted-out window closed", async () => (await holderId()) === "", 6000);
    return out;
  });
  await rep.check("picture-in-picture-takeover-pauses-the-old-card", async () => {
    const holder = () => run(async (state) => { return holderId(); });
    const reported = (tab) => run(async (state) => { return media.rows("media.nowPlaying", "w1").then((rows) => rows.find((e) => e.tabId === tab)?.playbackState ?? null); });
    await media.switchTab("w");
    const end = Date.now() + 15000;
    while (Date.now() < end && (await inPage("video-w", "!!document.getElementById('v')").catch(() => false)) !== true) await sleep(200);
    await media.switchTab("d2");
    for (const [tab, name] of [["v", "video-v"], ["w", "video-w"]]) {
      await inPage(name, "(document.getElementById('v').play().catch(() => {}), true)");
      await until(`${tab} playing`, async (state) => { return media.rows("media.nowPlaying", "w1").then((rows) => rows.some((e) => e.tabId === tab && e.playbackState === "playing" && e.controllable && e.hasVideo && !e.removed) || null); }, 10000);
    }
    const pressPip = (tab) => run(async (state) => { return rows("w1").then((r) => { const row = r.find((x) => x.tabId === tab); if (!row?.frames.pip) throw new Error("no PiP button on " + tab + "'s card: " + JSON.stringify(r.map((x) => [x.tabId, x.peeking]))); return click("w1", centre(row.frames.pip)); }).then(() => true); });
    const openFor = async (tab) => {
      const r = await run(async (state) => { return rows("w1"); });
      const row = r.find((x) => x.tabId === tab);
      if (row?.peeking) {
        await run(async (state) => { return rows("w1").then((r) => hover("w1", centre(r[0].frames.title))).then(() => settle(700)).then(() => true); });
        await until("w1 open", async (state) => { return rows("w1").then((r) => r.every((row) => !row.peeking) || null); }, 2000);
      }
      await pressPip(tab);
      return until(`${tab} holds the PiP`, async (state) => { return holderId().then((h) => h === tab ? h : null); }, 6000);
    };
    const out = { first: await openFor("v") };
    out.second = await openFor("w");
    out.oldPaused = await until("v pauses when w takes the PiP", async (state) => { return media.rows("media.nowPlaying", "w1").then((rows) => rows.some((e) => e.tabId === "v" && e.playbackState === "paused") ? "paused" : null); }, 6000).catch(() => "still playing");
    out.newPlaying = await reported("w");
    await run(async (state) => { return hover("w1", [600, 300]).then(() => true); });
    await sleep(1500);
    out.order = await run(async (state) => { return ids("w1"); });
    out.order2 = await run(async (state) => { return ids("w2"); });
    await run(async (state) => { return drive("mediaPiP", { minimize: true }).then(() => true); });
    await until("the PiP closes", async (state) => { return holderId().then((h) => h === "" || null); }, 6000);
    assert.equal(out.oldPaused, "paused", JSON.stringify(out));
    assert.equal(out.newPlaying, "playing", JSON.stringify(out));
    assert.equal(out.order[0], "w", `the new holder isn't in front: ${JSON.stringify(out)}`);
    assert.ok(out.order.indexOf("v") > 0, `the paused old holder came to the front: ${JSON.stringify(out)}`);
    assert.equal(out.order2[0], "w", `w2 disagrees: ${JSON.stringify(out)}`);
    return out;
  });
  await rep.check("front-card-is-the-same-on-every-profile", async () => {
    const touch = async (name, tab) => {
      await inPage(name, "(document.getElementById('tone').pause(), true)");
      await until(`${tab} paused`, async (state) => { return media.rows("media.nowPlaying", "w1").then((rows) => rows.some((e) => e.tabId === tab && e.playbackState === "paused") || null); }, 6000);
      await play(name);
    };
    await media.switchTab("d2");
    await touch("player-a", "a");
    await touch("player-c", "c");
    const shared = await until("the shared stack has c, then a, in front", async (state) => { return ids("w2").then((got) => got[0] === "c" && got[1] === "a" ? got : null); }, 6000);
    await media.switchTab("c");
    await settle(300);
    await media.switchTab("a");
    await until("w1 shows a in Personal and c in Work", async (state) => { const w = state.windows.w1; return w.profileId === "default" && w.activeTabIds.default === "a" && w.activeTabIds.work === "c" || null; }, 5000);
    await sleep(800);
    const stackState = () => run(async (state) => { return sidebarPages("w1").then((pages) => pages.find((entry) => entry.player)?.player ?? null).then((player) => rows("w1").then((cards) => ({ shown: !!player?.made && !player.hidden && player.alpha > 0, cards: cards.map((card) => card.tabId) }))); });
    const swipe = async (sign) => {
      const { samples, profile } = await swipeSamples(sign, "ended");
      return { profile, samples: samples.map(({ player, cards }) => ({
        shown: !!player?.made && !player.hidden && player.alpha > 0, cards: cards.map(([id]) => id),
      })) };
    };

    const fronts = (samples) => [...new Set(samples.filter((s) => s.shown && s.cards.length).map((s) => s.cards[0]))];
    const personal = await stackState();
    const toWork = await swipe(-1);
    const onWork = await stackState();
    const toPersonal = await swipe(1);
    const backHome = await stackState();
    const out = { shared, personal, onWork, backHome, profiles: [toWork.profile, toPersonal.profile], frontsToWork: fronts(toWork.samples), frontsToPersonal: fronts(toPersonal.samples) };
    rep.log(`front card across profiles: ${JSON.stringify(out)}`);
    await media.switchTab("a2");
    assert.deepEqual(out.profiles, ["work", "default"], `both swipes switch the profile: ${JSON.stringify(out)}`);
    assert.deepEqual(personal, { shown: true, cards: shared }, `Personal, where the front video isn't on screen, shows the whole shared stack: ${JSON.stringify(out)}`);
    assert.equal(onWork.shown, false, `Work, where the front video c is on screen, hides the mini player instead of promoting another card: ${JSON.stringify(out)}`);
    assert.deepEqual(backHome, { shown: true, cards: shared }, `back on Personal the same stack returns: ${JSON.stringify(out)}`);
    assert.deepEqual([...new Set([...out.frontsToWork, ...out.frontsToPersonal])], ["c"], `the front card never changes during either swipe: ${JSON.stringify(out)}`);
    return out;
  });
  await rep.check("peek and Little Solara media teardown", async () => {
    const source = "a2";
    await media.switchTab(source);
    const { id: peek } = await drive("openPeek", { tabId: source, url: url("player-peek") });
    const report = (tab, playing) => async () => (await media.rows("media.nowPlaying")).some((row) =>
      row.tabId === tab && (!playing || row.playbackState === "playing")) === playing;

    try {
      await until("Peek fixture ready", async (state) => { return state.tabs[peek]?.title === "player-peek"; }, 12000);
      await play("player-peek");
      await until("Peek is playing in Swift", report(peek, true));
    } finally {
      await drive("peekAction", { tabId: peek, operation: "dismiss" });
    }
    await until("Peek media removed", report(peek, false));
    assert.equal(await run(async (state) => { return state.windows.w1.activeTabIds.default; }), source);

    await drive("newLittleSolara");
    const small = await until("Little Solara tab", async (state) => { return Object.values(state.windows).find((w) => w.kind === "small")?.tabIds[0] ?? null; });
    try {
      await pageProbe(app).navigate(small, url("player-little"));
      await until("Little Solara fixture ready", async (state) => { return state.tabs[small]?.title === "player-little"; }, 12000);
      await play("player-little");
      await until("Little Solara is playing in Swift", report(small, true));
      await pageProbe(app).navigate(small, url("replacement"));
      await until("replacement committed", async (state) => { return state.tabs[small]?.title === "REPLACEMENT"; }, 12000);
      await until("replacement cleared the old media", report(small, false));
    } finally {
      await pageProbe(app).closeTab((await media.workspace()).tabs[small].windowId, small);
    }
    return { peek, small };
  });
}

try {
  app = await launch(resolve(appArg), {
    data, fresh: true, session: fixture, onboarded: true, probe: true,
    env: {
      SOLARA_ALLOW_AUDIO: "1", SOLARA_NATIVE_SHELL: "1", SOLARA_SHELL_PANES: "1", SOLARA_TAB_POOL: "1", SOLARA_NATIVE_PAGES_POOL: "1",
      ...(safe ? { SOLARA_LAUNCH_SWITCHES_DEFAULTS: `solara-media-stack-${randomUUID()}`, SOLARA_LAUNCH_SWITCHES_OPTION: "1" } : {}),
    },
    switches: "--disable-audio-output --autoplay-policy=no-user-gesture-required",
  });
  const ready = await app.waitForSnapshot({}, ({ windows }) => safe ? windows.some((w) => w.chromeWindowNumber)
    : ["w1", "w2"].every((id) => windows.some((w) => w.id === id && w.chromeWindowNumber)));
  media = mediaProbe(app, safe ? ready.windows.find((w) => w.chromeWindowNumber).id : "w1");

  if (safe) await rep.check("safe mode owns media on a page opened after launch", async () => {
    const status = await drive("workspaceStatus");
    assert.equal(status.safeMode, true);
    assert.equal((await drive("safeModeReason")).reason, "option");
    assert.equal(status.active, true);
    const window = await run(async (state) => { return Object.keys(state.windows)[0]; });
    const tab = await pageProbe(app).openTab(window, url("player-safe"));
    const session = async () => (await media.rows("media.nowPlaying", window)).find((row) => row.tabId === tab);
    await until("safe mode fixture ready", async (state) => { return state.tabs[tab]?.title === "player-safe"; }, 12000);
    await play("player-safe");
    await until("safe mode is playing in Swift", async (state) => { return session().then((row) => row?.playbackState === "playing"); });
    await pageProbe(app).closeTab(window, tab);
    await until("safe mode cleared media", async (state) => { return session().then((row) => !row); });
    return { window, tab };
  });
  else await checkStack();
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
