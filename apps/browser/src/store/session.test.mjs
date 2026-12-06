import assert from "node:assert/strict";
import { test } from "node:test";
const { useBrowser } = await import("../../test-fixtures/workspace/legacyWorkspace.ts");
const model = await import("../../test-fixtures/workspace/model.ts");
const { reloadHistory, startHistory, readSyncHistory } = await import("../lib/history.ts");
const stub = await import("../test-native/index.ts");

const S = () => useBrowser.getState();
const reset = () => S().hydrate({});
const view = (w) => model.viewTabIds(S(), w).map((id) => S().tabs[id].url);
const active = (w) => model.activeTabId(S(), w);

let clock = Date.now();
function at(fn) {
  const now = Date.now;
  Date.now = () => (clock += 1000);
  try {
    return fn();
  } finally {
    Date.now = now;
  }
}
const select = (id) => at(() => S().activate(id));

function windowWith(...hosts) {
  const w = at(() => S().createWindow({ url: `${hosts[0]}.com` }));
  const ids = [model.viewTabIds(S(), w)[0]];
  for (const h of hosts.slice(1)) ids.push(at(() => S().newTab(w, { index: S().windows[w].tabIds.length, url: `${h}.com` })));
  return { w, ids };
}

test("hydrate repairs dangling references", () => {
  S().hydrate({
    profiles: { default: { id: "default", name: "Personal", color: "plum", icon: null, createdAt: 0 } },
    windows: {
      w1: { id: "w1", profileId: "gone", incognito: false, tabIds: ["t1", "missing"], activeTabIds: { gone: "missing" }, sidebarOpen: true, frame: null, createdAt: 0 },
      w2: { id: "w2", profileId: "default", incognito: false, tabIds: [], activeTabIds: {}, sidebarOpen: true, frame: null, createdAt: 0 },
    },
    tabs: {
      t1: { id: "t1", windowId: "w1", profileId: "default", url: "https://a.com", title: "", favicon: null, pinned: false, muted: false, zoom: 1, customTitle: null, customIcon: null, navigation: null, openerId: null, createdAt: 0, lastActiveAt: 0 },
      t2: { id: "t2", windowId: "nowhere", profileId: "default", url: "https://b.com", title: "", favicon: null, pinned: false, muted: false, zoom: 1, customTitle: null, customIcon: null, navigation: null, openerId: null, createdAt: 0, lastActiveAt: 0 },
    },
    groups: { g: { id: "g", windowId: "w1", profileId: "default", name: "", icon: null, color: null, collapsed: false, pinned: false, tabIds: ["missing"], createdAt: 0 } },
  });
  assert.deepEqual(S().windowOrder, ["w1"]);
  assert.equal(S().windows.w1.profileId, "default");
  assert.equal(active("w1"), "t1");
  assert.equal(S().tabs.t2, undefined);
  assert.deepEqual(S().groups, {});
});

test("a reopened window's tabs wake with their back/forward list", () => {
  reset();
  S().createWindow({ url: "keep.com" });
  const w = S().createWindow({ url: "a.com" });
  const [a] = S().windows[w].tabIds;
  const b = S().newTab(w, { url: "b.com", background: true });
  const lazy = S().newTab(w, { url: "c.com", background: true, snapshot: { url: "https://c.com" } });
  S().updateTab(lazy, { navigation: null });
  S().closeWindow(w);
  S().reopenClosedWindow();
  const w2 = S().windowOrder.at(-1);
  const restored = S().windows[w2].tabIds.map((id) => S().tabs[id]);
  const [ra, rb, rc] = ["https://a.com", "https://b.com", "https://c.com"].map((url) => restored.find((tab) => tab.url === url));
  assert.match(ra.adoptId, new RegExp(`^restore:${a}$`), "the shown tab loads with its history");
  assert.match(rb.wakeAdoptId, new RegExp(`^restore:${b}$`), "the others keep it until they wake");
  assert.equal(rb.navigation, null);
  assert.equal(rc.wakeAdoptId, undefined, "a tab that never loaded has none");
  S().activate(rb.id);
  assert.match(S().tabs[rb.id].adoptId, new RegExp(`^restore:${b}$`));
  assert.equal(S().tabs[rb.id].wakeAdoptId, undefined);
});

