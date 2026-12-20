import { fixtureProbe } from "../../../scripts/lib/driver-b-probe.mjs";
import assert from "node:assert/strict";
import { pageProbe } from "../../../scripts/lib/page-probe.mjs";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { sidebarSession, assertSidebarPosition } from "./sidebar-position-test.mjs";
import { poolPage } from "../../../scripts/lib/fixture-html.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg || args.some(arg => arg.startsWith("--") && arg !== "--keep-data") || resolve(appArg).startsWith("/Applications/")) {
  console.error(`usage: node pool-e2e-test.mjs <Debug Solara.app under apps/browser/build-*> [--keep-data]

The page pool end to end (docs/native/page-contract.md › Checks), in a hidden instance under the native shell with
pane roots and the pool on (SOLARA_NATIVE_SHELL=1 SOLARA_SHELL_PANES=1 SOLARA_NATIVE_PAGES_POOL=1): the pool serves the
window's pages without a React Native renderer; the tab's handle reaches the page (evaluate, find and its match count,
zoom in and back, load and go back); the page's events reach the store (title, favicon, load progress partway and
then done); a page's notification reaches native diagnostics and its native response fires Chromium's page onclick
while another tab is active; a peek opens on its own pooled page and Open as Tab promotes that page into the window;
in a split, a click in the unfocused pane focuses it and a pane's close button closes its tab; a tab moved to another
profile, and back, gets a new page each time in the right profile (cookies prove it); and an engine change makes a new
page whose ready reaches the store, never one revived from an armed WebKit transfer, and that keeps keyboard focus
when the old page had it; going back from a page opened in a New Tab shows the New Tab with no page drawn under it, and
forward draws the page again (⌘[ and the swipe share that back); and a switch to a profile showing a New Tab draws no page from the previous profile, WebKit or
Chromium, while switching back draws its page again.`);
  process.exit(2);
}
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-pool-e2e-"));
const rep = reporter(join(scratch, "pool-e2e-test.log"), { name: "pool-e2e-test" });

const ICON = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg==", "base64");
const cookies = {};
const server = createServer((req, res) => {
  const path = req.url.split("?")[0].slice(1);
  cookies[path] = req.headers.cookie ?? "";
  if (path === "icon.png") {
    res.writeHead(200, { "content-type": "image/png" });
    return res.end(ICON);
  }
  if (path === "slow.png") return setTimeout(() => (res.writeHead(200, { "content-type": "image/png" }), res.end(ICON)), 2500);
  res.writeHead(200, { "content-type": "text/html", ...(path === "set" ? { "set-cookie": "who=A; Path=/; Max-Age=3600" } : {}) });
  const slow = path === "slow" ? `<img src="/slow.png?${Date.now()}">` : "";
  res.end(poolPage(path, slow));
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const origin = `http://127.0.0.1:${server.address().port}`;
const url = (n) => `${origin}/${n}`;
const fixture = session(sidebarSession({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [{ id: "a", url: url("one"), title: "ONE" }, { id: "b", url: url("two"), title: "TWO" }],
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
}));

let app;
let work;
const drive = (action, args = {}) => fixtureProbe(app, { action, windowId: "w1", ...args });
const command = async (name, ...args) => JSON.parse((await drive("commandFixture", { name, arguments: args })).json);
const stateOf = async () => (await drive("workspaceSnapshot")).data;
const run = async (body) => body(await stateOf());
const call = async (tabId, method, ...args) => (await drive("fixturePage", { tabId, method, arguments: args })).value;
const ev = async (tabId, expr) => {
  const value = await call(tabId, "evaluate", `post("result", JSON.stringify(${expr}))`);
  return typeof value === "string" ? JSON.parse(value) : value;
};
const go = (tabId, url, extra = {}) => drive("poolNavigate", { tabId, url, ...extra });
const live = async (tabId) => (await drive("poolPages")).pages.find((p) => p.tabId === tabId);

const until = async (what, body, ms = 10000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    last = await run(body).catch((e) => ({ error: String(e.message ?? e) }));
    if (last && !last.error) return last;
    await sleep(100);
  }
  throw new Error(`${what}: never true (last ${JSON.stringify(last)})`);
};
const json = JSON.stringify;
const untilSnapshot = async (what, accept, ms = 5000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    last = await app.snapshot({ windowId: "w1" }).catch((error) => ({ error: error.message }));
    if (!last.error && last.consistent && accept(last)) return last;
    await sleep(100);
  }
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};

