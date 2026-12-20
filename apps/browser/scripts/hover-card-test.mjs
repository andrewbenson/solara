#!/usr/bin/env node
import assert from "node:assert/strict";
import { sidebarPosition, sidebarPositionSpecified, sidebarSession, assertSidebarPosition } from "./sidebar-position-test.mjs";
import { isDeepStrictEqual } from "node:util";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { command, workspace } from "../../../scripts/lib/workspace-probe.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg || resolve(appArg).startsWith("/Applications/")) {
  console.error("usage: node hover-card-test.mjs <Debug Solara.app under apps/browser/build-*> [--keep-data]");
  process.exit(2);
}
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-hover-card-"));
const rep = reporter(join(scratch, "hover-card-test.log"), { name: "hover-card-test" });
const ids = Array.from({ length: 8 }, (_, i) => `t${i}`);
const titleOf = (id, i) => (i === 3 ? "Anker USB-C to USB-C Cable (240W, 6 ft), Nylon Braided" : `Tab ${id}`);
const tabs = ids.map((id, i) => ({ id, url: `data:text/html,<title>${titleOf(id, i)}</title>`, title: titleOf(id, i), lastActiveAt: Date.now() - i * 60_000 }));

const tone = (() => {
  const rate = 8000;
  const samples = 20 * rate;
  const bytes = Buffer.alloc(44 + samples * 2);
  bytes.write("RIFF", 0);
  bytes.writeUInt32LE(bytes.length - 8, 4);
  bytes.write("WAVEfmt ", 8);
  bytes.writeUInt32LE(16, 16);
  bytes.writeUInt16LE(1, 20);
  bytes.writeUInt16LE(1, 22);
  bytes.writeUInt32LE(rate, 24);
  bytes.writeUInt32LE(rate * 2, 28);
  bytes.writeUInt16LE(2, 32);
  bytes.writeUInt16LE(16, 34);
  bytes.write("data", 36);
  bytes.writeUInt32LE(samples * 2, 40);
  for (let i = 0; i < samples; i++) bytes.writeInt16LE(Math.round(Math.sin(2 * Math.PI * 440 * i / rate) * 32), 44 + i * 2);
  return bytes;
})();
const media = createServer((request, response) => {
  if (request.url === "/tone.wav") {
    response.writeHead(200, { "content-type": "audio/wav", "content-length": tone.length });
    return response.end(tone);
  }
  response.writeHead(200, { "content-type": "text/html" });
  response.end(`<!doctype html><title>Tab t0</title><link rel="icon" href="data:,"><audio id="tone" src="/tone.wav" loop></audio>
    <script>navigator.mediaSession.metadata = new MediaMetadata({ title: "A Song", artist: "An Artist" });
    document.getElementById("tone").addEventListener("play", () => { navigator.mediaSession.playbackState = "playing"; });</script>`);
});
await new Promise((done) => media.listen(0, "127.0.0.1", done));
const mediaURL = `http://127.0.0.1:${media.address().port}/player`;

const midnight = new Date();
midnight.setHours(24, 0, 0, 0);
const minutesLeftToday = Math.floor((midnight.getTime() - Date.now()) / 60_000);
const startToday = (minutes) => Math.min(minutes, minutesLeftToday - 5);
const calendarFixture = {
  calendars: [{ id: "work", title: "Work", color: "#3478F6", account: "Fixture", accountType: "local", owned: true }],
  events: [
    { id: "standup", calendarId: "work", color: "#3478F6", title: "Standup", startInMinutes: startToday(3), durationMinutes: 15, allDay: false, location: "", notes: "", url: "https://zoom.us/j/123456789", cancelled: false, declined: false, organizer: null, attendees: [{ name: "Ada Lovelace", email: "ada@example.com", me: false }] },
    { id: "review", calendarId: "work", color: "#34C759", title: "Design review", startInMinutes: startToday(90), durationMinutes: 30, allDay: false, location: "", notes: "", url: "", cancelled: false, declined: false, organizer: null, attendees: [] },
  ],
};

