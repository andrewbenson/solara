#!/usr/bin/env node
import { bookmarkProbe } from "../../../scripts/lib/bookmark-probe.mjs";
import { pageProbe } from "../../../scripts/lib/page-probe.mjs";
import assert from "node:assert/strict";
import { mkdtempSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const appArg = args.find((arg) => !arg.startsWith("--"));
if (!appArg || resolve(appArg).startsWith("/Applications/")) {
  console.error("usage: node apps/browser/scripts/bookmarks-bar-test.mjs <Debug Solara.app> [--keep-data]");
  process.exit(2);
}
const scratch = mkdtempSync(join(tmpdir(), "ac-bookmarks-bar-"));
const rep = reporter(join(scratch, "bookmarks-bar-test.log"), { name: "bookmarks-bar-test" });
const server = createServer((request, response) => {
  response.writeHead(200, { "content-type": "text/html" });
  response.end(`<title>Bookmark fixture</title><p>${request.url.replace(/[<>&]/g, "")}</p>`);
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const base = `http://127.0.0.1:${server.address().port}`;
const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1200, 800], sidebarOpen: true, tabLayout: "sidebar", activeTabIds: { default: "a" } }],
  tabs: [{ id: "a", url: `${base}/initial`, title: "Initial" }],
  settings: { tabLayout: "sidebar", bookmarksBar: "always", hideBookmarksBarImport: false, warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false, searchSuggestions: false },
});
let app;
let bookmarks;
let pages;
const drive = (...args) => bookmarks.drive(...args);
const bar = async (operation, args = {}) => {
  const result = await drive("bookmarkBar", { operation, ...args });
  return operation === "input" ? result.ok : JSON.parse(result.json);
};
const act = async (windowId, command) => (await drive("fixtureWindow", { windowId, command })).result;
const sheet = (number, command) => drive("bookmarkSheet", { number, command });
const promptsForWindow = async () => (await drive("bookmarkConfirmation")).prompts;
const nativeOnly = async () => assert.equal((await app.probe("storeUnavailable.state")).reactNativeStarted, false);
const setSettings = (values) => drive("bookmarkSettings", { values });

const editorState = async () => JSON.parse((await drive("bookmarkSurfaces")).pages).pages.find((page) => page.kind === "bookmarkForm" && page.windowId === "w1") ?? null;
const sidebar = async () => JSON.parse((await drive("bookmarkSurfaces")).sidebar);

const cancelEditor = () => act("w1", "keys:0:" + String.fromCharCode(27) + ":53");
const run = async (body) => {
  const workspace = await app.probe("settings.workspace", { action: "state" });
  return body({ ...workspace, bookmarks: await bookmarks.document() });
};

const until = async (what, body, accept = (value) => !!value, timeout = 8000, evalTimeout = 3000) => {
  const deadline = Date.now() + timeout;
  let last;
  while (Date.now() < deadline) {
    if (!app.alive) throw new Error(`${what}: app exited`);
    last = await run(body, evalTimeout);
    if (accept(last)) return last;
    await sleep(80);
  }
  throw new Error(`${what}: timed out (${JSON.stringify(last)})`);
};
const layout = (windowId = "w1") => bar("layout", { windowId });
const menu = (trigger, id = null) => bar("menu", { trigger, id });
const key = (key, id, modifiers = 0, fullKeyboardAccess = true) => bar("key", { key, id, modifiers, fullKeyboardAccess });
const drop = (payload, x, id = null) => bar("drop", { x, id, payload: JSON.stringify(payload) });
const accessibility = () => bar("accessibility");

