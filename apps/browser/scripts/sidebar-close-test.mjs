import assert from "node:assert/strict";
import { sidebarSession, assertSidebarPosition } from "./sidebar-position-test.mjs";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { command, workspace, closeDriver } from "../../../scripts/lib/workspace-probe.mjs";
import { fixturePage } from "../../../scripts/lib/fixture-html.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error("usage: node sidebar-close-test.mjs <Debug Solara.app> [--port=<DevTools port>] [--no-sheets] [--keep-data]\n\nA sidebar row's close button and a middle click, through AppKit's event path: a list row closes and the active one hands over to the store's successor, a middle click closes, a pinned row's button first unloads it and then removes it with an Undo toast that brings it back, a middle click on a pinned tile unloads it, the top strip's button closes its tab, the last list tab beside pinned tabs leaves a fresh tab without asking, a window's only tab asks first in a sheet whose Cancel keeps it and whose Close Tab closes it, closing a window's last tab of one profile asks with each profile's count while closing one with a sibling in its profile asks nothing, and Move Tab to Profile asks in a sheet whose Escape leaves the tab; every sheet is the real one, answered through its keys, the native snapshot agreeing after each. --no-sheets leaves out the sheet cases, for builds whose winfo has no sheetWindow.");
  process.exit(2);
}
const appPath = resolve(appArg);
const port = args.find((a) => a.startsWith("--port="))?.slice(7);
const keep = args.includes("--keep-data");
if (keep) process.env.AC_KEEP_DATA = "1";
const scratch = mkdtempSync(join(tmpdir(), "ac-sidebar-close-"));
const rep = reporter(join(scratch, "sidebar-close-test.log"), { name: "sidebar-close-test" });

const server = createServer((req, res) => {
  const name = req.url.slice(1) || "root";
  res.writeHead(200, { "content-type": "text/html" });
  res.end(fixturePage(name, { bodyStyle: "font:40px sans-serif" }));
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const url = (name) => `http://127.0.0.1:${server.address().port}/${name}`;
const tab = (id, extra = {}) => ({ id, url: url(id), title: id.toUpperCase(), ...extra });
const soloFixture = session(sidebarSession({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "solo" } }],
  tabs: [{ id: "solo", url: "", title: "" }],
}));
const profilesFixture = session(sidebarSession({
  profiles: ["Personal", "Work"],
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "x", work: "o" } }],
  tabs: [{ id: "x", url: "", title: "" }, { id: "o", profileId: "work", url: "about:blank#o", title: "O" }],
}));
const profilesWithSiblingFixture = session(sidebarSession({
  profiles: ["Personal", "Work"],
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "x", work: "o" } }],
  tabs: [{ id: "x", url: "", title: "" }, { id: "o", profileId: "work", url: "about:blank#o", title: "O" }, tab("m")],
}));
const stripFixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [tab("a"), tab("b"), tab("d")],
  settings: { tabLayout: "top" },
});
const fixture = session(sidebarSession({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [
    tab("p1", { pinned: true, pinnedUrl: url("p1") }),
    tab("pr", { pinned: true, pinnedUrl: url("pr"), pinnedAsRow: true }),
    tab("a"), tab("b"), tab("c"), tab("d"), tab("e"),
  ],
}));

let app = null;
let data = null;
const inspect = (action, args = {}) => app.probe("sidebar.groupFixture", { windowId: "w1", action, ...args });
const st = () => workspace(app);
const settle = sleep;
const frame = (id) => app.probe("sidebar.row", { windowId: "w1", id }).then(reply => reply.frame);
const point = (x, y) => inspect("point", { x, y });
const mouse = (event, x, y) => inspect("mouse", { event, x, y, sheetWindow: null });
const shown = (s) => s.windows.w1.activeTabIds[s.windows.w1.profileId];

