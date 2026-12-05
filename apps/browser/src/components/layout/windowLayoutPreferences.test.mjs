import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { test } from "node:test";

const require = createRequire(import.meta.url);
const ts = require("typescript");

function preferencesFixture(native = {}) {
  let initialValue, memoKey, memoValue;
  function create(initial) {
    if (!initial) return create;
    let state = initial();
    return Object.assign((select) => select(state), {
      getState: () => state,
      setState: (partial) => { state = { ...state, ...partial }; },
    });
  }
  const modules = {
    react: {
      useState: (initial) => [initialValue ??= initial()],
      useMemo: (factory, [key]) => {
        if (memoKey !== key) { memoKey = key; memoValue = factory(); }
        return memoValue;
      },
    },
    zustand: { create },
    "zustand/react/shallow": { useShallow: (select) => select },
    "@solara/settings": { WindowLayoutAnchorFeed: class {}, windowLayoutPreferences: (id) => native.read ? native.read(id) : native.cached ?? null },
    "../../lib/theme": { layout: { rowHeight: 30 } },
    "../../store/browser": { batchStoreUpdates: (update) => update() },
    "../../store/nativeStore": { nativeOwnsWorkspace: () => true, nativeStoreRev: () => native.revision },
    "../../store/model": { activeTabId: (state, id) => state.windows[id]?.activeTabIds.default },
    "../../store/tabWatch": { shallowEqual: (a, b) => Object.keys(a).every((key) => a[key] === b[key]) },
  };
  const source = readFileSync(new URL("./windowLayout.ts", import.meta.url), "utf8");
  const code = ts.transpileModule(source, { compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 } }).outputText;
  const layout = {};
  new Function("require", "exports", code)((name) => modules[name] ?? {}, layout);
  return layout;
}

test("unrelated window projections keep page mount inputs stable", () => {
  const { applyWindowLayoutPreferences, useNativeWindowPreferences } = preferencesFixture();
  const mount = { profileId: "default", blank: false, retained: true, neighbour: false };
  const payload = {
    generation: 1,
    revision: 1,
    paneTabIds: ["a"],
    commandPanel: { url: "https://example.com", open: false },
    pageMounts: { small: false, showSidebarButton: true, warmTabIds: [], warmSplits: [], orderedTabIds: ["a"], entries: { a: mount } },
  };
  const apply = (value) => applyWindowLayoutPreferences("w", JSON.stringify(value));
  const mounts = () => useNativeWindowPreferences("w", (value) => value.pageMounts);
  apply(payload);
  let changes = 1;
  let previous = mounts();

  for (let revision = 2; revision <= 10; revision++) {
    apply({ ...payload, revision, commandPanel: { ...payload.commandPanel, open: revision % 2 === 0 } });
    const next = mounts();
    if (next !== previous) changes++;
    previous = next;
  }
  assert.equal(changes, 1);

  apply({ ...payload, revision: 11, pageMounts: { ...payload.pageMounts, entries: { a: { ...mount, retained: false } } } });
  assert.notEqual(mounts(), previous);
  assert.equal(mounts().entries.a.retained, false);
});

test("a reused guest reads only the new window's initial preferences", () => {
  const native = { read: (id) => id === "w" ? { profileId: "work" } : null };
  const { useNativeWindowPreferences } = preferencesFixture(native);
  const profile = (id) => useNativeWindowPreferences(id, (value) => value?.profileId);
  assert.equal(profile("w"), "work");
  assert.equal(profile("waiting"), undefined);
});

test("window preferences ignore older deliveries and ended generations", () => {
  const native = {};
  const { currentWindowPreferences, endWindowLayoutPreferences, applyWindowLayoutPreferences } = preferencesFixture(native);
  const receipt = (generation, revision, tabId) => ({ generation, revision, activeTabId: tabId, paneTabIds: [tabId], pageMounts: null });
  applyWindowLayoutPreferences("w", JSON.stringify(receipt(1, 1, "a")));
  native.cached = receipt(1, 3, "b");
  applyWindowLayoutPreferences("w", JSON.stringify(receipt(1, 2, "a")));
  assert.equal(currentWindowPreferences("w").activeTabId, "b");

  endWindowLayoutPreferences("w", 1);
  assert.equal(currentWindowPreferences("w"), null);
  applyWindowLayoutPreferences("w", JSON.stringify(receipt(1, 4, "c")));
  assert.equal(currentWindowPreferences("w"), null);

  native.cached = receipt(2, 1, "d");
  assert.equal(currentWindowPreferences("w").activeTabId, "d");
});