test("profiles sharing data still share it after a save and reload", () => {
  reset();
  const a = S().createProfile({ name: "A" });
  const b = S().createProfile({ name: "B", shareWith: a });
  S().importHistory(b, [{ url: "https://a.com/", title: "A", visits: 1, lastVisit: Date.now() }]);
  const saved = JSON.parse(JSON.stringify({ profiles: S().profiles, profileOrder: S().profileOrder, history: S().history, bookmarks: S().bookmarks }));
  reset();
  assert.equal(model.engineProfile(b), b, "registry follows the loaded profiles");
  S().hydrate(saved);
  assert.equal(model.engineProfile(b), a);
  assert.equal(S().history[a], S().history[b]);
  assert.deepEqual(S().bookmarks.roots[a], S().bookmarks.roots[b]);
});

const flushEvents = () => new Promise((r) => setTimeout(r, 0));
const DAY = 86_400_000;


test("history is a view of Chrome's: visits, deletions and a relaunch all read back what Chrome has", async () => {
  reset();
  stub.docs.clear();
  stub.historyDbs.clear();
  const stop = startHistory();
  await reloadHistory();
  const urls = () => (readSyncHistory().history.default ?? []).map((h) => h.url);
  stub.chromeVisit("", "https://a.com/", "A");
  stub.chromeVisit("", "https://b.com/", "B");
  await flushEvents();
  assert.deepEqual(urls(), ["https://b.com/", "https://a.com/"]);
  assert.ok(readSyncHistory().historyReady.default);

  const { nativeDeleteHistoryUrls } = await import("@solara/settings");
  await nativeDeleteHistoryUrls("", ["https://a.com/"]);
  await flushEvents();
  assert.deepEqual(urls(), ["https://b.com/"], "gone from the view at once");
  await flushEvents();
  assert.equal(stub.chromeHistory("").has("https://a.com/"), false, "and from Chrome");
  await reloadHistory();
  assert.deepEqual(urls(), ["https://b.com/"], "a relaunch doesn't bring it back");

  const before = readSyncHistory().history.default;
  await reloadHistory();
  assert.deepEqual(readSyncHistory().history.default, before);
  stop();
});

test("⌘W on a pinned tab unloads its page; the tile stays with its title, icon and pinned URL", () => {
  reset();
  const { w, ids: [p, a] } = windowWith("mail", "a");
  S().togglePin(p);
  S().updateTab(p, { title: "Inbox", favicon: "data:mail" });
  select(p);
  S().closeTab(p);
  const tile = S().tabs[p];
  assert.ok(tile, "the pinned tab still exists");
  assert.equal(tile.pinned, true);
  assert.equal(tile.url, "https://mail.com");
  assert.equal(tile.title, "Inbox");
  assert.equal(tile.favicon, "data:mail");
  assert.equal(tile.navigation, null, "no page: its web view unmounts");
  assert.equal(tile.adoptId, undefined);
  assert.equal(tile.unloaded, true);
  assert.deepEqual(view(w), ["https://mail.com", "https://a.com"]);
  assert.equal(active(w), a);
});

test("holding ⌘W over pinned tiles keeps the window on a New Tab page: no unloaded page wakes", () => {
  reset();
  const { w, ids: [x] } = windowWith("x", "a");
  S().togglePin(x);
  select(x);
  const wakes = [];
  for (let i = 0; i < 10 && S().windows[w]; i++) {
    const before = S().tabs[x].navigation;
    S().closeTab(active(w));
    if (S().windows[w] && !before && S().tabs[x].navigation) wakes.push(i);
  }
  assert.deepEqual(wakes, [], "x.com never loads again");
  assert.ok(S().windows[w], "the pinned tile keeps the window");
  assert.equal(S().tabs[active(w)].url, "", "it shows a New Tab page");
  assert.equal(S().tabs[x].windowId, w);
  S().closeWindow(w);
  assert.deepEqual(S().parkedPins.default.tabs.map((t) => t.id), [x], "closing the window parks the tile for the profile's next window");
});

const sidebar = (w) =>
  model.viewTabIds(S(), w).filter((id) => model.inPinnedContainer(S(), id)).map((id) => {
    const t = S().tabs[id];
    const g = Object.values(S().groups).find((g) => g.tabIds.includes(id));
    return `${g ? `${g.name}/` : ""}${t.url}${t.navigation || t.adoptId ? " (loaded)" : ""}`;
  });

function pinnedWindow() {
  const { w, ids: [mail, docs, jira, wiki, a] } = windowWith("mail", "docs", "jira", "wiki", "a");
  S().togglePin(mail);
  S().togglePin(docs);
  const work = S().groupTabs([jira, wiki], { pinned: true });
  S().updateGroup(work, { name: "Work" });
  select(a);
  select(mail);
  return { w, mail, work };
}
const PINS = ["https://mail.com", "https://docs.com", "Work/https://jira.com", "Work/https://wiki.com"];

