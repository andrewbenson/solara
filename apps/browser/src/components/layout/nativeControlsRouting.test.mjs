import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { test } from "node:test";

const require = createRequire(import.meta.url);
const ts = require("typescript");
const jsx = require("react/jsx-runtime");
const root = new URL("../../../../../", import.meta.url);

function compile(path, modules, source = readFileSync(new URL(path, root), "utf8")) {
  const exports = {};
  const { outputText } = ts.transpileModule(source, {
    fileName: path,
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022, jsx: ts.JsxEmit.ReactJSX },
  });
  new Function("require", "exports", outputText)((name) => modules[name] ?? {}, exports);
  return exports;
}

function fixture() {
  const effects = [];
  const state = { tabs: { a: { id: "a", profileId: "p", windowId: "w", zoom: 1.25 } }, history: { p: [] }, settings: {}, windows: {} };
  const f = { effects, state, shell: false, document: "document-a", menu: { tabId: "a", direction: -1, instance: 1, pageId: "a", document: "document-a", current: () => true, items: [{ key: "one", title: "One", url: "https://one.test", offset: -1 }] } };
  const useBrowser = (select) => select(state);
  useBrowser.getState = () => state;
  const useHistoryMenu = (select) => select(useHistoryMenu.getState());
  useHistoryMenu.getState = () => ({ menu: f.menu });
  const hooks = {
    memo: (fn) => fn, useEffect: () => {}, useMemo: (fn) => fn(), useCallback: (fn) => fn,
    useRef: (current) => ({ current }), useState: (value) => [typeof value === "function" ? value() : value, () => {}],
  };
  const page = { zoomStep: (step) => effects.push(["zoom", step]) };
  const theme = { dark: false, textPrimary: "ink", textSecondary: "dim", toolbarHover: "hover", toolbarPressed: "pressed", icon: "icon" };
  f.modules = {
    react: hooks,
    "react/jsx-runtime": jsx,
    "react-native": { View: "View", StyleSheet: { absoluteFill: {}, absoluteFillObject: {}, hairlineWidth: 0.5 }, Image: { resolveAssetSource: () => ({ uri: "mark" }) } },
    "zustand/react/shallow": { useShallow: (fn) => fn },
    "@solara/settings": { nativeToolbarAvailable: () => false, sidebarAddressBarAvailable: () => false, windowShellActive: () => f.shell, windowNativeLayout: () => false, NativePanelView: "NativePanelView", pageCommandReceipt: () => f.document },
    "../../lib/theme": { useTheme: () => theme },
    "../lib/theme": { useTheme: () => theme },
    "../../lib/webviews": { webviews: new Map([["a", page]]) },
    "../../store/browser": { useBrowser },
    "../store/browser": { useBrowser },
    "../../store/hooks": { useTab: (id) => state.tabs[id], useWindowId: () => "w" },
    "./windowLayout": { useNativeWindowPreferences: (_id, select) => select({ profileId: "p" }) },
    "./NativeToolbar": { NativeToolbar: "NativeToolbar" },
    "../primitives": { NEW_TAB_MARK: "mark" },
    "./controls": { PANEL: { inset: 16, iconSlot: 20 }, POPOVER_MARGIN: 8, Popover: "Popover" },
    "../layout/controls": { PANEL: {}, Popover: "Popover" },
    "../bookmarks/actions": {
      openModeFor: (e) => e.middle || e.metaKey ? (e.shiftKey ? "foreground" : "background") : e.altKey ? "split" : "current",
      openUrl: (...args) => effects.push(["url", ...args]),
    },
    "../pages/urls": { openInternalPage: (...args) => effects.push(["page", ...args]) },
    "./history": {
      useHistoryMenu,
      closeHistoryMenu: () => { f.menu = null; effects.push(["dismiss"]); },
      goToHistoryItem: (id, item) => effects.push(["history", id, item.key]),
    },
    "./nativePaneOverlays": { usePageFrame: () => ({ frame: null, ref: {}, onLayout: () => {} }), useNativePaneOverlay: (...args) => effects.push(["overlay", ...args]) },
    "../layout/nativePaneOverlays": { usePageFrame: () => ({ frame: null, ref: {}, onLayout: () => {} }), useNativePaneOverlay: (...args) => effects.push(["overlay", ...args]) },
    "../layout/pageState": { setPopover: (...args) => effects.push(["popover", ...args]) },
  };
  return f;
}