const press = async (kind, x, y) => { await mouse(kind + "down", x, y); await sleep(70); await mouse(kind + "up", x, y); };
const closeButton = (id) => frame(id).then((f) => {
  if (!f) return null;
  const x = Math.round(f.x + 30), y = Math.round(f.y + f.height / 2), cx = Math.round(f.x + f.width - 17);
  return point(x, y).then(() => settle(350)).then(() => point(cx, y)).then(() => settle(150)).then(() => press("", cx, y)).then(() => settle(600)).then(() => true);
});
const open = (id) => frame(id).then((f) => {
  if (!f) return null;
  const x = Math.round(f.x + Math.min(f.width / 2, 60)), y = Math.round(f.y + f.height / 2);
  return point(x, y).then(() => press("", x, y)).then(() => settle(700)).then(st).then(shown);
});
const middle = (id) => frame(id).then((f) => {
  if (!f) return null;
  const x = Math.round(f.x + Math.min(f.width / 2, 40)), y = Math.round(f.y + f.height / 2);
  return point(x, y).then(() => settle(250)).then(() => press("other", x, y)).then(() => settle(600)).then(() => true);
});
const restoredPin = async () => Object.values((await st()).tabs).filter((t) => t.windowId === "w1" && t.pinnedAsRow && (t.pinnedUrl || t.url).endsWith("/pr")).map((t) => t.id);
const view = async () => { const s = await st(); const w = s.windows.w1; return { shown: shown(s), tabs: w.tabIds.filter((id) => s.tabs[id]), live: w.tabIds.filter((id) => s.tabs[id] && !s.tabs[id].unloaded) }; };
const toast = async () => (await inspect("toast")).toast;

const untilSnapshot = async (what, accept, ms = 5000) => {
  const deadline = Date.now() + ms;
  let last;
  while (Date.now() < deadline) {
    last = await app.snapshot({ windowId: "w1" }).catch((error) => ({ error: error.message }));
    if (!last.error && last.consistent && accept(last)) return last;
    await sleep(100);
  }
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};
const untilView = async (what, accept, ms = 4000) => {
  const deadline = Date.now() + ms;
  let last;
  while (Date.now() < deadline) {
    last = await view();
    if (accept(last)) return last;
    await sleep(100);
  }
  throw new Error(`${what}: ${JSON.stringify(last)}`);
};

const untilRun = async (what, probe, ms = 4000) => {
  const deadline = Date.now() + ms;
  let last;
  while (Date.now() < deadline) {
    last = await probe();
    if (last) return last;
    await sleep(100);
  }
  throw new Error(`${what}: never seen`);
};

const ENV = { SOLARA_NATIVE_TOP_STRIP: "1" };
const sheets = !args.includes("--no-sheets");
const sheet = () => inspect("sheet");
const sheetKey = (info, chars, code) => inspect(code === 53 ? "escape" : "confirm", { sheetWindow: info.sheetWindow });
const untilSheet = (what, want) => untilRun(what, async () => { const info = await sheet(); return want(info) ? info : null; }, 6000);
async function start(name, fixtureSession) {
  data = join(scratch, name);
  app = await launch(appPath, { data, port, probe: true, session: fixtureSession, onboarded: true, env: ENV });
  rep.log(`${name}: pid ${app.pid}, data ${data}`);
  await sleep(1500);
  await inspect("prepare");
  if (sheets) assert.equal((await inspect("enableSheets")).enabled, true, "real sheets in this test instance");
}
async function stop() {
  await app.quit();
  app = null;
}
const stripTab = async (id) => {
  const deadline = Date.now() + 10000;
  let snap;
  while (Date.now() < deadline) {
    snap = await app.snapshot({ windowId: "w1", topStrip: true, fields: ["windows.topStrip"] }, { timeout: 2000 }).catch((error) => ({ error: error.message }));
    if (snap.windows?.[0]?.topStrip?.items?.items?.some((i) => i.kind === "tab")) break;
    await sleep(150);
  }
  const w = snap.windows?.[0];
  assert.ok(w?.topStrip?.items, `strip items: ${JSON.stringify(snap).slice(0, 600)}`);
  rep.log(`strip first item ${JSON.stringify(w.topStrip.items.items[0])}`);
  const item = w.topStrip.items.items.find((i) => i.kind === "tab" && (i.id === id || i.tabId === id || i.tabIds?.includes(id)));
  rep.log(`strip item ${id}: ${JSON.stringify(item)} strip ${JSON.stringify(w.topStrip.controls?.strip)}`);
  return { item, strip: w.topStrip.controls?.strip };
};

