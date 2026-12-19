import { mkdirSync, rmSync } from "node:fs";
import { windowFixture } from "../../../scripts/lib/window-fixture.mjs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { parseArgs } from "node:util";
import assert from "node:assert/strict";
import { devtools, launch, sleep } from "../../../scripts/lib/instance.mjs";
import { loadingPageHtml } from "../../../scripts/lib/fixture-html.mjs";

const { values: flags, positionals } = parseArgs({ allowPositionals: true, options: { out: { type: "string" }, port: { type: "string" } } });
if (!positionals[0]) {
  console.error("usage: node hidden-pane-test.mjs <Solara.app> [--out <dir>]");
  process.exit(2);
}
const out = resolve(flags.out ?? join(tmpdir(), "ac-hidden-pane"));
mkdirSync(out, { recursive: true });
const app = resolve(positionals[0]);
const data = join(out, "data");
rmSync(data, { recursive: true, force: true });
const page = (name) => `data:text/html,<title>${name}</title><p>${name}-findme</p>`;
const tab = (id, url) => ({ id, url, title: id, favicon: null, pinned: false, muted: false, zoom: 1, customTitle: null, customIcon: null, pinnedUrl: null, navigation: null, openerId: null, createdAt: Date.now(), lastActiveAt: Date.now() });
const ids = ["a", "b", "c", "d"];
const fixture = {
    version: 2,
    profiles: { default: { id: "default", name: "Personal", color: "plum", icon: null, createdAt: 0 } },
    profileOrder: ["default"],
    orphanedProfileData: [],
    settings: { searchSuggestions: false, warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
    windows: [{ id: "w1", profileId: "default", incognito: false, tabIds: ids, activeTabIds: { default: "a" }, sidebarOpen: true, frame: [100, 100, 1200, 800], createdAt: 0 }],
    windowOrder: ["w1"],
    focusedWindowId: "w1",
    tabs: ids.map((id) => ({ ...tab(id, page(`Tab-${id}`)), windowId: "w1", profileId: "default" })),
    groups: [],
    splits: [],
    closedTabs: [],
    closedWindows: [],
  };

const unfinished = new Set();
const stillLoading = createServer((req, res) => {
  const name = req.url.slice(1);
  res.writeHead(200, { "content-type": "text/html" });
  res.write(loadingPageHtml(name));
  unfinished.add(res);
});
await new Promise((r) => stillLoading.listen(0, "127.0.0.1", r));
const loadingPage = (name) => `http://127.0.0.1:${stillLoading.address().port}/${name}`;

const port = Number(flags.port ?? 9795);
const switches = {};
for (const part of (process.env.SOLARA_SWITCHES ?? "").split(",")) {
  const [name, value] = part.split("=").map((text) => text.trim());
  if (name && value) switches[name] = !["off", "0", "false"].includes(value);
}
const instance = await launch(app, {
  data, port, session: fixture, onboarded: true, ready: false, probe: true,
  env: { SOLARA_DRAW_WINDOWS: "1", ...(process.env.SOLARA_SWITCHES ? { SOLARA_SWITCHES: process.env.SOLARA_SWITCHES } : {}) },
  files: { "perf-probe": "", ...(process.env.SOLARA_SWITCHES ? { "switches-cache.json": { version: 1, switches } } : {}) },
});
const fixtureWindow = windowFixture(instance, "w1");
const registrations = () => instance.probe("layout.fixture", { action: "registrations" });
const pane = (action, args = {}) => instance.probe("window.hiddenPane", { action, ...args });
const untilSnapshot = async (what, accept, ms = 8000) => {
  const end = Date.now() + ms;
  let last;
  do {
    if (!instance.alive) throw new Error(`${what}: the owned app exited`);
    if (end - Date.now() < 1000) break;
    last = await instance.snapshot({ windowId: "w1" }, { timeout: 1000 });
    assert.equal(last.schema, 1);
    if (Date.now() < end && last.consistent && await accept(last) && Date.now() < end) return last;
    await sleep(80);
  } while (Date.now() < end);
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};
const askFromPage = async (urlPart, expression) => {
  const end = Date.now() + 8000;
  let target = null;
  while (!target && Date.now() < end) {
    const list = await fetch(`http://127.0.0.1:${port}/json/list`).then((r) => r.json(), () => []);
    target = list.find((t) => t.type === "page" && t.url.includes(urlPart)) ?? null;
    if (!target) await sleep(200);
  }
  if (!target) throw new Error(`no DevTools target for ${urlPart}`);
  const cdp = await devtools(target);
  try {
    await cdp.send("Runtime.evaluate", { expression, userGesture: true, returnByValue: true });
  } finally {
    cdp.close();
  }
};
const results = [];
const check = (name, ok, detail = "") => {
  results.push(ok);
  console.log(`${ok ? "ok  " : "FAIL"} ${name}${detail ? `  (${detail})` : ""}`);
};
try {
  await instance.waitForSnapshot({ windowId: "w1" }, (s) => s.hostedKinds.includes("panePrompts"));
  await fixtureWindow.activate("b");
  await untilSnapshot("B loaded", async (s) => s.tabs.some((t) => t.id === "b" && t.title === "Tab-b") &&
    (await registrations()).some((page) => page.tabId === "b"));
  await fixtureWindow.activate("a");
  await untilSnapshot("A remains selected", (s) => s.windows[0]?.selectedTabId === "a");
  check("tab B's pane stays mounted while hidden", (await registrations()).some((page) => page.tabId === "b"));
  const url = loadingPage("HiddenLoad");
  await fixtureWindow.navigate("b", url);
  const hiddenChanges = await fixtureWindow.until("hidden tab loading", (view) =>
    view.tabs.b?.title === "HiddenLoad" && view.live.b?.isLoading && view.tabs.b, 15000);
  await pane("zoomFind");
  check("a hidden tab loads what it's sent to (its own tab's navigation)", hiddenChanges.url === url, hiddenChanges.title);
  const hiddenSnapshot = await untilSnapshot("hidden B navigation and zoom", (s) => s.tabs.some((t) => t.id === "b" && t.url === hiddenChanges.url && t.title === hiddenChanges.title && t.zoom === 1.5));
  const hiddenTab = hiddenSnapshot.tabs.find((t) => t.id === "b");
  assert.equal(hiddenTab.url, hiddenChanges.url);
  assert.equal(hiddenTab.title, hiddenChanges.title);
  assert.equal(hiddenTab.zoom, 1.5);
  const hiddenToolbar = hiddenSnapshot.windows[0].toolbarStates.b;
  check("nothing of B's toolbar renders while it's hidden", !hiddenToolbar || hiddenToolbar.hidden);
  await askFromPage("/HiddenLoad", "Notification.requestPermission(); true");
  await sleep(3000);
  await fixtureWindow.activate("b");
  const nativeShown = await untilSnapshot("B's visible toolbar and permission prompt", (s) =>
    s.windows[0]?.selectedTabId === "b" && s.windows[0].toolbarStates.b?.hidden === false &&
    s.windows[0].paneOverlays?.tabs?.b?.permission?.hidden === false);
  const toolbar = nativeShown.windows[0].toolbarStates.b;
  const shown = {
    url: toolbar.url,
    zoom: toolbar.zoomLabel ? Number(toolbar.zoomLabel.match(/([0-9]+)%/)[1]) / 100 : 1,
    loading: toolbar.reloadIcon === "xmark",
    prompt: !nativeShown.windows[0].paneOverlays.tabs.b.permission.hidden,
  };
  check("shown: the URL it loaded while hidden", typeof shown.url === "string" && shown.url.includes("HiddenLoad"), shown.url);
  check("shown: its zoom", shown.zoom === 1.5, String(shown.zoom));
  check("shown: loading", shown.loading === true, String(shown.loading));
  const visibleFind = s => s.windows[0]?.overlays.some(overlay =>
    overlay.kind === "find" && overlay.tabId === "b" && overlay.visible);
  const withFind = await untilSnapshot("B's retained Find bar", visibleFind);
  check("shown: the find bar opened while hidden", visibleFind(withFind));
  check("shown: the permission prompt that came while hidden", shown.prompt === true);
  const shownSnapshot = await untilSnapshot("B shown with its native permission prompt", (s) => s.windows[0]?.selectedTabId === "b" && !!s.windows[0]?.toolbarStates?.b && s.windows[0]?.paneOverlays?.tabs?.b?.permission?.hidden === false);
  const shownTab = shownSnapshot.tabs.find((t) => t.id === "b");
  assert.ok(shownTab.url.includes("HiddenLoad"));
  assert.equal(shownTab.zoom, shown.zoom);
  {
    const toolbar = shownSnapshot.windows[0].toolbarStates.b;
    assert.equal(toolbar.tabId, "b");
    assert.equal(toolbar.hidden, false);
    assert.equal(toolbar.reloadIcon === "xmark", shown.loading);
    assert.equal(Number(toolbar.zoomLabel.match(/([0-9]+)%/)[1]) / 100, shown.zoom);
  }
  assert.equal(!shownSnapshot.windows[0].paneOverlays.tabs.b.permission.hidden, shown.prompt);

  const mounted = async (step) => {
    await untilSnapshot("mounted panes after " + step, async () => {
      const { expected } = await pane("expected");
      const actual = (await registrations()).map((page) => page.tabId).sort();
      return expected.join() === actual.join();
    });
    const { expected } = await pane("expected");
    assert.deepEqual((await registrations()).map((page) => page.tabId).sort(), expected);
  };
  const { tabId } = await pane("open");
  await mounted("open");
  await instance.probe("page.driver", { action: "closeTab", windowId: "w1", tabId: "c" });
  await mounted("close");
  await pane("retitle", { tabId });
  await fixtureWindow.activate(tabId);
  await mounted("switch");
} finally {
  await instance.quit();
  for (const res of unfinished) res.destroy();
  stillLoading.close();
}
process.exit(results.every(Boolean) ? 0 : 1);
