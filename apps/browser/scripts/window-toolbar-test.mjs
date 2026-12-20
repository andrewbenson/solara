
import { sidebarSession, assertSidebarPosition } from "./sidebar-position-test.mjs";
import { copyFileSync, mkdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { parseArgs } from "node:util";
import { workspace, command } from "../../../scripts/lib/workspace-probe.mjs";
import { launch, sleep } from "../../../scripts/lib/instance.mjs";

const { values: flags, positionals } = parseArgs({ allowPositionals: true, options: { out: { type: "string" }, port: { type: "string" } } });
if (!positionals[0]) {
  console.error("usage: node window-toolbar-test.mjs <Solara.app> [--out <dir>] [--port 9796]");
  process.exit(2);
}
const out = resolve(flags.out ?? join(tmpdir(), "ac-window-toolbar"));
mkdirSync(out, { recursive: true });
const app = resolve(positionals[0]);

const data = join(out, "data");
rmSync(data, { recursive: true, force: true });
const page = (name, color) => `data:text/html,${encodeURIComponent(`<title>${name}</title><meta name="theme-color" content="${color}"><p>${name}</p>`)}`;
const tab = (id, url) => ({ id, url, title: id, favicon: null, pinned: false, muted: false, zoom: 1, customTitle: null, customIcon: null, pinnedUrl: null, navigation: null, openerId: null, createdAt: Date.now(), lastActiveAt: Date.now() });
const pages = { a: page("Tab-a", "#C0392B"), b: page("Tab-b", "#2471A3"), c: "https://example.com/c", d: "https://example.org/d" };
const ids = Object.keys(pages);
const fixture = sidebarSession({
    version: 2,
    profiles: { default: { id: "default", name: "Personal", color: "plum", icon: null, createdAt: 0 } },
    profileOrder: ["default"],
    orphanedProfileData: [],
    settings: { searchSuggestions: false, warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false, extendWebsiteColor: true, sidebarIconsOnly: false, hideToolbarWhileScrolling: false },
    windows: [{ id: "w1", profileId: "default", incognito: false, tabIds: ids, activeTabIds: { default: "a" }, sidebarOpen: true, frame: [100, 100, 1200, 800], createdAt: 0 }],
    windowOrder: ["w1"],
    focusedWindowId: "w1",
    tabs: ids.map((id) => ({ ...tab(id, pages[id]), windowId: "w1", profileId: "default" })),
    groups: [],
    splits: [],
    closedTabs: [],
    closedWindows: [],
});
const files = { "perf-probe": "" };
if (process.env.SOLARA_SWITCHES) {
  const switches = {};
  for (const part of process.env.SOLARA_SWITCHES.split(",")) {
    const [name, value] = part.split("=").map((value) => value.trim());
    if (name && value) switches[name] = !["off", "0", "false"].includes(value);
  }
  files["switches-cache.json"] = { version: 1, switches };
}
const instance = await launch(app, { data, port: Number(flags.port ?? 9796), session: fixture,
  onboarded: true, files, probe: true,
  env: { SOLARA_DRAW_WINDOWS: "1", ...(process.env.SOLARA_SWITCHES ? { SOLARA_SWITCHES: process.env.SOLARA_SWITCHES } : {}) } });
const fixtureAction = (action, args = {}) => instance.probe("layout.fixture", { action, windowId: "w1", ...args });
const dispatch = (method, ...args) => command(instance, method, ...args);

const untilSnapshot = async (what, accept, ms = 5000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    last = await instance.snapshot({ windowId: "w1" }).catch((error) => ({ error: error.message }));
    if (!last.error && await accept(last)) return last;
    await sleep(50);
  }
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};