async function rows() {
  await start("rows", fixture);
  await assertSidebarPosition(app);
  await rep.check("the close button on a background row closes it and keeps the active tab", async () => {
    assert.equal(await closeButton("c"), true);
    const v = await untilView("c closed", (v) => !v.tabs.includes("c"));
    assert.equal(v.shown, "a");
    await untilSnapshot("native c closed", (s) => !s.windows[0]?.tabIds.includes("c") && s.windows[0]?.selectedTabId === "a");
  });
  await rep.check("the close button on the active row hands over to the store's successor", async () => {
    const before = await view();
    assert.equal(await closeButton("a"), true);
    const v = await untilView("a closed", (v) => !v.tabs.includes("a"));
    assert.ok(v.shown && v.shown !== "a" && before.tabs.includes(v.shown), `successor ${v.shown}`);
    await untilSnapshot("native successor", (s) => s.windows[0]?.selectedTabId === v.shown && !s.windows[0]?.tabIds.includes("a"));
    return `successor ${v.shown}`;
  });
  await rep.check("a middle click on a list row closes it", async () => {
    assert.equal(await middle("e"), true);
    await untilView("e closed", (v) => !v.tabs.includes("e"));
    await untilSnapshot("native e closed", (s) => !s.windows[0]?.tabIds.includes("e"));
  });
  await rep.check("a middle click on an open pinned row unloads it and keeps it", async () => {
    assert.equal(await open("pr"), "pr");
    await untilView("pr live", (v) => v.live.includes("pr"));
    assert.equal(await middle("pr"), true);
    await untilView("pr unloaded by the middle click", (v) => v.tabs.includes("pr") && !v.live.includes("pr"));
    await sleep(300);
    assert.ok((await view()).tabs.includes("pr"), "pr stays");
    assert.equal(await toast(), null, "no toast for an unload");
  });
  await rep.check("a pinned row's close button unloads it, then removes it with an Undo toast that restores it", async () => {
    assert.equal(await open("pr"), "pr");
    await untilView("pr live", (v) => v.live.includes("pr"));
    assert.equal(await closeButton("pr"), true);
    await untilView("pr unloaded", (v) => v.tabs.includes("pr") && !v.live.includes("pr"));
    assert.equal(await closeButton("pr"), true);
    await untilView("pr removed", (v) => !v.tabs.includes("pr"));
    assert.deepEqual(await toast(), { title: "Removed Pinned Tab", action: "Undo" });
    await inspect("undoToast");
    await sleep(1000);
    const back = await restoredPin();
    assert.equal(back.length, 1, `one restored pinned row: back`);
    await untilSnapshot("native pr back", (s) => s.windows[0]?.tabIds.includes(back[0]));
  });
  await rep.check("a middle click on a pinned tile unloads it and keeps it", async () => {
    assert.equal(await middle("p1"), true);
    await untilView("p1 unloaded", (v) => v.tabs.includes("p1") && !v.live.includes("p1"));
    await untilSnapshot("native p1 kept", (s) => s.windows[0]?.tabIds.includes("p1"));
  });
  await rep.check("closing the last list tab beside pinned tabs keeps the window and asks nothing", async () => {
    await command(app, "updateSettings", { warnBeforeClosingLastTab: true, warnBeforeClosingWindow: true });
    await sleep(200);
    for (const id of ["d"]) {
      assert.equal(await closeButton(id), true);
      await untilView(`${id} closed`, (v) => !v.tabs.includes(id));
    }
    const left = await view();
    rep.log(`before the last list tab: ${JSON.stringify(left)}`);
    const s = await st();
    const last = s.windows.w1.tabIds.filter(id => s.tabs[id] && !s.tabs[id].pinned);
    for (const id of last) {
      assert.equal(await closeButton(id), true);
      await sleep(400);
      assert.equal((await sheet()).sheet, "", `no sheet while closing ${id}`);
    }
    const v = await untilView("a fresh tab beside the pinned ones", (v) => v.tabs.length >= 1 && !last.some((id) => v.tabs.includes(id)));
    assert.ok((!!(await st()).windows.w1), "the window stays");
    return JSON.stringify(v);
  });
  await stop();
}

