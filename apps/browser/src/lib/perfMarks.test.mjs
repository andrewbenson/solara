import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { stripTypeScriptTypes } from "node:module";
import { test } from "node:test";
import vm from "node:vm";

function fixture(nativeProbe = false, drainDelay = 0) {
  let at = 1000;
  let watcher;
  const timers = [];
  const marks = [];
  const frames = [];
  const native = { devNativeNewTabProbe: () => nativeProbe, setEnabled() {},
    markFrame: (tab, kind) => frames.push([tab, kind, at]), lastInput: () => [at, 1],
    drain() { at += drainDelay; return marks.splice(0); },
  };
  const context = vm.createContext({
    __DEV__: true, replicaDetached: false, NativeModules: { ACFieldTiming: native }, readDocument: () => "1", perfProbeEnabled: true,
    useBrowser: { subscribe: (callback) => { watcher = callback; } }, activeTabId: (s) => s.active,
    findLast: (list, test) => { for (let i = list.length - 1; i >= 0; i--) if (test(list[i])) return list[i]; },
    Date: class extends Date { static now() { return at; } },
    setTimeout: (callback) => timers.push(callback),
  });
  const source = readFileSync(new URL("./perfMarks.ts", import.meta.url), "utf8").replace(/^import .*;\n/gm, "").replace(/^export /gm, "");
  vm.runInContext(stripTypeScriptTypes(source, { mode: "strip" }) + "\nglobalThis.api = { startPerfMarks, journeyBarCommitted, journeyBarFocused, journeyKeystroke, journeySuggestions, journeyQueryInvalidated, devJourneys };", context);
  const api = context.api;
  api.startPerfMarks();
  if (nativeProbe) marks.push(["t", "newTabInput", at - 5], ["t", "newTabStore", at - 2]);
  else watcher({ active: "t", windows: { w: { profileId: "p" } }, tabs: { t: { url: "" } } }, { active: null, windows: { w: { profileId: "p" } }, tabs: {} });
  api.journeyBarCommitted("t");
  return { api, marks, frames, timers, watcher, advance: (next) => { at = next; }, tick: () => timers.shift()() };
}

test("J2 accepts only the latest query generation and its presentation frame", () => {
  const f = fixture();
  f.marks.push(["t", "typeable", 1000]);
  f.api.journeyKeystroke("t", "n", "epoch:1");
  f.advance(1001);
  f.api.journeyKeystroke("t", "n", "epoch:2");
  f.api.journeySuggestions("t", "n", "epoch:1", 1002);
  f.marks.push(["omnibox:t:epoch:1", "suggestFrame", 1003]);
  f.tick();
  assert.equal(f.api.devJourneys().samples.j2_suggest, undefined);
  assert.equal(f.api.devJourneys().queries[0].committedAt, undefined);
  f.api.journeySuggestions("t", "n", "epoch:2", 1004);
  f.marks.push(["omnibox:t:epoch:2", "suggest", 1004]);
  f.tick();
  assert.equal(f.api.devJourneys().samples.j2_suggest, undefined);
  f.marks.push(["omnibox:t:epoch:2", "suggestFrame", 1017]);
  f.tick();
  const state = f.api.devJourneys();
  assert.equal(state.samples.j2_suggest[0], 16);
  assert.equal(state.queries[1].shownAt, 1017);
  assert.equal(state.queries[1].committedAt, 1004);
});

test("an unrelated tab and generic suggest mark cannot complete a query sample", () => {
  const f = fixture();
  f.marks.push(["t", "typeable", 1000]);
  f.api.journeyKeystroke("t", "n", "epoch:1");
  f.api.journeySuggestions("other", "n", "epoch:1", 1001);
  f.marks.push(["t", "suggest", 1002], ["omnibox:other:epoch:1", "suggestFrame", 1003]);
  f.tick();
  assert.equal(f.api.devJourneys().samples.j2_suggest, undefined);
  assert.equal(f.api.devJourneys().queries[0].committedAt, undefined);
});


test("invalidation after commit prevents a later frame from satisfying the sample", () => {
  const f = fixture();
  f.marks.push(["t", "typeable", 1000]);
  f.api.journeyKeystroke("t", "n", "epoch:1");
  f.api.journeySuggestions("t", "n", "epoch:1", 1001);
  f.api.journeyQueryInvalidated("t", "epoch:1");
  f.marks.push(["omnibox:t:epoch:1", "suggestFrame", 1017]);
  f.tick();
  const state = f.api.devJourneys();
  assert.equal(state.samples.j2_suggest, undefined);
  assert.equal(state.queries[0].invalidated, true);
  assert.equal(state.queries[0].shownAt, undefined);
});

test("J2 starts from the native command receipt without a replica subscriber", () => {
  const f = fixture(true);
  assert.equal(f.watcher, undefined);
  f.marks.push(["t", "typeable", 1000]);
  f.tick();
  const result = f.api.devJourneys();
  assert.equal(result.pending[0].source, "native");
  assert.equal(result.samples.j2_native_store[0], 3);
  assert.equal(result.samples.j2_js, undefined);
  assert.equal(result.samples.j2_typeable[0], 5);
});


test("J2 requests the bar frame at callback entry even when native mark draining is slow", () => {
  const f = fixture(true, 8);
  assert.deepEqual(f.frames, [["t", "bar", 1000]]);
  assert.equal(f.api.devJourneys().pending[0].bar, 1000);
});

test("J2 keeps one poll when a running tick admits another receipt", () => {
  const f = fixture(true);
  assert.equal(f.timers.length, 1);
  f.marks.push(["second", "newTabInput", 1010], ["second", "newTabStore", 1011]);
  f.tick();
  assert.equal(f.timers.length, 1);
  f.tick();
  assert.equal(f.timers.length, 1);
});

test("J2 correlates focus and the latest typed query before the native receipt is drained", () => {
  const f = fixture(true);
  f.api.journeyBarFocused("t");
  f.marks.push(["t", "typeable", 1000]);
  f.advance(1001);
  f.api.journeyKeystroke("t", "n", "epoch:1");
  f.api.journeySuggestions("t", "n", "epoch:1", 1002);
  f.api.journeyQueryInvalidated("t", "epoch:1");
  f.advance(1003);
  f.api.journeyKeystroke("t", "n", "epoch:2");
  f.api.journeySuggestions("t", "n", "epoch:2", 1004);
  f.marks.push(["omnibox:t:epoch:1", "suggestFrame", 1005], ["omnibox:t:epoch:2", "suggestFrame", 1017]);
  f.advance(1020);
  f.tick();
  const state = f.api.devJourneys();
  assert.deepEqual(f.frames, [["t", "bar", 1000], ["t", "typeable", 1000]]);
  assert.equal(state.samples.j2_typeable[0], 5);
  assert.equal(state.samples.j2_suggest[0], 14);
});