const choose = async (trigger, id, choiceId) => {
  const result = await bar("choose", { trigger, id, choice: choiceId });
  assert.equal(result.accepted, true, `${trigger} accepts ${choiceId}`);
  return result;
};
const menuRows = (items) => items.map((item) => item.separator ? { separator: true } : {
  title: item.title,
  choiceId: item.choiceId ?? item.id ?? null,
  symbol: item.symbol ?? null,
  enabled: item.enabled !== false,
  checked: item.checked === true,
  children: item.children == null ? [] : menuRows(item.children),
});
const row = (title, choiceId, options = {}) => ({ title, choiceId, symbol: null, enabled: true, checked: false, children: [], ...options });
const separator = { separator: true };
const barRows = (id = null, mode = "always") => [
  row("Add Page…", id ? `addPage:${id}` : "addPage"),
  row("Add Folder…", id ? `addFolder:${id}` : "addFolder"),
  separator,
  row("Manage Bookmarks", "manage"),
  row("Show Bookmarks Bar", "show", { children: [
    row("Always", "bar:always", { checked: mode === "always" }),
    row("On New Tab Only", "bar:newTab", { checked: mode === "newTab" }),
    row("Never", "bar:never", { checked: mode === "never" }),
  ] }),
];
const footerRows = (id, count, enabled = true) => [
  separator,
  row(`Open All (${count})`, `openAll:${id}`),
  row("Open All in New Window", `openAllWindow:${id}`),
  row("Open All in Incognito Window", `openAllIncognito:${id}`),
  row("Add to Sidebar as Group", `addGroup:${id}`, { enabled }),
];
const folderContextRows = (id, count, arc = false) => [
  row(`Open All (${count})`, `openAll:${id}`, { enabled: count > 0 }),
  row("Open All in New Window", `openAllWindow:${id}`, { enabled: count > 0 }),
  row("Open All in Incognito Window", `openAllIncognito:${id}`, { enabled: count > 0 }),
  row("Add to Sidebar as Group", `addGroup:${id}`, { enabled: count > 0 }),
  ...(arc ? [row("Restore Arc Folders as Groups", `restoreArc:${id}`)] : []),
  separator,
  row("Rename…", `rename:${id}`),
  row("Delete", `delete:${id}`),
  separator,
  ...barRows(id),
];
const input = async (action, id = null, modifiers = 0, x = null) => {
  assert.equal(await bar("input", { input: action, id, modifiers, x }), true, `${action} accepted`);
};
const visibleItem = async (id) => {
  const state = await until(`visible bookmark ${id}`, () => layout("w1"), (value) => value?.visible?.some((item) => item.id === id));
  return state.visible.find((item) => item.id === id);
};
let ids;
try {
  app = await launch(resolve(appArg), {
    data: join(scratch, "data"), fresh: true, onboarded: true, session: fixture, probe: true,
    keepData: args.includes("--keep-data"),
    env: { SOLARA_NATIVE_SHELL: "1" },

  });
  bookmarks = bookmarkProbe(app);
  pages = pageProbe(app);
  await pages.waitForWindows("w1");
  await bookmarks.ready();
  ids = await run(async (state) => {
    await setSettings({ bookmarksBar: "always", hideBookmarksBarImport: false });
    const roots = state.bookmarks.roots.default;
    await bookmarks.mutate("removeBookmarks", [...state.bookmarks.nodes[roots.bar].children, ...state.bookmarks.nodes[roots.other].children]);
    const [first, second, folder, ...overflow] = await bookmarks.mutate("addBookmarkTree", "default", [
      { title: "A", url: `${base}/first` },
      { title: "B", url: `${base}/second` },
      { title: "Folder", children: [
        { title: "Nested", url: `${base}/nested` },
        { title: "Nested folder", children: [{ title: "Deep link", url: `${base}/deep` }] },
      ] },
      ...Array.from({ length: 30 }, (_, index) => ({ title: "Overflow bookmark " + index, url: `${base}/overflow/` + index })),
    ]);
    const [nested, nestedFolder] = (await bookmarks.document()).nodes[folder].children;
    const [deepLink] = (await bookmarks.document()).nodes[nestedFolder].children;
    const [other] = await bookmarks.mutate("addBookmarkTree", "default", [
      { title: "Other entry", url: `${base}/other` },
    ], roots.other);

    return { ...roots, first, second, folder, nested, nestedFolder, deepLink, overflow, other }; }, 15000);
  await rep.check("launch-switch", async () => {
    const { kinds } = await drive("bookmarkSurfaces");
    assert.ok(kinds.includes("bookmarksBar"), "native bookmarks bar registered by default");
    await nativeOnly();
    assert.ok(await layout(), "Debug native layout available");

    return "native";
  });
  await rep.check("native-layout", async () => {
    const state = await until("overflow and Other layout", () => layout("w1"), (value) => value?.overflowShown && value.otherShown);
    const visible = state.visible.map((item) => item.id);
    assert.ok(visible.includes(ids.first) && visible.includes(ids.second) && visible.includes(ids.folder));
    assert.deepEqual([...visible, ...state.overflowIds], [ids.first, ids.second, ids.folder, ...ids.overflow]);
    assert.ok(state.overflowIds.length > 0);
    assert.equal(state.importShown, false);
    assert.equal(state.hintShown, false);
    for (const item of state.visible) assert.ok(item.frame.width > 0 && item.frame.height === 24);
    return state;
  });
  const destination = `${base}/first`;
  const reset = async () => {
    await run(async (state) => { for (const id of Object.keys(state.splits)) await drive("separateSplit", { id }); await pages.activate("w1", "a"); await pages.navigate("a", `${base}/initial`); return true; });
    await visibleItem(ids.first);
  };
  await rep.check("native-key-focus-order", async () => {
    await reset();
    const state = await layout();
    const ordered = [...state.visible.map((item) => item.id), "overflow", "other"];
    for (const [name, from, expected] of [
      ["Right", ids.first, ids.second],
      ["Left", ids.second, ids.first],
      ["Left", ids.first, ids.first],
      ["Home", ids.folder, ids.first],
      ["End", ids.first, "other"],
      ["Right", state.visible.at(-1).id, "overflow"],
      ["Left", "overflow", state.visible.at(-1).id],
      ["Left", "other", "overflow"],
      ["Right", "overflow", "other"],
      ["Right", "other", "other"],
    ]) {
      const result = await key(name, from);
      assert.equal(result.accepted, true, `${name} accepted from ${from}`);
      assert.equal(result.focusedId, expected, `${name} from ${from}`);
      assert.deepEqual(result.keyViews, ordered, "key views follow visual order");
    }
  });
  await rep.check("native-key-full-keyboard-access-gate", async () => {
    const result = await key("Right", ids.first, 0, false);
    assert.equal(result.accepted, false);
    assert.equal(result.focusedId, null);
    assert.deepEqual(result.keyViews, [], "Tab cannot enter the bar without Full Keyboard Access");
  });
  await rep.check("native-key-return-current-tab", async () => {
    await reset();
    const count = await run((state) => state.windows.w1.tabIds.length);
    assert.equal((await key("Return", ids.first)).accepted, true);
    await until("Return navigates current tab", async (state) => { return state.windows.w1.activeTabIds.default === "a" && state.tabs.a.url === destination; });
    assert.equal(await run((state) => state.windows.w1.tabIds.length), count);
  });
  await rep.check("native-key-command-return-background-tab", async () => {
    await reset();
    const before = await run(async (state) => { return [...state.windows.w1.tabIds]; });
    assert.equal((await key("Return", ids.first, 1 << 20)).accepted, true);
    const after = await until("Command-Return creates background tab", async (state) => { return { ids: state.windows.w1.tabIds, active: state.windows.w1.activeTabIds.default, tabs: state.tabs }; }, (value) => value.ids.length === before.length + 1);
    const created = after.ids.find((id) => !before.includes(id));
    assert.equal(after.tabs[created].url, destination);
    assert.equal(after.active, "a");
  });
  await rep.check("native-key-down-folder-menu", async () => {
    await reset();
    const result = await key("Down", ids.folder);
    assert.equal(result.accepted, true);
    assert.equal(result.focusedId, ids.folder);
    assert.equal(result.menu.trigger, "folder");
    assert.equal(result.menu.id, ids.folder);
    assert.equal(result.menu.highlightedId, `open:${ids.nested}`);
    assert.deepEqual(menuRows(await menu("open")), menuRows(await menu("folder", ids.folder)), "Down opens the 3a folder menu");
  });
  await rep.check("native-key-context-menu", async () => {
    const result = await key("F10", ids.first, 1 << 17);
    assert.equal(result.accepted, true);
    assert.equal(result.menu.trigger, "item");
    assert.equal(result.menu.id, ids.first);
    assert.deepEqual(menuRows(await menu("open")), menuRows(await menu("item", ids.first)), "Shift-F10 opens the 3a item context menu");
  });
  await rep.check("native-key-escape-page", async () => {
    const result = await key("Escape", ids.first);
    assert.equal(result.accepted, true);
    assert.equal(result.focusedId, null);
  });
  await rep.check("native-accessibility-tree", async () => {
    const state = await layout();
    const tree = await accessibility();
    assert.equal(tree.role, "AXToolbar");
    assert.equal(tree.label, "Bookmarks bar");
    assert.deepEqual(tree.children.map((child) => child.id), [...state.visible.map((item) => item.id), "overflow", "other"]);
    for (const child of tree.children) {
      assert.equal(child.role, "AXButton");
      assert.equal(child.subrole, null);
      assert.deepEqual(child.actions, ["AXPress", "AXShowMenu"]);
    }
    const first = tree.children.find((child) => child.id === ids.first);
    assert.equal(first.label, "A");
    assert.equal(first.help, `A\n${destination}`);
    assert.equal(tree.children.find((child) => child.id === ids.second).label, "B");
    const folder = tree.children.find((child) => child.id === ids.folder);
    assert.equal(folder.label, "Folder");
    assert.equal(folder.help, "Folder");
    assert.equal(folder.roleDescription, "folder");
    for (const child of tree.children.slice(3, -2)) {
      const index = ids.overflow.indexOf(child.id);
      assert.ok(index >= 0);
      assert.equal(child.label, `Overflow bookmark ${index}`);
      assert.equal(child.help, `Overflow bookmark ${index}\n${base}/overflow/${index}`);
    }
    assert.equal(tree.children.at(-2).label, "More bookmarks");
    assert.equal(tree.children.at(-2).help, "More bookmarks");
    assert.equal(tree.children.at(-1).label, "Other Bookmarks");
    assert.equal(tree.children.at(-1).roleDescription, "folder");
  });
  await rep.check("plain-press-current-tab", async () => {
    await reset();
    const count = await run((state) => state.windows.w1.tabIds.length);
    await input("press", ids.first);
    await until("current tab navigation", async (state) => { return state.windows.w1.activeTabIds.default === "a" && state.tabs.a.url === destination; });
    assert.equal(await run((state) => state.windows.w1.tabIds.length), count);
  });
  for (const [name, flags, foreground] of [["command-background-tab", 1 << 20, false], ["shift-command-foreground-tab", (1 << 20) | (1 << 17), true]]) {
    await rep.check(name, async () => {
      await reset();
      const before = await run(async (state) => { return [...state.windows.w1.tabIds]; });
      await input("press", ids.first, flags);
      const after = await until(name, async (state) => { return { ids: state.windows.w1.tabIds, active: state.windows.w1.activeTabIds.default, tabs: state.tabs }; }, (value) => value.ids.length === before.length + 1);
      const created = after.ids.find((id) => !before.includes(id));
      assert.equal(after.tabs[created].url, destination);
      assert.equal(after.active, foreground ? created : "a");
    });
  }
  await rep.check("shift-new-window", async () => {
    await reset();
    const before = await run(async (state) => { return Object.keys(state.windows); });
    await input("press", ids.first, 1 << 17);
    const created = await until("new bookmark window", async (state) => { return Object.values(state.windows).map((window) => ({ id: window.id, url: state.tabs[window.activeTabIds[window.profileId]]?.url })); }, (value) => value.some((window) => !before.includes(window.id) && window.url === destination));
    const window = created.find((window) => !before.includes(window.id));
    assert.equal(window.url, destination);
    await run(async (state) => { await pages.closeWindow(window.id); return true; });
    await until("bookmark window closes", async (state) => { return !state.windows[window.id]; });
  });
  await rep.check("option-split", async () => {
    await reset();
    await input("press", ids.first, 1 << 19);
    const splits = await until("bookmark split", async (state) => { return Object.values(state.splits).map((split) => split.tabIds.map((id) => ({ id, url: state.tabs[id]?.url }))); }, (value) => value.some((tabs) => tabs.some((tab) => tab.id === "a") && tabs.some((tab) => tab.url === destination && tab.id !== "a")));
    assert.ok(splits.length > 0);
    await reset();
  });
  await rep.check("native-url-context-menu", async () => {
    assert.deepEqual(menuRows(await menu("item", ids.first)), [
      row("Open in New Tab", `tab:${ids.first}`),
      row("Open in New Window", `window:${ids.first}`),
      row("Open in Incognito Window", `incognito:${ids.first}`),
      row("Open in Split View", `split:${ids.first}`),
      separator,
      row("Edit…", `edit:${ids.first}`),
      row("Copy Link", `copy:${ids.first}`),
      row("Delete", `delete:${ids.first}`),
      separator,
      ...barRows(ids.first),
    ]);
  });
  await rep.check("native-folder-context-menu", async () => {
    assert.deepEqual(menuRows(await menu("item", ids.folder)), folderContextRows(ids.folder, 2));
  });
  await rep.check("native-blank-context-menu", async () => {
    assert.deepEqual(menuRows(await menu("blank")), barRows());
  });
  await rep.check("native-folder-tree-menu", async () => {
    assert.deepEqual(menuRows(await menu("folder", ids.folder)), [
      row("Nested", `open:${ids.nested}`, { symbol: "globe" }),
      row("Nested folder", `folder:${ids.nestedFolder}`, { symbol: "folder", children: [
        row("Deep link", `open:${ids.deepLink}`, { symbol: "globe" }),
        ...footerRows(ids.nestedFolder, 1),
      ] }),
      ...footerRows(ids.folder, 2),
    ]);
  });
  await rep.check("native-overflow-menu", async () => {
    const overflow = (await layout()).overflowIds;
    const titles = await run(async (state) => { return overflow.map((id) => state.bookmarks.nodes[id].title); });
    assert.deepEqual(menuRows(await menu("overflow")), overflow.map((id, index) => row(titles[index], `open:${id}`, { symbol: "globe" })));
  });
  await rep.check("native-other-menu", async () => {
    assert.deepEqual(menuRows(await menu("other")), [
      row("Other entry", `open:${ids.other}`, { symbol: "globe" }),
      ...footerRows(await run((state) => state.bookmarks.roots.default.other), 1),
    ]);
  });
  const menuFixtures = await run(async (state) => { const [empty, arc, sidebar, copy, doomed, many] = await bookmarks.mutate("addBookmarkTree", "default", [
      { title: "Empty folder", children: [] },
      { title: "Imported (Arc)", children: [
        { title: "Arc Work", children: [{ title: "Arc link", url: `${base}/arc` }] },
      ] },
      { title: "Menu group", children: [{ title: "Menu group link", url: `${base}/menu-group` }] },
      { title: "Tracked", url: `${base}/copy?keep=yes&utm_source=fixture&fbclid=fixture#section` },
      { title: "Delete me", url: `${base}/delete` },
      { title: "Many links", children: Array.from({ length: 16 }, (_, index) => ({ title: "Many " + index, url: `${base}/many/` + index })) },
    ]);
    const [arcFolder] = (await bookmarks.document()).nodes[arc].children;
    const [arcLink] = (await bookmarks.document()).nodes[arcFolder].children;
    await promptsForWindow();

    return { empty, arc, arcFolder, arcLink, sidebar, copy, doomed, many, otherRoot: state.bookmarks.roots.default.other }; }, 15000);
  await until("native menu fixture snapshot", () => menu("item", menuFixtures.many), (value) => Array.isArray(value) && value.some((item) => item.title === "Open All (16)"));
  await rep.check("native-empty-folder-menus", async () => {
    assert.deepEqual(menuRows(await menu("item", menuFixtures.empty)), folderContextRows(menuFixtures.empty, 0));
    assert.deepEqual(menuRows(await menu("folder", menuFixtures.empty)), [row("Empty", "empty", { enabled: false })]);
    const result = await bar("choose", { trigger: "item", id: menuFixtures.empty, choice: `openAll:${menuFixtures.empty}` });
    assert.equal(result.accepted, false, "disabled Open All cannot be chosen");
  });
  await rep.check("native-arc-folder-menu", async () => {
    assert.deepEqual(menuRows(await menu("item", menuFixtures.arc)), folderContextRows(menuFixtures.arc, 1, true));
  });
  await rep.check("native-copy-clean-link-without-clipboard", async () => {
    await nativeOnly();
    assert.equal((await choose("item", menuFixtures.copy, `copy:${menuFixtures.copy}`)).copyText, `${base}/copy?keep=yes#section`);
    await nativeOnly();
  });
  await rep.check("native-menu-open-current", async () => {
    await reset();
    await choose("folder", ids.folder, `open:${ids.nested}`);
    await until("tree choice navigates current tab", async (state) => { return state.tabs.a.url === `${base}/nested`; });
  });
  await rep.check("native-menu-open-new-tab", async () => {
    await reset();
    const before = await run(async (state) => { return [...state.windows.w1.tabIds]; });
    await choose("item", ids.first, `tab:${ids.first}`);
    const created = await until("context choice opens foreground tab", async (state) => { return { ids: state.windows.w1.tabIds, active: state.windows.w1.activeTabIds.default, tabs: state.tabs }; }, (value) => value.ids.length === before.length + 1);
    const added = created.ids.find((id) => !before.includes(id));
    assert.equal(created.active, added);
    assert.equal(created.tabs[added].url, destination);
  });
  for (const [action, incognito] of [["window", false], ["incognito", true]]) {
    await rep.check(`native-menu-open-${action}`, async () => {
      await reset();
      const before = await run(async (state) => { return Object.keys(state.windows); });
      await choose("item", ids.first, `${action}:${ids.first}`);
      const created = await until("context choice creates window", async (state) => { return Object.values(state.windows).map((window) => ({ id: window.id, incognito: !!window.incognito, urls: window.tabIds.map((id) => state.tabs[id]?.url) })); }, (value) => value.some((window) => !before.includes(window.id) && window.urls.includes(destination)));
      const window = created.find((window) => !before.includes(window.id) && window.urls.includes(destination));
      assert.equal(window.incognito, incognito);
      await run(async (state) => { await pages.closeWindow(window.id); return true; });
      await until("menu window closes", async (state) => { return !state.windows[window.id]; });
    });
  }
  await rep.check("native-menu-open-split", async () => {
    await reset();
    await choose("item", ids.first, `split:${ids.first}`);
    await until("context choice opens split", async (state) => { return Object.values(state.splits).some((split) => split.tabIds.includes("a") && split.tabIds.some((id) => id !== "a" && state.tabs[id]?.url === destination)); });
    await reset();
  });
  for (const [trigger, action, incognito] of [["folder", "openAll", false], ["item", "openAllWindow", false], ["other", "openAllIncognito", true]]) {
    await rep.check(`native-menu-${action}`, async () => {
      await reset();
      const folder = trigger === "other" ? menuFixtures.otherRoot : ids.folder;
      const urls = trigger === "other" ? [`${base}/other`] : [`${base}/nested`, `${base}/deep`];
      const before = await run(async (state) => { return { windows: Object.keys(state.windows), tabs: [...state.windows.w1.tabIds], confirms: (await promptsForWindow()).length }; });
      await choose(trigger, trigger === "other" ? null : folder, `${action}:${folder}`);
      if (action === "openAll") {
        const tabs = await until("Open All appends links", async (state) => { return state.windows.w1.tabIds.map((id) => ({ id, url: state.tabs[id]?.url })); }, (value) => value.length === before.tabs.length + urls.length);
        assert.deepEqual(tabs.filter((tab) => !before.tabs.includes(tab.id)).map((tab) => tab.url), urls);
      } else {
        const created = await until("Open All creates target window", async (state) => { return Object.values(state.windows).map((window) => ({ id: window.id, incognito: !!window.incognito, urls: window.tabIds.map((id) => state.tabs[id]?.url) })); }, (value) => value.some((window) => !before.windows.includes(window.id) && window.urls.length === urls.length && window.urls[0] === urls[0]));
        const window = created.find((window) => !before.windows.includes(window.id) && window.urls[0] === urls[0]);
        assert.deepEqual(window.urls, urls);
        assert.equal(window.incognito, incognito);
        await run(async (state) => { await pages.closeWindow(window.id); return true; });
        await until("Open All window closes", async (state) => { return !state.windows[window.id]; });
      }
      assert.equal(await run(async (state) => { return (await promptsForWindow()).length; }), before.confirms, "up to 15 links bypass confirmation");
    });
  }
  await rep.check("native-menu-open-all-confirmation", async () => {
    const before = await run(async (state) => ({ tabs: state.windows.w1.tabIds, confirms: (await promptsForWindow()).length }));

    await choose("item", menuFixtures.many, `openAll:${menuFixtures.many}`);
    const prompts = await until("large-folder confirmation", promptsForWindow, (value) => value.length > before.confirms);
    assert.deepEqual(prompts.at(-1), { title: "Open 16 tabs?", message: "This folder has a lot of bookmarks.", confirmTitle: "Open All", windowId: "w1" });
    assert.deepEqual(await run((state) => state.windows.w1.tabIds), before.tabs, "cancelled confirmation opens nothing");
  });
  await rep.check("native-menu-add-sidebar-group", async () => {
    const before = await run(async (state) => { return Object.keys(state.groups); });
    await choose("folder", menuFixtures.sidebar, `addGroup:${menuFixtures.sidebar}`);
    const group = await until("menu creates sidebar group", async (state) => { return Object.values(state.groups).find((group) => group.windowId === "w1" && group.pinned && group.name === "Menu group" && !before.includes(group.id)) ?? null; });
    assert.equal(group.tabIds.length, 1);
    assert.equal(await run(async (state) => { return !!state.bookmarks.nodes[menuFixtures.sidebar]; }), true);
  });
  await rep.check("native-menu-restore-arc-folders", async () => {
    const before = await run(async (state) => { return Object.keys(state.groups); });
    await choose("item", menuFixtures.arc, `restoreArc:${menuFixtures.arc}`);
    const group = await until("Arc folder restored as group", async (state) => { return Object.values(state.groups).find((group) => group.pinned && group.name === "Arc Work" && !before.includes(group.id)) ?? null; });
    assert.equal(group.tabIds.length, 1);
    await until("restored Arc bookmarks removed", async (state) => { return !state.bookmarks.nodes[menuFixtures.arc] && !state.bookmarks.nodes[menuFixtures.arcFolder] && !state.bookmarks.nodes[menuFixtures.arcLink]; });
  });
  for (const [action, id, folder] of [["edit", ids.first, false], ["rename", ids.folder, true]]) {
    await rep.check(`native-menu-${action}-editor`, async () => {
      await choose("item", id, `${action}:${id}`);
      const state = await until("bookmark editor request", () => editorState());
      assert.equal(state.bookmarkId, id);
      assert.equal(state.formKind, folder ? "renameFolder" : "editBookmark");
      assert.equal(state.windowId, "w1");
      await run(async (state) => { return cancelEditor(); });
      await until("bookmark editor closes", async (state) => { return editorState().then((state) => state === null); });
    });
  }
  assert.equal(await run(async (state) => { return act("w1", "alertSheets:1"); }), "1", "use native sheets in the hidden instance");
  for (const [trigger, context] of [["item", ids.first], ["blank", null]]) {
    await rep.check(`native-menu-add-page-${trigger}`, async () => {
      const expectedIndex = context ? await run((state) => state.bookmarks.nodes[ids.bar].children.indexOf(context) + 1) : null;
      await choose(trigger, context, context ? `addPage:${context}` : "addPage");
      const state = await until("Add Page editor request", () => editorState());
      assert.equal(state.bookmarkId, null);
      assert.equal(state.profileId, "default");
      assert.equal(state.folder, ids.bar);
      assert.equal(state.index ?? null, expectedIndex);
      await run(async (state) => { return cancelEditor(); });
      await until("Add Page editor closes", async (state) => { return editorState().then((state) => state === null); });
    });
    await rep.check(`native-menu-add-folder-${trigger}`, async () => {
      const title = context ? "Menu folder beside item" : "Menu folder at end";
      const before = await run(async (state) => { return [...state.bookmarks.nodes[ids.bar].children]; }, 10000);
      await until("previous folder sheet closed", async (state) => { return act("w1", "winfo").then(JSON.parse); }, (value) => !value?.sheetWindow, 15000, 10000);
      await choose(trigger, context, context ? `addFolder:${context}` : "addFolder");
      const info = await until("Add Folder sheet", async (state) => { return act("w1", "winfo").then(JSON.parse); }, (value) => !!value?.sheetWindow, 15000, 10000);
      for (const text of ["New Folder", "Create", "Cancel"]) assert.ok(info.sheetText.includes(text), JSON.stringify(info.sheetText));
      await run(async (state) => { return sheet(info.sheetWindow, `type:${title}`); }, 10000);
      await run(async (state) => { return sheet(info.sheetWindow, "keys:0:" + String.fromCharCode(13) + ":36"); }, 10000);
      const nodes = await until("Add Folder sheet creates bookmark", async (state) => { return state.bookmarks.nodes[ids.bar].children.map((id) => state.bookmarks.nodes[id]); },
        (value) => value.some((node) => node?.title === title && !before.includes(node.id)), 15000, 10000);
      const index = nodes.findIndex((node) => node?.title === title && !before.includes(node.id));
      const created = nodes[index];
      assert.equal(created.kind, "folder");
      assert.equal(created.parentId, ids.bar);
      if (context) assert.equal(nodes[index - 1]?.id, context);
      else assert.equal(index, nodes.length - 1);
      await run(async (state) => { await bookmarks.mutate("removeBookmark", created.id); return true; }, 10000);
      await until("folder cleanup published", async (state) => { return !state.bookmarks.nodes[ids.bar].children.includes(created.id); }, Boolean, 15000, 10000);
    });
  }
  await rep.check("native-menu-delete", async () => {
    await choose("item", menuFixtures.doomed, `delete:${menuFixtures.doomed}`);
    await until("Delete removes bookmark", async (state) => { return !state.bookmarks.nodes[menuFixtures.doomed]; });
  });
  await rep.check("native-menu-manage-bookmarks", async () => {
    await choose("blank", null, "manage");
    await until("Manage opens internal page", async (state) => { return state.tabs[state.windows.w1.activeTabIds.default]?.url === "solara://bookmarks"; });
  });
  await rep.check("native-menu-bar-modes", async () => {
    const tabId = await run(async (state) => { return (await drive("blankTab")).id; });
    await until("new tab is active", async (state) => { return state.windows.w1.activeTabIds.default === tabId; });
    for (const mode of ["newTab", "always", "never"]) {
      await until(`bar accepts ${mode}`, () => bar("choose", { trigger: "blank", choice: `bar:${mode}` }), (value) => value.accepted);
      await until("bar mode stored", async (state) => { return state.settings.bookmarksBar === mode; });
      if (mode === "never") await until("Never hides bar", () => layout("w1"), (value) => value === null);
      else await until("mode submenu checkmarks", () => menu("blank", null), (value) => Array.isArray(value) && value.at(-1)?.children?.find((item) => item.choiceId === `bar:${mode}`)?.checked);
      if (mode !== "never") assert.deepEqual(menuRows(await menu("blank")), barRows(null, mode));
    }
    await run(async (state) => { await setSettings({ bookmarksBar: "always" }); return true; });
    await until("bar visible again", () => layout("w1"));
    assert.deepEqual(menuRows(await menu("blank")), barRows());
  });
  await run(async (state) => { await bookmarks.mutate("removeBookmarks", [menuFixtures.empty, menuFixtures.sidebar, menuFixtures.copy, menuFixtures.many]); return true; });
  await reset();
    await nativeOnly();
  await rep.check("native-drop-link-between-items", async () => {
    const second = await visibleItem(ids.second);
    const before = await run((state) => state.bookmarks.nodes[ids.bar].children);
    const link = { url: `${base}/dropped-between`, title: "Dropped between" };
    const result = await drop({ items: [link] }, second.frame.x);
    assert.equal(result.accepted, true);
    assert.equal(result.parentId, ids.bar);
    assert.equal(result.index, 1);
    assert.deepEqual(result.items, [link]);
    const created = await until("dropped link inserted at index one", async (state) => { return state.bookmarks.nodes[ids.bar].children.map((id) => state.bookmarks.nodes[id]); }, (nodes) => nodes.length === before.length + 1 && nodes[1].url === link.url);
    assert.equal(created[1].title, link.title);
    assert.deepEqual(created.filter((node) => node.id !== created[1].id).map((node) => node.id), before);
    await run(async (state) => { await bookmarks.mutate("removeBookmark", created[1].id); return true; });
  });
  for (const [name, parent] of [["folder", ids.folder], ["other", await run((state) => state.bookmarks.roots.default.other)]]) {
    await rep.check(`native-drop-link-into-${name}`, async () => {
      await visibleItem(ids.folder);
      const before = await run(async (state) => { return [...state.bookmarks.nodes[parent].children]; });
      const link = { url: `${base}/dropped-${name}`, title: `Dropped into ${name}` };
      const result = await drop({ items: [link] }, 0, parent);
      assert.equal(result.accepted, true);
      assert.equal(result.parentId, parent);
      assert.equal(result.index, null);
      const children = await until(`dropped link appended to ${name}`, async (state) => { return state.bookmarks.nodes[parent].children.map((id) => state.bookmarks.nodes[id]); }, (nodes) => nodes.length === before.length + 1 && nodes.at(-1).url === link.url);
      assert.equal(children.at(-1).title, link.title);
      assert.deepEqual(children.slice(0, -1).map((node) => node.id), before);
      await run(async (state) => { await bookmarks.mutate("removeBookmark", children.at(-1).id); return true; });
    });
  }
  const tabDropState = () => run(async (state) => { const tab = state.tabs.a;
    return {
      tab: Object.fromEntries(["id", "url", "title", "profileId", "windowId", "pinned", "groupId"].map((key) => [key, tab[key] ?? null])),
      index: state.windows.w1.tabIds.indexOf("a"),
      windows: Object.values(state.windows).map((window) => ({ id: window.id, profileId: window.profileId, incognito: !!window.incognito, tabIds: [...window.tabIds], activeTabIds: { ...window.activeTabIds } })).sort((a, b) => a.id.localeCompare(b.id)),
    }; });
  const dragTabToBar = async (windowId, beforeId) => {
    if (windowId !== "w1") assert.ok((await drive("separateFixtureWindows", { target: windowId })).separate);
    const target = await until("native tab-drop target bar", () => layout(windowId), (value) => value?.frame?.height > 0 && value.visible.some((item) => item.id === beforeId));
    const source = await layout();
    const row = await until("sidebar source row", async (state) => { return sidebar().then((probe) => probe?.items.find((item) => item.kind === "row" && item.tabIds.length === 1 && item.tabIds[0] === "a") ?? null); }, (value) => value?.w > 0 && value.h > 0);
    const frames = await Promise.all(["w1", windowId].map(async (windowId) => (await drive("fixtureFrame", { windowId })).frame));
    const item = target.visible.find((item) => item.id === beforeId);
    const sx = Math.round(row.x + row.w / 2), sy = Math.round(row.y + row.h / 2 + source.contentOffsetY);
    const tx = frames[1][0] - frames[0][0] + target.frame.x + item.frame.x;
    const ty = frames[0][1] + frames[0][3] - frames[1][1] - frames[1][3] + target.frame.y + item.frame.y + item.frame.height / 2;
    const points = [[sx, sy], [sx + 10, sy + 6], [tx - 4, ty], [tx, ty], [tx, ty], [tx, ty]];
    const seen = [];
    let settled = false, failure;
    const evaluation = drive("windowDrag", { points }).then(() => sleep(points.length * 12 * 16 + 2400))
      .then(() => { settled = true; }, (error) => { failure = error; settled = true; });
    try {
      while (!settled) {
        if (!app.alive) throw new Error("tab drop: app exited");
        const snapshot = await app.snapshot({ tabDrag: true, fields: ["root.tabDrag"] }, { timeout: 1000 });
        if (snapshot.consistent && snapshot.tabDrag) seen.push(snapshot.tabDrag);
        await sleep(40);
      }
    } finally {
      await evaluation;
    }
    if (failure) throw failure;
    assert.ok(seen.some((drag) => drag.sourceWindow === "w1" && drag.tabIds.length === 1 && drag.tabIds[0] === "a" && drag.target?.kind === "bookmarks" && (windowId === "w1" || drag.overWindow === windowId)), `real tab drag reaches ${windowId} bookmarks bar: ${JSON.stringify(seen)}`);
    await until("native tab drag finishes", async () => (await app.snapshot({ tabDrag: true, fields: ["root.tabDrag"] })).tabDrag?.tabIds.length === 0);
  };
  const copiedTab = async (windowId) => {
    await reset();
    await until("source page title ready", async (state) => { return state.tabs.a.url === `${base}/initial` && state.tabs.a.title === "Bookmark fixture"; });
    const before = await run((state) => state.bookmarks.nodes[ids.bar].children);
    const source = await tabDropState();
    const profileId = await run((state) => state.windows[windowId].profileId);
    await dragTabToBar(windowId, ids.second);
    const nodes = await until("real tab drop creates bookmark between items", async (state) => { return state.bookmarks.nodes[ids.bar].children.map((id) => state.bookmarks.nodes[id]); }, (value) => value.length === before.length + 1 && value[1].url === source.tab.url);
    try {
      assert.equal(nodes[1].title, source.tab.title);
      assert.equal(nodes[1].parentId, await run((state) => state.bookmarks.roots[profileId].bar));
      assert.equal(nodes[1].parentId, ids.bar);
      assert.deepEqual(nodes.filter((node) => node.id !== nodes[1].id).map((node) => node.id), before);
      assert.deepEqual(await tabDropState(), source, "source tab, index, window, active tabs and window count stay unchanged");
    } finally {
      await run(async (state) => { await bookmarks.mutate("removeBookmark", nodes[1].id); return true; });
    }
  };
  await rep.check("native-drop-tab-copies-without-moving", () => copiedTab("w1"));
  await rep.check("native-drop-tab-copies-to-another-window-without-moving", async () => {
    const { id: w2 } = await drive("bookmarkWindow", { url: `${base}/drop-target` });
    await pages.waitForWindows(w2);
    try {
      await until("second regular window bar visible", () => layout(w2), (value) => value?.frame?.height > 0 && value.visible.some((item) => item.id === ids.second));
      await copiedTab(w2);
    } finally {
      await run(async (state) => { await pages.closeWindow(w2); return true; });
      await until("second window closes", async (state) => { return !state.windows[w2]; });
      await visibleItem(ids.second);
    }
  });
  await rep.check("native-drop-unsupported-tab-keeps-source-and-opens-no-window", async () => {
    const url = "about:blank";
    try {
      await run(async (state) => { await pages.activate("w1", "a"); await pages.navigate("a", url); return true; });
      await until("unsupported source ready", async (state) => { return state.tabs.a.url === "about:blank"; });
      const before = await run((state) => state.bookmarks);
      const source = await tabDropState();
      await dragTabToBar("w1", ids.second);
      assert.deepEqual(await run((state) => state.bookmarks), before, "unsupported tab creates no bookmark");
      assert.deepEqual(await tabDropState(), source, "rejected real tab drop preserves the tab and opens no window");
    } finally {
      await reset();
    }
  });
  await rep.check("native-drop-refuses-unsafe-and-non-url-payloads", async () => {
    const before = await run((state) => state.bookmarks);
    for (const payload of [
      { items: [{ url: "javascript:alert(1)", title: "Unsafe" }] },
      { items: [{ url: "file:///tmp/bookmark.html", title: "File" }] },
      { items: [{ url: "data:text/html,unsafe", title: "Data" }] },
      { text: "plain non-URL text" },
      { tabIds: ["missing-tab"] },
    ]) {
      const result = await drop(payload, 8);
      assert.equal(result.accepted, false, JSON.stringify(payload));
    }
    await sleep(200);
    assert.deepEqual(await run((state) => state.bookmarks), before);
  });
  await rep.check("native-drag-cancel", async () => {
    const before = await run((state) => state.bookmarks.nodes[ids.bar].children);
    await input("cancelDrag", ids.second, 0, 1);
    assert.deepEqual(await run((state) => state.bookmarks.nodes[ids.bar].children), before);
  });
  await rep.check("drag-reorders", async () => {
    await visibleItem(ids.second);
    await input("drag", ids.second, 0, 1);
    await until("bookmark reorder", async (state) => { return state.bookmarks.nodes[ids.bar].children; }, (value) => value[0] === ids.second && value[1] === ids.first);
  });
  await rep.check("drag-into-folder", async () => {
    const folder = await visibleItem(ids.folder);
    await input("drag", ids.second, 0, folder.frame.x + folder.frame.width / 2);
    await until("bookmark moves into folder", async (state) => { return state.bookmarks.nodes[ids.second].parentId === ids.folder && !state.bookmarks.nodes[ids.bar].children.includes(ids.second); });
    assert.ok(await run((state) => state.bookmarks.nodes[ids.folder].children.includes(ids.second)));
  });
  await rep.check("folder-to-sidebar", async () => {
    const before = await run(async (state) => { return Object.keys(state.groups); });
    const bar = await until("bookmark folder drag source", () => layout("w1"), (value) => value?.visible?.some((item) => item.id === ids.folder));
    const row = await until("bookmark folder drag destination", async (state) => { return sidebar().then((probe) => probe?.items.find((item) => item.kind === "row" && item.tabIds.includes("a")) ?? null); }, (value) => value?.w > 0 && value.h > 0);
    await input("drag", ids.folder, 0, row.x + row.w / 2 - bar.frame.x);
    const group = await until("folder becomes pinned sidebar group", async (state) => { return Object.values(state.groups).find((group) => group.windowId === "w1" && group.pinned && group.name === "Folder" && !before.includes(group.id)) ?? null; });
    const urls = await run(async (state) => { return group.tabIds.map((id) => state.tabs[id].url); });
    assert.ok(urls.includes(`${base}/nested`) && urls.includes(`${base}/deep`));
    assert.ok(await run((state) => state.bookmarks.nodes[ids.bar].children.includes(ids.folder)));
  });
  await rep.check("empty-import-and-hint", async () => {
    await run(async (state) => { await bookmarks.mutate("removeBookmarks", [...state.bookmarks.nodes[ids.bar].children]); await setSettings({ hideBookmarksBarImport: false }); return true; });
    await until("empty bar root", async (state) => { return state.bookmarks.nodes[ids.bar].children.length === 0; });
    await until("empty import button", () => layout("w1"), (value) => value?.importShown && !value.hintShown && value.otherShown);
    const tree = await accessibility();
    assert.deepEqual(tree.children.map((child) => child.id), ["import", "other"]);
    assert.equal(tree.children[0].label, "Import bookmarks");
    assert.equal(tree.children[0].role, "AXButton");
    assert.equal(tree.children[0].help, "Add bookmarks from another browser");
    assert.deepEqual(menuRows(await menu("import")), [row("Hide Import Bookmarks Button", "hide")]);
    await choose("import", null, "hide");
    await until("Hide Import choice updates settings", async (state) => { return state.settings.hideBookmarksBarImport === true; });
    await until("empty hint", () => layout("w1"), (value) => value?.hintShown && !value.importShown && value.otherShown);
    assert.equal(await run((state) => state.settings.hideBookmarksBarImport), true);
  });
  await rep.check("new-tab-only-visibility", async () => {
    await run(async (state) => { await pages.activate("w1", "a"); await pages.navigate("a", `${base}/initial`); await setSettings({ bookmarksBar: "newTab" }); return true; });
    await until("native bar hidden on a page", () => layout("w1"), (value) => value === null);
    const newTab = await run(async (state) => { return (await drive("blankTab")).id; });
    assert.ok(newTab);
    await until("native bar shown on New Tab", () => layout("w1"));
    assert.equal(await run((state) => state.tabs[state.windows.w1.activeTabIds.default].url), "");
  });
} catch (error) {
  rep.record("run", { error });
} finally {
  if (app) await app.quit();

  await new Promise((done) => server.close(done));
}
process.exitCode = rep.summary() ? 0 : 1;