test("⌘W keeps a window with pinned tabs; close it, then ⌘N: the pinned tabs and pinned groups are back, in order, unloaded", () => {
  reset();
  const { w, mail, work } = pinnedWindow();
  assert.deepEqual(sidebar(w), ["https://mail.com (loaded)", "https://docs.com (loaded)", "Work/https://jira.com (loaded)", "Work/https://wiki.com (loaded)"]);
  for (let i = 0; i < 12 && S().windows[w]; i++) S().closeTab(active(w));
  assert.ok(S().windows[w], "the pinned tabs keep the window");
  S().closeWindow(w);
  assert.equal(S().windows[w], undefined, "the window closed");
  const n = S().createWindow();
  assert.deepEqual(sidebar(n), PINS, "same tiles, same order, the group still pinned, nothing loaded");
  assert.equal(S().tabs[active(n)].url, "", "the new window shows a New Tab page");
  assert.equal(S().tabs[mail].windowId, n, "same tab id (its key in sync)");
  assert.equal(S().groups[work].pinned, true);
  assert.deepEqual(S().parkedPins, {}, "the park is empty");
  const n2 = S().createWindow();
  assert.deepEqual(sidebar(n2), PINS, "a second window shows them too, unloaded copies (store/pinMirror.ts)");
});

test("⇧⌘T after the close, then ⌘N: no second set of pinned tabs", () => {
  reset();
  const { w } = pinnedWindow();
  S().closeWindow(w);
  S().reopenClosed(null);
  const restored = S().ui.focusedWindowId;
  assert.notEqual(restored, w);
  assert.deepEqual(sidebar(restored), PINS, "the reopened window has them");
  assert.deepEqual(model.viewTabIds(S(), restored).filter((id) => !model.inPinnedContainer(S(), id)).map((id) => S().tabs[id].url), ["https://a.com"]);
  const n = S().createWindow();
  assert.deepEqual(sidebar(n), PINS, "⌘N: the same pins, one copy each");
  assert.equal(Object.values(S().tabs).filter((t) => t.windowId === restored && t.url === "https://mail.com").length, 1, "no second set in the reopened window");
});

test("closing a window archives the tab active before the placeholder", () => {
  reset();
  const w = S().createWindow({ url: "https://first.example/" });
  const first = S().windows[w].tabIds[0];
  const second = S().newTab(w, { url: "https://second.example/" });
  S().activate(second);
  useBrowser.setState((s) => ({ tabs: { ...s.tabs, [first]: { ...s.tabs[first], lastActiveAt: 1, shownAt: 1 }, [second]: { ...s.tabs[second], lastActiveAt: 2, shownAt: 2 } } }));
  const placeholder = S().newTab(w, { index: 0 });
  S().updateTab(placeholder, { newTabPlaceholder: true });
  assert.equal(active(w), placeholder);
  S().closeWindow(w);
  const entry = S().closedWindows.at(-1);
  assert.deepEqual(entry.tabs.filter((tab) => tab.active).map((tab) => tab.url), ["https://second.example/"]);
});

test("window history and Reopen Closed Tab exclude a runtime placeholder", () => {
  reset();
  const w = S().createWindow({ url: "https://kept.example/" });
  const placeholder = S().newTab(w);
  S().updateTab(placeholder, { newTabPlaceholder: true });
  S().closeTab(placeholder);
  assert.equal(S().closedTabs.some((tab) => tab.tabId === placeholder), false);
  const next = S().newTab(w);
  S().updateTab(next, { newTabPlaceholder: true });
  S().closeWindow(w);
  assert.equal(S().closedWindows.at(-1).tabs.some((tab) => tab.tabId === next), false);
});

test("closing legacy blank windows leaves no window history", () => {
  for (const closeTab of [false, true]) {
    reset();
    const w = S().createWindow();
    const tab = active(w);
    assert.equal(S().tabs[tab].navigation, null);
    assert.equal(S().tabs[tab].engine, undefined);
    if (closeTab) S().closeTab(tab);
    else S().closeWindow(w);
    assert.equal(S().windows[w], undefined);
    assert.equal(S().closedWindows.length, 0);
    assert.equal(S().closedTabs.length, 0);
  }
});

test("closing a blank Chromium window leaves no window history, as on main", () => {
  for (const loaded of [false, true]) {
    reset();
    const w = S().createWindow();
    const tab = active(w);
    S().updateTab(tab, loaded ? { navigation: model.navigationTo("about:blank") } : { engine: "chromium" });
    S().closeWindow(w);
    assert.equal(S().closedWindows.length, 0);
  }
});