const app = await launch(resolve(appArg), {
  data: join(scratch, "data"),
  files: { "calendar-fixture.json": calendarFixture },
  env: { SOLARA_NATIVE_SHELL: "1", SOLARA_CALENDAR_FIXTURE: "1" },
  probe: true,
  session: session(sidebarSession({ profiles: ["Personal", "Work"], windows: [{ id: "w1", tabIds: ids, activeTabIds: { default: "t1" }, frame: [60, 60, 1200, 800] }], tabs })),

}).catch((error) => { media.close(); throw error; });
const fixture = (action, args = {}) => app.probe("sidebar.card", { action, ...args }, { timeout: 5000 });
const drive = (method, ...args) => command(app, method, ...args);
const state = () => workspace(app);
const active = async () => { const w = (await state()).windows.w1; return w.activeTabIds[w.profileId]; };
const sidebar = (action, args = {}) => app.probe("sidebar.driver", { action, windowId: "w1", ...args });
const sampleAfter = async (delay) => {
  const start = Date.now();
  await sleep(delay);
  const { id, card } = await fixture("state");
  return { ms: Date.now() - start, hover: id, phase: card?.phase ?? "hidden" };
};
const rawCard = async () => (await fixture("state")).card;
const click = (x, y) => app.probe("input.click", { windowId: "w1", x, y, asKey: true });

const untilSnapshot = async (what, accept, ms = 3000, args = {}) => {
  const end = Date.now() + ms;
  let last;
  do {
    if (!app.alive) throw new Error(`${what}: the owned app exited`);
    if (end - Date.now() < 1000) break;
    last = await app.snapshot({ windowId: "w1", fields: ["windows.hoverCard"], ...args }, { timeout: 1000 });
    assert.equal(last.schema, 1);

      if (last.consistent && Date.now() < end && await accept(last) && Date.now() < end) return last;

    await sleep(40);
  } while (Date.now() < end);
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};
const near = (a, b) => Array.isArray(a) && Array.isArray(b) && a.length === b.length && a.every((v, i) => Number.isFinite(v) && Number.isFinite(b[i]) && Math.abs(v - b[i]) <= 0.5);
const crossCard = async (js) => {
  if (js && !["shown", "hidden"].includes(js.phase)) return js;
  const snapshot = await untilSnapshot("hover card", async (s) => {
    js = await rawCard();

    const n = s.windows[0]?.hoverCard;
    const same = js === null ? n === null : n && ["shown", "hidden"].includes(js.phase) && n.phase === js.phase && n.kind === js.kind && (!js.frame || near(n.frame, js.frame)) &&
      ["inWindow", "onScreen", "typingInCard", "titleShown", "memory", "title", "more", "rows"].every((key) => !(key in js) || isDeepStrictEqual(n[key], js[key])) &&
      ["buttons", "events"].every((key) => !js[key] || n[key] && isDeepStrictEqual(Object.keys(n[key]).sort(), Object.keys(js[key]).sort()) && Object.keys(js[key]).every((label) => near(n[key][label], js[key][label])));
    if (same) return true;
    return false;
  });
  const native = snapshot.windows[0].hoverCard;
  if (!js) { assert.equal(native, js); return js; }
  for (const key of ["kind", "phase", "inWindow", "onScreen", "typingInCard", "titleShown", "memory", "title", "more", "rows"]) if (key in js) assert.deepEqual(native[key], js[key], `native hover card ${key}`);
  for (const key of ["opacity", "scale"]) if (key in js) assert.ok(Math.abs(native[key] - js[key]) <= 0.02, `native hover card ${key}`);
  if (js.frame) assert.ok(near(native.frame, js.frame), "native hover card frame");
  for (const key of ["buttons", "events"]) if (js[key]) {
    assert.deepEqual(Object.keys(native[key]).sort(), Object.keys(js[key]).sort(), `native hover card ${key} labels`);
    for (const label of Object.keys(js[key])) assert.ok(near(native[key][label], js[key][label]), `native ${key} ${label} frame`);
  }
  return js;
};
const card = async () => crossCard(await rawCard());
const hover = async () => (await fixture("state")).id;
const point = (x, y) => sidebar("pointer", { x, y });
const rnCards = async () => Number((await app.probe("storeUnavailable.state")).reactNativeStarted ?? false);
const row = async (id) => (await app.probe("sidebar.row", { windowId: "w1", id })).frame;