const results = [];
const check = (name, ok, detail = "") => {
  results.push(ok);
  console.log(`${ok ? "ok  " : "FAIL"} ${name}${detail ? `  (${detail})` : ""}`);
};
async function nativeChecks() {
  const readShell = () => fixtureAction("describe");
  const waitShell = async (name, accept = () => true) => {
    const end = Date.now() + 15000;
    let last;
    while (Date.now() < end) {
      if (!instance.alive) throw new Error(`${name}: instance exited`);
      last = await readShell();
      if (last?.layout?.current && accept(last.layout)) return last;
      await sleep(100);
    }
    throw new Error(`${name}: native layout never matched (${JSON.stringify(last)})`);
  };
  const snapshot = async (name, shownIds, selected) => {
    const shell = await waitShell(name, (layout) => layout.selectedTabId === selected && shownIds.every((id) => layout.panes[id]));
    const snap = await untilSnapshot(name, (value) => {
      const window = value.windows[0];
      return window?.selectedTabId === selected && shownIds.every((id) => window.toolbarStates?.[id]?.hidden === false && window.toolbarHosts?.some((bar) => bar.tabId === id));
    }, 15000);
    const s = await workspace(instance);
    const state = { urls: Object.fromEntries(s.windows.w1.tabIds.map(id => [id, s.tabs[id]?.url])), autoHide: s.settings.hideToolbarWhileScrolling };
    const window = snap.windows[0];
    for (const id of shownIds) {
      const bar = window.toolbarHosts.find((bar) => bar.tabId === id);
      check(`${name}: ${id} is a mounted native toolbar`, !!bar && window.toolbarStates[id].tabId === id && window.toolbarStates[id].hidden === false);
      const expected = state.urls[id]?.startsWith("data:") ? "data:" : state.urls[id] || null;
      check(`${name}: ${id} uses the current page address`, snap.tabs.find((tab) => tab.id === id)?.url === expected && (!/^https?:/.test(state.urls[id]) || bar.urlHost === new URL(state.urls[id]).hostname), JSON.stringify({ url: expected, host: bar.urlHost }));
    }
    check(`${name}: native page endpoints agree`, shell.layout.maxError <= 0.5, JSON.stringify(shell.layout.errors));
    return { shell, snap, window, state };
  };
  const activate = async (id) => {
    await dispatch("activate", id);
    await waitShell(`activate ${id}`, (layout) => layout.selectedTabId === id);
    if (id === "a" || id === "b") {
      await fixtureAction("toolbarNavigation", { tabId: id });
    }
  };
  for (const enabled of [true, false]) {
    await dispatch("updateSettings", { hideToolbarWhileScrolling: enabled });
    for (const id of ["a", "b", "c", "d", "a"]) {
      await activate(id);
      const current = await snapshot(`${enabled ? "auto-hide" : "always shown"}: switch ${id}`, [id], id);
      check(`native switch ${id}: the single toolbar follows selection`, current.window.toolbarHosts.length === 1 && Object.keys(current.shell.layout.toolbarModes).length === 1);
      check(`native switch ${id}: the selected toolbar is shown`, current.shell.layout.toolbarModes[id] === "shown");
      const bar = current.window.toolbarHosts.find((bar) => bar.tabId === id);
      if (!enabled && ["a", "b"].includes(id)) check(`native switch ${id}: the site color reaches the toolbar`, bar.background === (id === "a" ? "#C0392B" : "#2471A3"), JSON.stringify(bar));
    }
  }
  await activate("a");
  const initial = await snapshot("native toolbar before style updates", ["a"], "a");
  const identity = initial.window.toolbarHosts.find((bar) => bar.tabId === "a").identity;
  for (const appearance of ["light", "dark"]) {
    for (const rail of [true, false]) {
      await dispatch("updateSettings", { appearance, hideToolbarWhileScrolling: false, sidebarIconsOnly: rail });
      await waitShell(`${appearance} sidebar motion`);
      await sleep(500);
      const current = await snapshot(`${appearance}: ${rail ? "rail" : "full sidebar"}`, ["a"], "a");
      const bar = current.window.toolbarHosts.find((bar) => bar.tabId === "a");
      check(`${appearance}: native ${rail ? "rail" : "full sidebar"} surface colors`, !bar.bare && bar.windowToolbar === true && bar.hairline === !rail && (rail ? bar.background === null && bar.stripes === null : bar.background === "#C0392B"), JSON.stringify(bar));
      check(`${appearance}: native style changes keep the toolbar view`, typeof identity === "string" && bar.identity === identity, String(bar.identity));
      const path = join(out, `native-${appearance}-${rail ? "rail" : "full"}.png`);
      const { artifact } = await instance.probe("view.capture", { windowId: "w1" });
      copyFileSync(join(instance.probeData ?? data, artifact), path);
      check(appearance + " native sidebar toolbar snapshot", !!artifact, path);
    }
  }
  await dispatch("updateSettings", { hideToolbarWhileScrolling: true });
  await activate("c");
  await snapshot("native c ready for scroll", ["c"], "c");
  const reported = (await fixtureAction("toolbarScroll", { tabId: "c" })).accepted;
  check("native current page registration accepts scrolling", reported === true);
  const collapsed = await waitShell("native scrolling collapses", (layout) => layout.toolbarModes.c === "collapsed" && Math.abs(layout.presentationFacts.c.top - 20) <= 0.5);
  check("native scrolling collapses the shown toolbar", collapsed.layout.toolbarModes.c === "collapsed");
  const stripHost = async () => (await fixtureAction("stripHost", { tabId: "c" })).host;
  check("collapsed strip shows the original host", await stripHost() === "example.com");
  check("native strip has no JavaScript style input", !(await instance.probe("storeUnavailable.state")).reactNativeStarted);
  {
    const url = "https://example.net/c";
    const report = (await fixtureAction("toolbarNavigation", { tabId: "c" })).accepted;

    if (!report || report.error) throw new Error(`native navigation report failed: ${JSON.stringify(report)}`);
    await untilSnapshot("navigation committed with the new collapsed strip host", async (value) =>
      value.tabs.some((tab) => tab.id === "c" && tab.url === url) && await stripHost() === "example.net");
    await waitShell("strip stayed collapsed after the navigation report", (layout) => layout.toolbarModes.c === "collapsed");
    check("collapsed strip updates after native navigation", await stripHost() === "example.net");
  }
  await activate("d");
  check("native next tab has a shown toolbar", (await snapshot("native next tab", ["d"], "d")).shell.layout.toolbarModes.d === "shown");
  await activate("c");
  check("native returning to a scrolled tab reveals its toolbar", (await snapshot("native returned tab", ["c"], "c")).shell.layout.toolbarModes.c === "shown");
  const opened = await dispatch("newTab", "w1");
  await snapshot("native new tab", [opened], opened);
  await dispatch("closeTab", opened);
  await waitShell("native closed new tab", (layout) => layout.selectedTabId !== opened);
  const afterClose = (await workspace(instance)).windows.w1.activeTabIds.default;
  await snapshot("native toolbar after close", [afterClose], afterClose);
  const split = await dispatch("createSplit", ["a", "b"]);
  await dispatch("activate", "a");
  const paired = await snapshot("native split toolbars", ["a", "b"], "a");
  check("native split has exactly one toolbar for each pane", paired.window.toolbarHosts.map((bar) => bar.tabId).sort().join() === "a,b");
  await fixtureAction("toolbarScroll", { tabId: "b" });
  const splitModes = await waitShell("native split independent scroll", (layout) => layout.toolbarModes.a === "shown" && layout.toolbarModes.b === "collapsed");
  check("native split toolbars have independent modes", splitModes.layout.toolbarModes.a === "shown" && splitModes.layout.toolbarModes.b === "collapsed");
  await dispatch("separateSplit", split);
  await dispatch("activate", "d");
  const unpaired = await snapshot("native split ended", ["d"], "d");
  check("native leaving split restores one selected toolbar", unpaired.window.toolbarHosts.length === 1);
  const mounts = await instance.probe("storeUnavailable.state");
  check("native toolbar checks use no React toolbar layout hosts", mounts.nativeOnly === true || mounts.reactNativeStarted === false);
}

try {

  await assertSidebarPosition(instance);
  await nativeChecks();

} catch (e) {
  check("run", false, e.message);
} finally {
  await instance.quit();
}
const failed = results.filter((r) => !r).length;
console.log(failed ? `${failed} of ${results.length} checks failed` : `all ${results.length} checks passed`);
process.exit(failed ? 1 : 0);
