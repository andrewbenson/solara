import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { test } from "node:test";

const require = createRequire(import.meta.url);
const ts = require("typescript");
const root = new URL("../../../../../", import.meta.url);

function compile(path, modules) {
  const exports = {};
  const { outputText } = ts.transpileModule(readFileSync(new URL(path, root), "utf8"), {
    fileName: path,
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022, jsx: ts.JsxEmit.ReactJSX },
  });
  new Function("require", "exports", outputText)((name) => modules[name] ?? {}, exports);
  return exports;
}

function fixture() {
  const effects = [];
  const listeners = [];
  const replies = [];
  const state = {
    tabs: {}, windows: {}, live: {}, settings: { showSidebarButton: true }, ui: { focusedWindowId: "w" },
    toggleSidebar: (id) => effects.push(["sidebar", id]), openPanel: (...args) => effects.push(["search", ...args]),
    updateSettings: (patch) => { effects.push(["settings", patch]); Object.assign(state.settings, patch); },
    updateTab: (id, patch) => { effects.push(["tab", id, patch]); Object.assign(state.tabs[id], patch); },
  };
  const useBrowser = (select) => select(state);
  useBrowser.getState = () => state;
  const native = {
    available: () => false,
    addListener: (name, listener) => { listeners.push({ name, listener }); return { remove() {} }; },
    reply: async (id, result, error) => { replies.push({ id, result, error }); },
    publish: async () => { effects.push(["publish"]); },
  };
  const settings = compile("packages/settings/src/index.ts", { "expo-modules-core": { requireOptionalNativeModule: () => native } });
  const registration = compile("apps/browser/src/components/settings/nativeSettings.ts", { "@solara/settings": settings });
  const modules = {
    "@solara/settings": { ...settings, NativeSidebarAddressBarView: "NativeSidebarAddressBarView", setSidebarAddressBar: () => {} },
    react: { useEffect: (fn) => fn(), useMemo: (fn) => fn(), useState: (value) => [value, () => {}], useRef: (current) => ({ current }) },
    "react/jsx-runtime": require("react/jsx-runtime"),
    "react-native": { StyleSheet: { absoluteFill: {} } },
    "../../lib/theme": { layout: { sidebarInset: 10 }, useTheme: () => ({}) },
    "../../lib/commandShortcuts": { useShortcutHint: () => "", withShortcut: (value) => value },
    "../../store/browser": { useBrowser },
    "../../store/nativeStore": { nativeWrite: ({ name, args }) => (name === "toggleSidebar" ? state.toggleSidebar : state.openPanel)(...args) },
    "../../lib/focusClaims": { expectFocus: () => {} },
    "../../store/hooks": { useWindowId: () => "w", useActiveTabId: () => null },
    "../extensions/ToolbarExtensionHost": { extensionsFitting: () => 4 },
    "../layout/toolbarColors": { toolbarPalette: () => ({}) },
    "../layout/windowLayout": {
      useNativeWindowPreferences: () => null,
      currentWindowPreferences: () => ({ activeTabId: null, pageMounts: null }),
      useAddressBarInSidebar: () => true,
      setUrlAnchor: (...args) => effects.push(["anchor", ...args]),
    },
    "../Toolbar": { GLYPH: 13 },
    "../NativeToolbar": { useNativeToolbarModel: () => ({ tab: null, state: null, onClick: (click) => effects.push(["click", click.id]), onAnchors: (anchors) => effects.push(["extensions", anchors]) }) },
    "../settings/nativeSettings": registration,
  };
  return { registration, modules, state, effects, listeners, replies };
}

const flush = async () => { for (let i = 0; i < 12; i++) await Promise.resolve(); };

test("refused native settings keeps the actual Settings callback bridge for native sidebar controls", async () => {
  const f = fixture();
  const { SidebarHeaderTools } = compile("apps/browser/src/components/sidebar/AddressBar.tsx", f.modules);
  assert.equal(SidebarHeaderTools({ width: 240 }).type, "NativeSidebarAddressBarView");
  assert.equal(f.registration.startNativeSettings(), false);
  assert.equal(f.registration.startNativeSettings(), false);
  assert.equal(f.listeners.length, 1);
  assert.equal(f.listeners[0].name, "onSettingsCall");
  const send = async (id, name, args) => {
    f.listeners[0].listener({ id, name, args: JSON.stringify(args) });
    await flush();
    assert.equal(f.replies.at(-1).error, null);
  };
  await send(1, "sidebar.addressClick", ["w", { id: "sidebar", kind: "press" }]);
  await send(2, "sidebar.addressClick", ["w", { id: "url", kind: "press" }]);
  await send(3, "sidebar.addressClick", ["w", { id: "back", kind: "press" }]);
  await send(4, "sidebar.addressAnchors", ["w", { field: [12, 30, 200, 28], "ext:x": [100, 30, 28, 28] }]);
  assert.deepEqual(f.effects, [["sidebar", "w"], ["search", "w", ""], ["click", "back"], ["anchor", "w", { left: 12, top: 30, width: 200, sidebar: { height: 28 } }], ["extensions", { "ext:x": [100, 30, 28, 28] }]]);
});

test("site panel supplies placement and requests its page context from the native owner", () => {
  const f = fixture();
  Object.assign(f.modules, {
    "@solara/settings": { ...f.modules["@solara/settings"], NativeSitePanelView: "NativeSitePanelView" },
    "../overlayGates": { siteControlsMounted: (open, latched) => open || latched },
    "../omnibox/nativeBar": { useThemeTokens: () => ({}) },
    "../layout/pageState": { usePage: (id, select) => select({ security: null, blocked: 0, mediaAccess: null }) },
    "../../store/browser": { useBrowser: () => { throw new Error("the site panel must not read the workspace mirror"); } },
  });
  const { SiteControls } = compile("apps/browser/src/components/site/SitePanelHost.tsx", f.modules);
  const panel = SiteControls({ tabId: "a", open: true, top: 8, right: 8 });
  assert.deepEqual(JSON.parse(panel.props.request), {
    tabId: "a", open: true, top: 8, right: 8, dark: false, theme: {}, security: null, blocked: 0,
    camera: false, microphone: false,
  });
});