test("inline zoom supplies theme and placement to the native lifecycle owner", () => {
  const f = fixture();
  const { ZoomPopover } = compile("apps/browser/src/components/site/ZoomHost.tsx", f.modules);
  const view = ZoomPopover({ tabId: "a", top: 8, right: 8 });
  assert.equal(view.type, "NativePanelView");
  assert.deepEqual(JSON.parse(view.props.state).popover, { width: 236, top: 8, left: null, right: 8 });
  f.effects.length = 0;
  assert.equal(view.props.onPanelEvent, undefined);
  assert.equal(JSON.parse(view.props.state).tabId, "a");
  assert.deepEqual(f.effects, []);
});

test("inline history forwards native modifier actions and keeps background opens visible", () => {
  const f = fixture();
  const { HistoryPopover } = compile("apps/browser/src/components/layout/HistoryPopover.tsx", f.modules);
  const render = () => {
    const element = HistoryPopover({ tabId: "a", windowId: "w", anchors: { back: 80, forward: 100 } });
    return element.type(element.props);
  };
  const initial = f.menu;
  const reopen = () => {
    f.menu = { ...initial };
    const view = render();
    f.effects.length = 0;
    return view;
  };
  const view = render();
  assert.equal(view.type, "NativePanelView");
  assert.equal(JSON.parse(view.props.state).items[0].title, "One");
  f.effects.length = 0;
  view.props.onPanelEvent({ nativeEvent: { instance: f.menu?.instance ?? initial.instance, document: "document-a", kind: "open", index: 0, metaKey: true } });
  assert.deepEqual(f.effects, [["url", "https://one.test", "w", "background"]]);
  f.effects.length = 0;
  view.props.onPanelEvent({ nativeEvent: { instance: f.menu?.instance ?? initial.instance, document: "document-a", kind: "open", index: 0 } });
  assert.deepEqual(f.effects, [["dismiss"], ["history", "a", "one"]]);
  const reopened = reopen();
  view.props.onPanelEvent({ nativeEvent: { instance: f.menu?.instance ?? initial.instance, document: "document-a", kind: "fullHistory" } });
  assert.deepEqual(f.effects, []);
  reopened.props.onPanelEvent({ nativeEvent: { instance: f.menu?.instance ?? initial.instance, document: "document-a", kind: "fullHistory" } });
  assert.deepEqual(f.effects, [["dismiss"], ["page", "history", "w"]]);
  reopen().props.onPanelEvent({ nativeEvent: { instance: f.menu?.instance ?? initial.instance, document: "document-a", kind: "dismiss" } });
  assert.deepEqual(f.effects, [["dismiss"]]);
});

test("a delayed shell history event does not select a row from a reopened menu", () => {
  const f = fixture();
  f.shell = true;
  const handlers = {};
  f.modules.react.useEffect = (effect) => effect();
  f.modules["@solara/settings"].publishSettingsTopic = () => {};
  f.modules["../settings/nativeSettings"] = {
    addNativeSettingsHandlers: (next) => Object.assign(handlers, next),
  };
  const overlays = compile("apps/browser/src/components/layout/nativePaneOverlays.ts", f.modules);
  f.modules["./nativePaneOverlays"] = {
    ...overlays,
    usePageFrame: () => ({ frame: [0, 0, 300, 200], ref: {}, onLayout: () => {} }),
  };
  const { HistoryPopover } = compile("apps/browser/src/components/layout/HistoryPopover.tsx", f.modules);
  const render = () => {
    const element = HistoryPopover({ tabId: "a", windowId: "w", anchors: { back: 80, forward: 100 } });
    return element.type(element.props);
  };

  render();
  const eventFromFirstMenu = { instance: 1, document: "document-a", kind: "open", index: 0 };
  handlers["pane.history"]("w", "a", { instance: 1, document: "document-a", kind: "dismiss" });
  assert.equal(f.menu, null);
  f.menu = { tabId: "a", direction: 1, instance: 2, document: "document-a", pageId: "a", current: () => true, items: [{ key: "two", title: "Two", url: "https://two.test", offset: 1 }] };
  render();
  f.effects.length = 0;

  handlers["pane.history"]("w", "a", eventFromFirstMenu);

  assert.deepEqual(f.effects, []);
  f.document = "document-b";
  handlers["pane.history"]("w", "a", { ...eventFromFirstMenu, instance: 2 });
  assert.deepEqual(f.effects, []);
  f.document = "document-a";
  handlers["pane.history"]("w", "a", { ...eventFromFirstMenu, instance: 2 });
  assert.deepEqual(f.effects, [["dismiss"], ["history", "a", "two"]]);
});