async function strip() {
  await start("strip", stripFixture);
  await rep.check("the top strip's close button closes its tab", async () => {
    const { item, strip } = await stripTab("d");
    assert.ok(item && strip, "d is a strip tab");
    const left = item.windowX ?? item.x ?? item.frame?.[0], width = item.width ?? item.w ?? item.frame?.[2];
    const y = Math.round(item.windowY + item.height / 2), hx = Math.round(left + width / 2);
    await point(hx, y);
    const xs = Array.from({ length: Math.floor(width) }, (_, i) => Math.round(left) + i);
    const { hits } = await inspect("hits", { xs, ys: [y], sheetWindow: null });
    const buttons = hits.filter(([, , hit]) => hit.startsWith("SolaraUI.StripIconButton")).map(([x]) => x);
    assert.ok(buttons.length, `strip close button for d: ${JSON.stringify([...new Set(hits.map(([, , hit]) => hit.split(" < ")[0]))])}`);
    const cx = buttons[Math.floor(buttons.length / 2)];
    rep.log(`strip press at ${cx},${y} (hover ${hx})`);
    await point(cx, y);
    const result = await app.probe("input.click", { windowId: "w1", x: cx, y, asKey: true });
    assert.match(result.hit, /StripIconButton/);
    await sleep(700);
    await untilView("d closed from the strip", (v) => !v.tabs.includes("d"));
    await untilSnapshot("native d closed", (s) => !s.windows[0]?.tabIds.includes("d"));
  });
  await rep.check("a middle click on a strip tab leaves it open", async () => {
    const { item, strip } = await stripTab("b");
    assert.ok(item && strip, "b is a strip tab");
    const left = item.windowX ?? item.x ?? item.frame?.[0], width = item.width ?? item.w ?? item.frame?.[2];
    const x = Math.round(left + width / 2), y = Math.round(strip[1] + strip[3] / 2);
    await point(x, y);
    await sleep(250);
    await press("other", x, y);
    await sleep(900);
    const v = await view();
    rep.log(`after the strip middle click: ${JSON.stringify(v)}`);
    assert.ok(v.tabs.includes("b"), "b stays open");
    await untilSnapshot("native b kept", (s) => s.windows[0]?.tabIds.includes("b"));
  });
  await stop();
}

async function solo() {
  await start("solo", soloFixture);
  await rep.check("the last tab's close button asks first in a sheet on its window, a second press adds nothing, and Cancel keeps the tab", async () => {
    await command(app, "updateSettings", { warnBeforeClosingLastTab: true });
    await sleep(300);
    const s = await st();
    const profile = s.profiles[s.windows.w1.profileId]?.name ?? null;
    assert.equal(await closeButton("solo"), true);
    const info = await untilSheet("the close sheet", (i) => i.sheet);
    rep.log(`sheet { sheet: info.sheet, text: info.sheetText }`);
    const text = info.sheetText.join(" | ");
    assert.ok(info.sheetText.includes("Close 1 tab?"), text);
    assert.ok(info.sheetText.includes(`This window has 1 tab open in your ${profile} profile.`), `profile ${profile}: ${text}`);
    for (const b of ["Close Tab", "Cancel", "Don’t ask me again"]) assert.ok(info.sheetText.includes(b), `${b}: ${text}`);
    await closeButton("solo");
    await sleep(500);
    assert.equal((await sheet()).sheetWindow, info.sheetWindow, "the same sheet after a second press");
    await sheetKey(info, "\\u001b", 53);
    await untilSheet("the sheet gone", (i) => !i.sheet);
    await sleep(800);
    assert.equal((await sheet()).sheet, "", "no second sheet after Cancel");
    assert.ok((await view()).tabs.includes("solo"), "Cancel keeps the tab");
    await untilSnapshot("native solo kept", (s) => s.windows[0]?.tabIds.includes("solo"));
    return `${info.sheetText.find((t) => t.startsWith("This window"))}`;
  });
  await rep.check("a tab opened while the sheet is up keeps the window: Close Tab then closes only the tab, and the next close asks again", async () => {
    assert.equal(await closeButton("solo"), true);
    const info = await untilSheet("the close sheet", (i) => i.sheet);
    const added = (await inspect("sibling")).id;
    await untilRun("a second tab under the sheet", async () => ((await st()).windows.w1.tabIds.length === 2 || null), 4000);
    await sheetKey(info, "\\r", 36);
    await untilRun("solo closed", async () => (!(await st()).windows.w1?.tabIds.includes("solo") || null), 6000);
    await sleep(600);
    const left = ((await st()).windows.w1?.tabIds ?? null);
    assert.equal(left?.length, 1, `one tab left: left (added ${added})`);
    assert.equal((await sheet()).sheet, "", "the window stayed without a sheet");
    assert.equal(await closeButton(left[0]), true);
    const again = await untilSheet("the sheet asks again", (i) => i.sheet);
    await sheetKey(again, "\\u001b", 53);
    await untilSheet("the sheet gone again", (i) => !i.sheet);
    await untilSnapshot("native window kept", (s) => s.windows[0]?.tabIds.length === 1 && !s.windows[0].tabIds.includes("solo"));
  });
  await rep.check("Close Tab in the sheet closes the last tab and its window", async () => {
    const only = ((await st()).windows.w1.tabIds[0]);
    assert.equal(await closeButton(only), true);
    const info = await untilSheet("the close sheet again", (i) => i.sheet);
    await sheetKey(info, "\\r", 36);
    await untilRun("the window closed", async () => (!(await st()).windows.w1), 10000);
  });
  await stop();
}