try {
  app = await launch(resolve(appArg), {
    data: join(scratch, "data"), fresh: true, session: fixture, onboarded: true, probe: true,
    env: { SOLARA_NATIVE_SHELL: "1", SOLARA_SHELL_PANES: "1", SOLARA_NATIVE_PAGES_POOL: "1", SOLARA_TAB_POOL: "1" },

  });
  const pages = pageProbe(app);
  await pages.waitForWindows("w1");
  await until("page ONE", async (state) => { return state.tabs.a.title === "ONE" || null; }, 15000);

  await rep.check("the native pool serves the window's pages", async () => {
    const info = await drive("pageMapping", { tabId: "a" });
    assert.equal((await drive("workspaceStatus")).pool, true);
    assert.equal(info.mounted, true);
    assert.equal((await app.probe("storeUnavailable.state")).reactNativeStarted, false);

    return info;
  });

  await rep.check("evaluate reaches the page", async () => {
    const title = await run(async (state) => { return ev("a", "document.title"); });
    if (title !== "ONE") throw new Error(`document.title is ${json(title)}`);
    return title;
  });

  await rep.check("find reaches the page and its match count reaches the store", async () => {
    await run(async (state) => { await command("setFind", "a", { open: true, count: null, active: 0 }); return call("a", "find", "needle", true, false).then(() => true); });
    const find = await until("two matches", async (state) => { const f = state.find.a; return f && f.count === 2 ? f : null; });
    await run(async (state) => { await command("setFind", "a", { open: false, count: null, active: 0 }); return call("a", "stopFinding", true).then(() => true); });
    return find;
  });

  await rep.check("zoom in reaches the page and its zoom reaches the store; reset brings it back", async () => {
    await run(async (state) => { return call("a", "zoomStep", 1).then(() => true); });
    const zoomed = await until("zoomed in", async (state) => { const z = state.tabs.a.zoom; return z && z > 1 ? z : null; });
    const nativeZoomed = await untilSnapshot("native zoom", (state) => state.tabs.some((tab) => tab.id === "a" && Math.abs(tab.zoom - zoomed) <= 0.001));
    if (Math.abs(nativeZoomed.tabs.find((tab) => tab.id === "a").zoom - zoomed) > 0.001) throw new Error("native zoom differs from the store");
    await run(async (state) => { return call("a", "zoomStep", 0).then(() => true); });
    const reset = await until("zoom reset", async (state) => { const z = state.tabs.a.zoom; return !z || z === 1 ? { z: z ?? 1 } : null; });
    await untilSnapshot("native zoom reset", (state) => state.tabs.some((tab) => tab.id === "a" && Math.abs(tab.zoom - reset.z) <= 0.001));
    return { zoomed, reset: reset.z };
  });

  await rep.check("loadUrl and goBack reach the page; title and url come back through the store", async () => {
    await run(async (state) => { return call("a", "loadUrl", url("three")).then(() => true); });
    await until("THREE", async (state) => { return state.tabs.a.title === "THREE" && state.live.a?.canGoBack ? true : null; });
    await run(async (state) => { return call("a", "goBack").then(() => true); });
    const landed = await until("back to ONE", async (state) => { const t = state.tabs.a; return t.title === "ONE" && t.url === url("one") ? t.url : null; });
    await untilSnapshot("native back navigation", (state) => state.tabs.some((tab) => tab.id === "a" && tab.title === "ONE" && tab.url === landed));
    return landed;
  });

  await rep.check("the favicon event reaches the store", async () =>
    until("favicon", async (state) => { const t = state.tabs.a; return t.favicon ? String(t.favicon).slice(0, 60) : null; }));

  await rep.check("load progress reaches the store, partway and then done", async () => {
    await drive("pageProgressStart", { tabId: "a" });
    await call("a", "loadUrl", url("slow"));
    await until("load finished", (state) => state.tabs.a.title === "SLOW" && !state.live.a?.isLoading);
    await sleep(300);
    const { seen } = await drive("pageProgressEnd");

    if (!seen.some((p) => p > 0 && p < 1)) throw new Error(`no partial progress: ${json(seen)}`);
    if (![0, 1].includes(seen.at(-1))) throw new Error(`progress ended at ${seen.at(-1)}: ${json(seen)}`);
    return seen.slice(0, 12);
  });

  await rep.check("a native notification response reaches Chromium's pooled document listener", async () => {
    await drive("allowNotifications", { origin });
    await run(async (state) => { return ev("a", "(() => { window.__poolNotification = new Notification('Ping', { body: 'pool', tag: 'pool' }); window.__poolNotification.onclick = () => { document.title = 'CLICKED'; }; return true; })()"); });
    const shown = await until("the native notification is delivered and acknowledged", async (state) => { return drive("notificationSnapshot").then((value) => {
      if (!value.hub?.diagnosticsComplete || !value.hub.delivered) return null;
      const native = value.hub.delivered.find((row) => row.title === "Ping" && row.body === "pool");
      const route = value.routes?.find((row) => row.nativeID === native?.nativeID && row.accepted && !row.withdrawn && new URL(row.origin).origin === origin);
      const posted = value.hub.posts?.find((row) => row.nativeID === route?.nativeID && row.status === "accepted");
      const ack = value.hub.acks?.find((row) => row.nativeID === route?.nativeID && row.receipt === posted?.receipt && row.engineAccepted === true);
      return route && posted && ack ? { nativeID: route.nativeID, token: route.token, generation: route.generation } : null;
    }); });
    await pages.activate("w1", "b");
    await until("b active", async (state) => { return state.windows.w1.activeTabIds.default === "b" || null; });
    const response = await drive("notificationResponse", { nativeID: shown.nativeID });
    if (response?.accepted !== true) throw new Error(`native response rejected: ${json(response)}`);
    await until("Chromium dispatched the document onclick", async (state) => { return ev("a", "document.title").then((t) => t === "CLICKED" || null); });
    await run(async (state) => { await pages.activate("w1", "a"); return ev("a", "(() => { window.__poolNotification.close(); return true; })()"); });
    return shown;
  });

  await assertSidebarPosition(app);
  await rep.check("a Peek opens on its own page and Open as Tab promotes it into the window", async () => {
    const peekId = (await drive("openPeek", { tabId: "a", url: url("peeked") })).id;
    await until("the peek's page loads", async (state) => { const p = state.peeks.w1; return p && p.tabId === peekId && state.tabs[p.tabId]?.title === "PEEKED" ? true : null; });
    const inPeek = await run(async (state) => { return ev(peekId, "document.title"); });
    if (inPeek !== "PEEKED") throw new Error(`the peek's handle reads ${json(inPeek)}`);
    await run(async (state) => { return ev(peekId, "window.__peekIdentity = 9381"); });
    await drive("peekAction", { tabId: peekId, operation: "expand" });
    await until("promoted", async (state) => { return !state.peeks.w1 && state.windows.w1.tabIds.includes(peekId) && state.windows.w1.activeTabIds.default === peekId ? true : null; }, 5000);
    const after = await until("the promoted page still answers", async (state) => { return ev(peekId, "document.title").then((t) => t === "PEEKED" ? t : null); });
    const identity = await run(async (state) => { return ev(peekId, "window.__peekIdentity"); });
    if (identity !== 9381) throw new Error("promotion replaced the live document");
    await pages.activate("w1", "a");
    return { peekId, after };
  });

  await rep.check("Peek to Split keeps the live document", async () => {
    const peekId = (await drive("openPeek", { tabId: "a", url: url("split-peek") })).id;
    await until("split peek loaded", async (state) => { return state.tabs[peekId]?.title === "SPLIT-PEEK" || null; });
    await run(async (state) => { return ev(peekId, "window.__peekIdentity = 9382"); });
    await drive("peekAction", { tabId: peekId, operation: "split" });
    await until("peek joined a split", async (state) => { return !state.peeks.w1 && Object.values(state.splits).some((split) => split.tabIds.includes(peekId) && split.tabIds.includes("a")) || null; });
    const identity = await until("the split destination answers", async (state) => { return ev(peekId, "window.__peekIdentity"); });
    if (identity !== 9382) throw new Error("split promotion replaced the live document");
    const split = Object.values((await stateOf()).splits).find((split) => split.tabIds.includes(peekId));
    await drive("separateSplit", { id: split.id });
    await pages.closeTab("w1", peekId);
    await pages.activate("w1", "a");
  });


  await rep.check("a click in the unfocused split pane focuses it", async () => {
    await drive("splitTabs", { ids: ["a", "b"] });
    await pages.activate("w1", "a");
    const panes = await until("two panes placed", async (state) => { return drive("shellGeometry").then((d) => d.split && d.split.panes && d.split.panes.a && d.split.panes.b ? { card: d.card, panes: d.split.panes } : null); });
    await sleep(500);
    const [cx, cy] = panes.card;
    const [bx, by, bw, bh] = panes.panes.b;
    const x = Math.round(cx + bx + bw / 2), y = Math.round(cy + by + bh * 0.6);
    const click = await drive("windowClick", { x, y });
    if (!/RenderWidgetHostViewCocoa|WebContentsViewCocoa/.test(String(click.hit))) throw new Error(`the click at ${x},${y} landed on ${click.hit}`);
    await until("b focused", async (state) => { return state.windows.w1.activeTabIds.default === "b" || null; }, 3000);
    const native = await untilSnapshot("native split focus", (state) => state.windows[0]?.selectedTabId === "b" && ["a", "b"].every((id) => state.windows[0]?.split?.leaves?.[id]));
    if (native.windows[0].selectedTabId !== "b") throw new Error(`native selected ${native.windows[0].selectedTabId}`);
    return { at: [x, y], hit: click.hit };
  });

  await rep.check("a split pane's close button closes its tab and leaves the other one alone", async () => {
    const panes = await until("two panes placed", async (state) => { return drive("shellGeometry").then((d) => d.split && d.split.panes && d.split.panes.a && d.split.panes.b ? { card: d.card, panes: d.split.panes } : null); });
    const [cx, cy] = panes.card;
    const [ax, ay, aw] = panes.panes.a;
    const x = Math.round(cx + ax + aw - 8 - 15), y = Math.round(cy + ay + 20);
    const click = await drive("windowClick", { x, y });
    if (click.hit !== "ToolbarButtonView") throw new Error(`the click at ${x},${y} landed on ${click.hit}`);
    await until("a closed", async (state) => { return !state.tabs.a && !Object.keys(state.splits).length && state.windows.w1.tabIds.includes("b") || null; }, 3000);
    return { at: [x, y], hit: click.hit };
  });

  const loaded = (path, ms = 8000) => until(`${path} loaded`, async (state) => { return live("b").then((p) => p?.navigation?.url === url(path) && !p.navigation.isLoading ? { browser: p.ready?.browserId, engine: p.engine, back: p.navigation.canGoBack } : null); }, ms);
  const cookie = async (path) => {
    const end = Date.now() + 5000;
    while (!(path in cookies) && Date.now() < end) await sleep(50);
    return cookies[path];
  };

  await rep.check("a tab moved to another profile gets a new page in that profile, and moving it back makes another new page", async () => {
    await pages.activate("w1", "b"); await go("b", url("set"));
    await loaded("set");
    await go("b", url("home"));
    const home = await loaded("home");
    if ((await cookie("home")) !== "who=A") throw new Error(`the home profile sent ${json(cookies.home)}`);
    work = await command("createProfile", { name: "Work" });
    await drive("moveToProfile", { tabId: "b", profileId: work });
    await until("a new page for b", async (state) => { return live("b").then((p) => p?.ready && p.ready.browserId !== home.browser ? true : null); });
    await go("b", url("work"));
    const workPage = await loaded("work");
    if ((await cookie("work")) !== "") throw new Error(`the moved tab sent the home profile's cookie ${json(cookies.work)}`);
    await drive("moveToProfile", { tabId: "b", profileId: "default" });
    await until("another new page for b", async (state) => { return live("b").then((p) => p?.ready && ![home.browser, workPage.browser].includes(p.ready.browserId) ? true : null); });
    await go("b", url("back"));
    const back = await loaded("back");
    if ((await cookie("back")) !== "who=A") throw new Error(`back home the tab sent ${json(cookies.back)}`);
    return { home: home.browser, work: workPage.browser, back: back.browser };
  });

  await rep.check("an engine change makes a new page whose ready reaches the store", async () => {
    await go("b", url("w1"), { engine: "webkit" });
    const w1 = await loaded("w1");
    if (w1.engine !== "webkit") throw new Error(`engine ${w1.engine}`);
    return until("ready mapped", async () => {
      const { renderer, browserId } = await drive("pageMapping", { tabId: "b" });
      return renderer && renderer === browserId && browserId === (await live("b"))?.ready?.browserId && [renderer];
    }, 3000);
  });

  await rep.check("a transfer armed on a WebKit page doesn't bring it back after a round trip through Chromium", async () => {
    await go("b", url("w2"));
    await loaded("w2");
    await go("b", url("c1"), { engine: "chromium", transfer: true });
    const c1 = await loaded("c1");
    if (c1.engine !== "chromium") throw new Error(`engine ${c1.engine}`);
    await go("b", url("w3"), { engine: "webkit" });
    const w3 = await loaded("w3");
    if (w3.back) throw new Error("the WebKit page came back with its old history");
    return { c1: c1.browser, w3: w3.browser };
  });

  await rep.check("a page that had keyboard focus hands it to the page that replaces it", async () => {
    await go("b", url("f1"), { engine: "chromium" });
    await loaded("f1");
    const card = await run(async (state) => { return drive("shellGeometry").then((d) => d.card); });
    const click = await drive("windowClick", { x: card[0] + 300, y: card[1] + 300 });
    if (click.firstResponderAfter !== "RenderWidgetHostViewCocoa") throw new Error(`the click left focus on ${click.firstResponderAfter}`);
    await go("b", url("f2"), { engine: "webkit" });
    await loaded("f2");
    await run(async (state) => { return call("b", "evaluate", "window.__keys = []; addEventListener('keydown', (e) => __keys.push(e.key)); post('result', 'ok')"); });
    await drive("postKeys", { presses: [{ key: "k", keyCode: 40 }] });
    await sleep(300);
    const keys = await run(async (state) => { return call("b", "evaluate", "post('result', JSON.stringify(__keys))"); });
    if (!String(keys).includes("k")) throw new Error(`the new page got ${json(keys)}`);
    return { keys };
  });

  const drawnPages = async () => (await drive("drawnPages")).views.filter((v) => v.found && v.alpha > 0).map((v) => v.class);

  await rep.check("back to the New Tab a page came from draws no page, and forward draws it again", async () => {
    const target = url("from-new-tab");
    await command("switchProfile", "w1", "default"); await drive("blankTab");
    const tab = await until("a New Tab", async (state) => { const t = state.tabs[state.windows.w1.activeTabIds.default]; return t && !t.url && !t.navigation ? t.id : null; });
    await go(tab, target);
    await until("the page opened from the New Tab", async (state) => { return live(tab).then((p) => p?.navigation?.url === target && !p.navigation.isLoading || null); }, 10000);
    const before = await sleep(300).then(drawnPages);
    if (before.length !== 1) throw new Error(`before going back the card draws ${json(before)}`);
    await drive("workspaceCommand", { command: "back" });
    await until("the New Tab shown again", async (state) => { return state.tabs[tab].url === "" || null; });
    await sleep(500);
    const after = await drawnPages();
    if (after.length) throw new Error(`back on the New Tab the card still draws ${json(after)}`);
    await drive("workspaceCommand", { command: "forward" });
    await until("the kept page again", async (state) => { return state.tabs[tab].url === target || null; });
    const again = await sleep(500).then(drawnPages);
    if (again.length !== 1) throw new Error(`forward again draws ${json(again)}`);
    return { tab, before, after, again };
  });

  for (const engine of ["webkit", "chromium"]) {
    await rep.check(`a switch to a profile showing a New Tab draws no page from the previous profile (${engine})`, async () => {
      await command("switchProfile", "w1", "default"); await pages.activate("w1", "b"); await go("b", url(`switch-${engine}`), { engine: engine });
      const before = await loaded(`switch-${engine}`);
      if (before.engine !== engine) throw new Error(`engine ${before.engine}`);
      const shown = await sleep(300).then(drawnPages);
      if (shown.length !== 1) throw new Error(`before the switch the card draws ${json(shown)}`);
      await command("switchProfile", "w1", work);
      const window = (await stateOf()).windows.w1;
      if (!window.activeTabIds[window.profileId]) await drive("blankTab");
      const target = await until("the Work window on a New Tab", async (state) => { const w = state.windows.w1; const t = state.tabs[w.activeTabIds[w.profileId]]; return w.profileId === work && t && t.profileId === w.profileId && !t.navigation ? { tab: t.id, url: t.url } : null; });
      await untilSnapshot("native Work profile", (state) => state.windows.some((w) => w.id === "w1" && w.profileId !== "default"));
      await sleep(500);
      const after = await drawnPages();
      if (after.length) throw new Error(`the New Tab shows ${json(after)} from the previous profile`);
      await command("switchProfile", "w1", "default");
      const back = await until("b drawn again", async (state) => { return state.windows.w1.profileId === "default" || null; }).then(() => sleep(300)).then(drawnPages);
      if (back.length !== 1) throw new Error(`back on the home profile the card draws ${json(back)}`);
      return { engine, target, back };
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
