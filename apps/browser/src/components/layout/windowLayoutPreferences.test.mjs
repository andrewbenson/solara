import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { test } from "node:test";

const require = createRequire(import.meta.url);
const ts = require("typescript");

function preferencesFixture(native = {}) {
  function create(initial) {
    if (!initial) return create;
    let state = initial();
    return Object.assign((select) => select(state), {
      getState: () => state,
      setState: (partial) => { state = { ...state, ...partial }; },
    });
  }
  const modules = {
    react: { useState: (initial) => [initial()] },
    zustand: { create },
    "zustand/react/shallow": { useShallow: (select) => select },
    "@solara/settings": { WindowLayoutAnchorFeed: class {}, windowLayoutPreferences: () => native.cached ?? null },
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

test("selection adopts only the native projection for the applied store revision", () => {
  const native = { revision: 3 };
  const { adoptSelectedWindowPreferences, applyWindowLayoutPreferences, useNativeWindowPreferences } = preferencesFixture(native);
  const state = (tabId) => ({ windows: { w: { activeTabIds: { default: tabId } } } });
  const receipt = (revision, tabId) => ({ generation: 1, revision, activeTabId: tabId, paneTabIds: [tabId], pageMounts: null });
  applyWindowLayoutPreferences("w", JSON.stringify(receipt(1, "a")));
  native.cached = receipt(2, "b");
  adoptSelectedWindowPreferences(state("b"), state("a"));
  native.cached = null;
  const selected = () => useNativeWindowPreferences("w", (value) => value.activeTabId);
  assert.equal(selected(), "a");

  native.cached = receipt(3, "b");
  adoptSelectedWindowPreferences(state("b"), state("a"));
  native.cached = null;
  applyWindowLayoutPreferences("w", JSON.stringify(receipt(2, "a")));
  assert.equal(selected(), "b");
});