async function profiles() {
  await start("profiles", profilesFixture);
  await rep.check("closing a window's last tab of one profile asks with every profile's count, and Cancel keeps them", async () => {
    await command(app, "updateSettings", { warnBeforeClosingWindow: true, warnBeforeClosingLastTab: false });
    await sleep(300);
    const before = ((await st()).windows.w1.tabIds);
    await closeDriver(app, "closeTab", { windowId: "w1" });
    const info = await untilSheet("the window sheet", (i) => i.sheet);
    const text = info.sheetText.join(" | ");
    rep.log(`window sheet ${text}`);
    assert.ok(info.sheetText.some((t) => /^Close \d+ tabs\?$/.test(t)), text);
    assert.ok(text.includes("Closing this window closes all tabs open across profiles:") && text.includes("in Personal") && text.includes("1 tab in Work"), text);
    assert.ok(info.sheetText.includes("Close All Tabs"), text);
    await sheetKey(info, "\\u001b", 53);
    await untilSheet("the window sheet gone", (i) => !i.sheet);
    assert.deepEqual(((await st()).windows.w1?.tabIds ?? null), before);
    return info.sheetText.find((t) => t.startsWith("Close "));
  });
  await rep.check("Move Tab to Profile asks in a sheet and Escape leaves the tab where it was", async () => {
    await command(app, "updateSettings", { warnBeforeMovingTabsToProfile: true });
    await command(app, "activate", "x");
    await sleep(400);
    await inspect("moveWork");
    const info = await untilSheet("the move sheet", (i) => i.sheet);
    const text = info.sheetText.join(" | ");
    rep.log(`move sheet ${text}`);
    for (const t of ["Move Tab to Profile?", "Moving tabs between profiles could result in some data being lost.", "Move Tab", "Cancel", "Don't warn me again"]) assert.ok(info.sheetText.includes(t), `${t}: ${text}`);
    await sheetKey(info, "\\u001b", 53);
    await untilSheet("the move sheet gone", (i) => !i.sheet);
    await sleep(500);
    const t = (await st()).tabs.x;
    assert.deepEqual([t.windowId, t.profileId], ["w1", "default"]);
    await untilSnapshot("native x unmoved", (s) => s.tabs.find((t) => t.id === "x")?.profileId === "default");
  });
  await stop();
}

async function profilesWithSibling() {
  await start("profiles-sibling", profilesWithSiblingFixture);
  await rep.check("closing a profile's tab while that profile has another in the window asks nothing and keeps the window", async () => {
    await command(app, "updateSettings", { warnBeforeClosingWindow: true, warnBeforeClosingLastTab: true });
    await command(app, "activate", "x");
    await sleep(400);
    await closeDriver(app, "closeTab", { windowId: "w1" });
    await untilRun("x closed", async () => (!(await st()).windows.w1?.tabIds.includes("x") || null), 6000);
    await sleep(600);
    assert.equal((await sheet()).sheet, "", "no sheet");
    assert.deepEqual(((await st()).windows.w1?.tabIds.filter((id) => id !== "x") ?? null), ["o", "m"]);
    await untilSnapshot("native x closed, window kept", (s) => s.windows[0]?.tabIds.includes("m") && !s.windows[0].tabIds.includes("x"));
  });
  await stop();
}

try {
  await rows();
  await strip();
  if (sheets) {
    await solo();
    await profiles();
    await profilesWithSibling();
  }
} finally {
  await app?.quit();
  server.close();
}
const passed = rep.summary();
if (!keep && passed) rmSync(scratch, { recursive: true, force: true });
else console.log(`data: ${scratch}`);
process.exit(passed ? 0 : 1);