test("native New Tab presentation updates the holder and rejects a delayed same-URL document", () => {
  const path = "apps/browser/src/components/layout/history.ts";
  const fixture = (source) => {
    const url = "https://first.test";
    const state = {
      tabs: { copy: { windowId: "w1", pageIn: "holder", url }, holder: { windowId: "w2", url, title: "First" } },
      updateTab: (id, patch) => Object.assign(state.tabs[id], patch),
    };
    const pages = { copy: {}, holder: { backToNewTab: true } };
    const handlers = {};
    let document = "first";
    compile(path, {
      "zustand": { create: (factory) => factory() },
      "@solara/settings": { pageCommandReceipt: () => document },
      "../../store/browser": { useBrowser: { getState: () => state, subscribe: () => {} } },
      "../settings/nativeSettings": { addNativeSettingsHandlers: (next) => Object.assign(handlers, next) },
      "../pageEvents": { publishPageContext: () => {} },
      "../pages/urls": { tabDestination: (tab) => tab.url, internalPageOf: () => null },
      "./pageState": { pageOf: (id) => pages[id], patchPage: (id, patch) => Object.assign(pages[id], patch) },
    }, source);
    const present = (showing) => handlers["pane.historyPresentation"]("holder", "w2", state.tabs.holder.url, showing, "first");
    const snapshot = () => structuredClone({ tabs: state.tabs, pages });
    return { present, snapshot, replaceDocument: () => { document = "second"; } };
  };

  const candidate = fixture();
  const initial = candidate.snapshot();
  candidate.present(true);
  const shown = candidate.snapshot();
  assert.equal(shown.tabs.holder.url, "");
  assert.equal(shown.tabs.copy.url, initial.tabs.copy.url);
  assert.equal(shown.pages.holder.newTabShown.url, initial.tabs.holder.url);
  candidate.present(false);
  const restored = candidate.snapshot();
  assert.equal(restored.tabs.holder.url, initial.tabs.holder.url);
  assert.equal(restored.pages.holder.newTabShown, null);
  candidate.replaceDocument();
  candidate.present(true);
  assert.deepEqual(candidate.snapshot(), restored);

  if (process.env.SOLARA_PAGE_EVENTS_BASELINE) {
    const source = execFileSync("git", ["show", `${process.env.SOLARA_PAGE_EVENTS_BASELINE}:${path}`], { cwd: root, encoding: "utf8" });
    const main = fixture(source);
    main.present(true);
    assert.deepEqual(main.snapshot(), shown);
    main.present(false);
    assert.deepEqual(main.snapshot(), restored);
  }
});

test("a refused native tab close does not fall through to a workspace write", async () => {
  const writes = [];
  const state = { tabs: { a: { id: "a", windowId: "w" } }, windows: { w: { id: "w" } }, peeks: {}, settings: {},
    closeTab: (...args) => writes.push(args) };
  const closeRequests = [];
  const { closeTab } = compile("apps/browser/src/lib/actions.ts", {
    "@solara/settings": { closeNativeWorkspaceTab: async (...args) => { closeRequests.push(args); return false; } },
    "../store/browser": { useBrowser: { getState: () => state } },
    "../store/nativeStore": { nativeOwnsWorkspace: () => true },
    "../store/model": { closesWindow: () => false },
    "../store/newTabBar": { windowClosingWithTab: () => undefined },
  });
  await closeTab("a", "b");
  assert.deepEqual(closeRequests, [["a", "b"]]);
  assert.deepEqual(writes, []);
});
