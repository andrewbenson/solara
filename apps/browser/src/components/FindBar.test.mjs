import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { test } from "node:test";

const require = createRequire(import.meta.url);
const ts = require("typescript");
const jsx = require("react/jsx-runtime");
const source = readFileSync(new URL("./FindBar.tsx", import.meta.url), "utf8");

function fixture() {
  const refs = [];
  let refIndex = 0;
  const f = { now: 1000, find: { open: true, query: "needle", count: 3, active: 2, focusRequest: 12 }, blank: false };

  const theme = { dark: true, textPrimary: "ink", textSecondary: "dim", placeholder: "placeholder", selection: "selection", toolbarHover: "hover", toolbarPressed: "pressed", icon: "icon", iconDisabled: "disabled", rowHover: "row", panel: "panel", panelBorder: "border", panelShadowOpacity: 0.4 };
  const modules = {
    react: { memo: (fn) => fn, useEffect: () => {}, useRef: (current) => { const slot = refIndex++; refs[slot] ??= { current }; return refs[slot]; } },
    "react/jsx-runtime": jsx,
    "react-native": { Animated: { Value: class { interpolate() { return "motion"; } }, View: "AnimatedView", timing: () => ({ start() {} }) }, Easing: { out: (value) => value, cubic: "cubic" }, View: "View", TextInput: "TextInput", Text: "Text", Pressable: "Pressable", StyleSheet: { absoluteFill: { position: "absolute" } } },
    "@solara/settings": { nativeToolbarAvailable: () => false, NativeFindBarView: "NativeFindBarView" },
    "@solara/shell": { Surface: "Surface", Symbol: "Symbol" },
    "../lib/commandShortcuts": { useShortcutHint: (command) => command === "findNext" ? "⌘G" : "⇧⌘G", withShortcut: (label, hint) => `${label} (${hint})` },
    "../lib/theme": { useTheme: () => theme, hex: (value) => value },
    "./layout/windowLayout": { useNativeWindowPreferences: (id, select) => {
      assert.equal(id, "w");
      return select({ findByTab: f.blank || f.retired ? {} : { a: f.find } });
    } },
    "./primitives": { IconButton: "IconButton", useHover: () => ({ hovered: false, hoverProps: {} }) },
  };
  const exports = {};
  const { outputText } = ts.transpileModule(source, { fileName: "FindBar.tsx", compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022, jsx: ts.JsxEmit.ReactJSX } });
  new Function("require", "exports", "Date", outputText)((name) => modules[name] ?? {}, exports, { now: () => f.now });
  f.render = () => { refIndex = 0; const panel = exports.FindBar({ tabId: "a", windowId: "w" }); return panel && panel.type(panel.props); };
  f.native = () => {
    const visit = (node) => {
      if (!node || typeof node !== "object") return [];
      return [node, ...[node.props?.children].flat().flatMap(visit)];
    };
    const nodes = visit(f.render());
    assert.deepEqual(nodes.filter((node) => ["Text", "TextInput", "Pressable", "Symbol", "IconButton"].includes(node.type)), []);
    const native = nodes.find((node) => node.type === "NativeFindBarView");
    assert.ok(native, "find controls must be native even without toolbar capability");
    return native;
  };
  return f;
}

test("find renders native controls without toolbar capability and keeps native state", () => {
  const f = fixture();
  const { state: json, windowId, tabId, onFindEvent } = f.native().props;
  assert.equal(windowId, "w");
  assert.equal(tabId, "a");
  assert.equal(onFindEvent, undefined);
  const state = JSON.parse(json);
  assert.equal(state.query, "needle");
  assert.equal(state.count, 3);
  assert.equal(state.active, 2);
  assert.equal(state.focusRequest, 12);
  assert.equal(state.previousTooltip, "Previous (⇧⌘G)");
  assert.equal(state.nextTooltip, "Next (⌘G)");
  assert.equal(state.dark, true);
  f.find.count = 0;
  assert.equal(JSON.parse(f.native().props.state).count, 0);
  f.find.count = null;
  assert.equal(JSON.parse(f.native().props.state).count, null);
});

test("closed find and tabs without pages mount no controls", () => {
  const f = fixture();
  f.find.open = false;
  assert.equal(f.render(), null);
  f.find.open = true;
  f.blank = true;
  assert.equal(f.render(), null);
  f.blank = false;
  f.retired = true;
  assert.equal(f.render(), null);
});