const until = async (what, test, ms = 3000) => {
  const end = Date.now() + ms;
  for (;;) {
    const got = await test();
    if (got) return got;
    if (Date.now() > end) throw new Error("timed out waiting for " + what + " " + JSON.stringify(await fixture("state")));
    await sleep(40);
  }
};
const onRow = async (id) => {
  const r = await until(`the row for ${id} to be measured`, () => row(id));
  await point(r.x + 60, Math.round(r.y + r.height / 2));
  return r;
};
const shown = (id) => until(`the card for ${id}`, async () => (await hover()) === id && (await card())?.phase === "shown" && (await card()));
const gone = (what) => until(`the card to leave on ${what}`, async () => (await card())?.phase === "hidden" && !(await hover()), 1500);

try {
  await sleep(3000);
  await assertSidebarPosition(app);

  await rep.check("a card waits for the 500 ms hover intent, then shows natively with no RN card", async () => {
    const r = await row("t3");
    await point(r.x + 60, Math.round(r.y + r.height / 2));
    const early = await sampleAfter(300);
    assert.ok(early.ms < 450, `sampled in time (${early.ms} ms)`);
    assert.equal(early.hover, null, "nothing at 300 ms");
    assert.equal(early.phase, "hidden", "no native card at 300 ms");
    await untilSnapshot("native hover phase after the early sample", async (snapshot) => {
      const live = await rawCard();
      return (snapshot.windows[0]?.hoverCard?.phase ?? "hidden") === (live?.phase ?? "hidden");
    });
    const c = await shown("t3");
    rep.say(`shown at ${c.frame.map(Math.round)}`);
    if (sidebarPositionSpecified) {
      const anchor = await row("t3");
      assert.ok(sidebarPosition === "right" ? c.frame[0] + c.frame[2] <= anchor.x + 0.5 : c.frame[0] >= anchor.x + anchor.width - 0.5, `the native card attaches inward on ${sidebarPosition}: ${JSON.stringify({ card: c.frame, anchor })}`);
    }
    assert.ok(c.inWindow && c.onScreen && c.opacity > 0.99, "on screen and opaque");
    assert.equal(await rnCards(), 0, "RN draws no Dia card of its own");
    assert.deepEqual(Object.keys(c.buttons).sort(), ["Bookmark", "Open in Split View", "Pin"]);
    assert.equal(c.titleShown, "Anker USB-C to USB-C Cable (240W, 6 ft), Nylo", "the long title truncates where RN's does");
  });

  await rep.check("moving from the row onto the card keeps it past the hide delay", async () => {
    const c = await card();
    const [x, y, w, h] = c.frame;
    await point(x + w / 2, y + 12);
    await sleep(600);
    assert.equal(await hover(), "t3");
    assert.equal((await card()).phase, "shown");
  });

  await rep.check("the card's Pin button pins the tab and the card stays", async () => {
    const [x, y, w, h] = (await card()).buttons.Pin;
    await click(x + w / 2, y + h / 2);
    await until("t3 pinned", async () => !!(await state()).tabs.t3.pinned);
    await until("the card to show Unpin", async () => !!(await card())?.buttons?.Unpin);
    assert.equal((await card()).phase, "shown");
    await drive("togglePin", "t3");
  });

  await rep.check("tab memory is absent without a query and follows the Debug readings", async () => {
    const reopen = async () => {
      await point(900, 600);
      await gone("hover away");
      await onRow("t1");
      return shown("t1");
    };
    try {
      await fixture("memory", { spec: "disabled" });
      const before = await reopen();
      const absentHeight = before.frame[3];
      const absent = await card();
      assert.equal(absent.memory, null, "no memory row without a query");
      assert.equal(absent.frame[3], absentHeight, "an absent row adds no height");
      await untilSnapshot("no native memory row without a query", (s) => s.windows[0]?.hoverCard?.kind === "tab" && s.windows[0]?.hoverCard?.phase === "shown" && s.windows[0]?.hoverCard?.memory === null);
      await fixture("memory", { spec: "327155712" });
      const regular = await reopen();
      assert.equal(regular.memory, "Memory usage: 312 MB");
      assert.ok(regular.frame[3] > absentHeight, "a reading reserves a line");
      await fixture("memory", { spec: "2147483648" });
      const high = await reopen();
      assert.equal(high.memory, "High memory usage · 2 GB");
      assert.equal(high.frame[3], regular.frame[3], "high memory uses the same line");
      await fixture("memory", { spec: "none" });
      const unknown = await reopen();
      assert.equal(unknown.memory, "Memory usage: —");
      assert.equal(unknown.frame[3], regular.frame[3], "unknown memory reserves the same line");
      await fixture("memory", { spec: "disabled" });
      const cleared = await reopen();
      assert.equal(cleared.memory, null, "disabling the query removes the row");
      assert.equal(cleared.frame[3], absentHeight, "the card returns to its original height");
    } finally {
      await fixture("memory", { spec: "off" });
    }
  });

  await rep.check("hovering away hides it after the 160 ms delay and the 100 ms fade", async () => {
    await point(900, 600);
    const early = await sampleAfter(80);
    if (early.ms < 150) assert.equal(early.phase, "shown", `still shown inside the delay (${early.ms} ms)`);
    await untilSnapshot("hover away reaches the native fade", (s) => ["leaving", "hidden"].includes(s.windows[0]?.hoverCard?.phase));
    await gone("hover away");
  });

  await rep.check("a tab switch keeps it, as RN's does, and a space switch dismisses it", async () => {
    await onRow("t4");
    await shown("t4");
    await drive("activate", "t5");
    await sleep(400);
    assert.equal((await card()).phase, "shown", "kept through the tab switch");
    await drive("switchProfile", "w1", "work");
    await gone("a space switch");
    await drive("switchProfile", "w1", "default");
    await sleep(600);
  });

  await rep.check("a click in the sidebar dismisses it", async () => {
    await point(900, 600);
    await gone("hover away");
    const r = await onRow("t6");
    await shown("t6");
    await click(r.x + 60, Math.round(r.y + r.height / 2));
    await gone("a click");
  });

  await rep.check("a group's card lists its tabs natively, filters as you type and Return switches to the match", async () => {
    await point(900, 600);
    await gone("hover away");
    const g = await drive("createGroup", ["t2", "t3", "t4"], { name: "Group" });
    await drive("updateGroup", g, { collapsed: true });
    await sleep(600);
    const r = await row(g);
    assert.ok(r, "the group's row is measured");
    await point(r.x + 60, Math.round(r.y + r.height / 2));
    const c = await shown(g);
    assert.equal(c.kind, "group");
    assert.deepEqual([...c.rows].sort(), ["t2", "t3", "t4"]);
    assert.equal(await rnCards(), 0, "RN draws no group panel");
    const [x, y, w] = c.frame;
    await point(x + w / 2, y + 20);
    await until("the search field to take the keys", async () => (await card())?.typingInCard);
    await fixture("search");
    await until("one match", async () => Object.keys((await card())?.buttons ?? {}).length === 1);
    await fixture("enter");
    await until("t3 active", async () => await active() === "t3");
    await gone("choosing a row");
  });

  await rep.check("a live pull request's card shows natively, and its comments line opens the pull request", async () => {
    await point(900, 600);
    await gone("hover away");

      const pr = { number: 7, repo: "solara/app", author: "octocat", authorAvatar: null, draft: false, headRef: "h7", baseRef: "main", review: "approved",
        mergeable: "mergeable", checks: [{ name: "lint", state: "failure", url: "https://ci.example/lint" }], comments: 2, unresolvedThreads: 0, additions: 4, deletions: 1, changedFiles: 1 };
      const items = [{ id: "pr7", source: "github", url: "https://example.com/pr/7", title: "Pull request 7", subtitle: "", icon: null, updatedAt: Date.now(), section: "authored", pr }];

    const { folderId: folder } = await app.probe("live.fixture", {
      seed: { profileId: "default", kind: "pullRequests", sources: ["github"], items, collapsed: false },
    });
    await sleep(800);
    const key = `live|${folder}|pr7`;
    const r = await row(key);
    assert.ok(r, "the live row is measured");
    await point(r.x + 60, Math.round(r.y + r.height / 2));
    const c = await shown(key);
    assert.equal(c.kind, "live");
    assert.equal(await rnCards(), 0, "RN draws no live card");
    const before = await state().then(s => s.windows.w1.tabIds.length);
    const [x, y, w, h] = c.frame;
    await point(x + 40, y + h - 20);
    await sleep(200);
    await click(x + 40, y + h - 20);
    await until("the pull request to open", async () => { const s = await state(); return s.windows.w1.tabIds.some(id => s.tabs[id].url === "https://example.com/pr/7"); });
    await gone("opening the item");
    assert.ok((await state().then(s => s.windows.w1.tabIds.length)) >= before);
  });

  await rep.check("a playing pinned tab's player card shows natively, and its artwork goes back to the tab", async () => {
    await point(900, 600);
    await gone("hover away");
    await drive("updateSettings", { sidebarMediaControls: true });
    await drive("togglePin", "t0");
    await drive("activate", "t0");
    await drive("navigate", "t0", mediaURL, { userInitiated: true });
    const page = await app.page(mediaURL);
    try {
      await until("the media fixture's audio element", () => page.eval('!!document.getElementById("tone")', { timeout: 1000 }).catch(() => false), 5000);
      await page.eval(`document.getElementById("tone").play().then(() => true)`, { userGesture: true });
    } finally {
      page.close();
    }
    await until("the native playing session", async () => (await fixture("playing")).some(entry => entry.tabId === "t0" && entry.title === "A Song" && entry.playbackState === "playing" && entry.controllable));
    await drive("activate", "t1");
    await untilSnapshot("the player tab is in the background", (state) => state.windows[0]?.selectedTabId === "t1", 3000, { fields: ["windows.selectedTabId"] });
    await onRow("t0");
    const c = await shown("t0");
    assert.equal(c.kind, "player");
    assert.deepEqual([c.frame[2], c.frame[3]], [320, 76]);
    assert.equal(await rnCards(), 0, "RN draws no player card");
    const [x, y, w, h] = c.buttons["Back to Tab"];
    await point(x + w / 2, y + h / 2);
    await sleep(200);
    await click(x + w / 2, y + h / 2);
    await until("t0 active", async () => await active() === "t0");
    await untilSnapshot("artwork activates the player tab", (state) => state.windows[0]?.selectedTabId === "t0", 3000, { fields: ["windows.selectedTabId"] });
    await gone("going back to the tab");
  });

  await rep.check("a pinned calendar tab's card lists today's events natively, and a click on one shows the tab", async () => {
    await point(900, 600);
    await gone("hover away");
    const tab = await drive("newTab", "w1", { url: "https://calendar.google.com/calendar/u/0/r", pinned: true, background: true });
    await untilSnapshot("the native calendar fixture's events", (state) => state.calendar?.count >= 2, 5000,
      { pages: true, fields: ["root.calendar"] });
    await sleep(800);
    await onRow(tab);
    const c = await shown(tab);
    assert.equal(c.kind, "calendar");
    assert.equal(c.frame[2], 300);
    assert.equal(await rnCards(), 0, "RN draws no calendar preview");
    const review = await until("the review row", async () => Object.entries((await card())?.events ?? {}).find(([k]) => k.startsWith("event:review"))?.[1]);
    assert.ok(Object.keys((await card()).events).some((k) => k.startsWith("event:standup")), "the standup row");
    const [x, y, w, h] = review;
    await point(x + w / 2, y + h / 2);
    await sleep(200);
    await click(x + w / 2, y + h / 2);
    await until("the calendar tab active", async () => await active() === tab);
  });

  await rep.check("the card fades in and out over 100 ms on RN's curve and scales on RN's springs, frame by frame", async () => {
    await point(900, 600);
    await gone("hover away");
    const on = await onRow("t5");
    const [x, y, w, h] = (await shown("t5")).frame;
    const probe = { x: x + 4, y: Math.round(y + h / 2) };
    await point(900, 600);
    await gone("hover away");
    const sample = (phase, to) => fixture("trace", { phase, ...to, sample: [probe.x, probe.y, w * 0.75, w + 1, h * 0.75, h + 1] });

    const bezier = (x1, y1, x2, y2) => (x) => {
      let lo = 0, hi = 1, t = 0.5;
      for (let i = 0; i < 40; i++) {
        t = (lo + hi) / 2;
        const bx = 3 * (1 - t) ** 2 * t * x1 + 3 * (1 - t) * t * t * x2 + t ** 3;
        if (bx < x) lo = t; else hi = t;
      }
      return 3 * (1 - t) ** 2 * t * y1 + 3 * (1 - t) * t * t * y2 + t ** 3;
    };
    const ease = bezier(0.25, 0.46, 0.45, 0.94);
    const spring = (response, damping, from, to) => (ms) => {
      const omega = (2 * Math.PI) / response, damped = omega * Math.sqrt(1 - damping * damping), t = Math.max(0, ms) / 1000, x0 = from - to;
      return to + Math.exp(-damping * omega * t) * (x0 * Math.cos(damped * t) + ((damping * omega * x0) / damped) * Math.sin(damped * t));
    };
    const fit = (frames, curve) => {
      let best = { start: 0, error: Infinity };
      for (let start = -30; start <= 80; start += 0.1) {
        const error = Math.max(...frames.map(([t, v]) => Math.abs(curve(t - start) - v)));
        if (error < best.error) best = { start, error };
      }
      return best;
    };
    const frames = (samples, index, keep) => samples.filter((s, i) => i > 0 && s[index] !== samples[i - 1][index] && keep(s)).map((s) => [s[0], s[index]]);
    for (const [phase, to, fade, scale] of [
      ["in", { x: on.x + 60, y: Math.round(on.y + on.height / 2) }, (t) => ease(Math.min(1, Math.max(0, t / 100))), spring(0.25, 0.75, 0.92, 1)],
      ["out", { x: 900, y: 600 }, (t) => 1 - ease(Math.min(1, Math.max(0, t / 100))), spring(0.2, 0.6, 1, 0.92)],
    ]) {
      const samples = await sample(phase, to);
      const nativeSnapshot = await untilSnapshot("native presentation records", (s) => s.windows[0]?.hoverPresentationTrace?.some((p) => p.sequence === samples.at(-1)[3]), 3000, { fields: ["windows.hoverPresentationTrace"] });
      const records = nativeSnapshot.windows[0].hoverPresentationTrace;
      const bySequence = new Map(records.map((p) => [p.sequence, p]));
      const mirrored = samples.filter((sample) => bySequence.has(sample[3]));
      assert.equal(mirrored.length, Math.min(128, samples.length), "the native ring mirrors the bounded sample tail");
      for (const [, opacity, scale, sequence, rect] of mirrored) {
        const native = bySequence.get(sequence);
        assert.equal(native.opacity, opacity, `presentation ${sequence} opacity`);
        assert.equal(native.scale, scale, `presentation ${sequence} scale`);
        assert.ok(near(native.rect, rect), `presentation ${sequence} frame`);
      }
      const endpoint = await untilSnapshot("native presentation endpoint", (s) => s.windows[0]?.hoverCard?.phase === (phase === "in" ? "shown" : "hidden"), 3000,
        { fields: ["windows.hoverCard", "windows.hoverPresentation"], hoverPresentation: [probe.x, probe.y, w * 0.75, w + 1, h * 0.75, h + 1] });
      if (phase === "in") {
        assert.ok(Math.abs(endpoint.windows[0].hoverPresentation.opacity - samples.at(-1)[1]) <= 0.02);
        assert.ok(Math.abs(endpoint.windows[0].hoverPresentation.scale - samples.at(-1)[2]) <= 0.02);
      }
      const opacity = fit(frames(samples, 1, (s) => s[1] > 0.001 && s[1] < 0.999), fade);
      const size = fit(frames(samples, 2, (s) => s[2] > 0.5 && s[1] > 0.02), scale);
      rep.say(`${phase}: the fade starts ${opacity.start.toFixed(1)} ms after the hover changes, off RN's curve by ${opacity.error.toFixed(3)} at worst; the scale ${size.start.toFixed(1)} ms, off by ${size.error.toFixed(4)}`);
      assert.ok(opacity.error < 0.04, `${phase} fade on RN's curve (${opacity.error})`);
      assert.ok(size.error < 0.004, `${phase} scale on RN's spring (${size.error})`);
      assert.ok(opacity.start < 40 && size.start < 40, `${phase} starts no later than RN's (${opacity.start}, ${size.start} ms)`);
      await sleep(600);
    }
  });

  await rep.check("a pinned folder's peek shows natively with its first eight tabs, and a click on one shows the tab", async () => {
    await point(900, 600);
    await gone("hover away");
    const ids = [];
    for (let i = 0; i < 10; i++) ids.push(await drive("newTab", "w1", { url: "data:text/html,<title>Peek" + i + "</title>", background: true }));
    await drive("pinTabs", ids, true);
    await sleep(800);
    const setup = { ids, folder: await drive("newTileFolder", ids) };

    assert.ok(setup.folder, "a folder made");
    await sleep(1200);
    const tile = await row(setup.folder);
    await point(tile.x + tile.width / 2, tile.y + tile.height / 2);
    const c = await shown(setup.folder);
    assert.equal(c.kind, "folder");
    assert.equal(c.frame[2], 264);
    assert.equal(c.title, "Folder · 10 tabs");
    assert.equal(c.more, "and 2 more");
    assert.equal(await rnCards(), 0, "RN draws no Dia card of its own");
    assert.equal(await rnCards(), 0, "RN draws no folder peek");
    const titles = Object.keys(c.buttons);
    assert.equal(titles.length, 8, `eight rows (${titles})`);
    const titleRow = titles.find((t) => t.includes("Peek2"));
    assert.ok(titleRow, `a row for the third tab (${titles})`);
    const [x, y, w, h] = c.buttons[titleRow];
    await point(x + w / 2, y + h / 2);
    await sleep(200);
    await click(x + w / 2, y + h / 2);
    await until("Peek 2 active", async () => await active() === setup.ids[2]);
    await gone("a click on a row");
  });

  await rep.check("scrolling the sidebar dismisses it, as RN's does", async () => {
    await point(900, 600);
    await gone("hover away");
    const extra = [];
    for (let i = 0; i < 30; i++) extra.push(await drive("newTab", "w1", { url: "data:text/html,<title>More " + i + "</title>", background: true, index: (await state()).windows.w1.tabIds.length }));
    try {
      await sidebar("scroll", { y: 0 });
      await sleep(600);
      await onRow("t6");
      await shown("t6");
      const after = await fixture("scrollSample");
      assert.ok(after.ms < 450, `sampled before a new hover intent could show (${after.ms} ms)`);
      assert.equal(after.hover, null, "the hover is dismissed");
      assert.notEqual(after.card?.phase, "shown", "the native card is leaving or gone");
      const afterSnapshot = await untilSnapshot("scroll dismisses native card", (s) => ["leaving", "hidden"].includes(s.windows[0]?.hoverCard?.phase));
      assert.notEqual(afterSnapshot.windows[0].hoverCard.phase, "shown");
    } finally {
      await drive("closeTabs", extra);
    }
  });
} finally {
  media.close();
  await app.quit();
  if (!keep) rmSync(join(scratch, "data"), { recursive: true, force: true });
}
process.exit(rep.summary() ? 0 : 1);
