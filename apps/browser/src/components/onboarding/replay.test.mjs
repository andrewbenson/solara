import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { test } from "node:test";
import { runInNewContext } from "node:vm";

const require = createRequire(import.meta.url);
const ts = require("typescript");
const { createStore } = require("zustand/vanilla");

function load(path, imports) {
  const module = { exports: {} };
  const source = readFileSync(new URL(path, import.meta.url), "utf8");
  runInNewContext(ts.transpileModule(source, {
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022, jsx: ts.JsxEmit.ReactJSX },
  }).outputText, {
    exports: module.exports,
    require: (name) => {
      if (name in imports) return imports[name];
      throw new Error(`Unexpected import: ${name}`);
    },
    __DEV__: false,
  });
  return module.exports;
}

function fixture() {
  const browser = { windows: { B: { kind: "main" } }, ui: { focusOrder: ["B"] }, windowOrder: ["B"], settings: {} };
  const model = load("../../store/model.ts", {
    "@solara/core": {},
    "@solara/store": {},
    "./replicaMode": { replicaDetached: false },
    "./settings": { DEFAULT_PROFILE_ID: "default" },
  });
  let event;
  const settings = {
    hostedKinds: () => ["onboarding"],
    nativeWorkspaceCommand: () => true,
    SolaraHostedView: () => null,
    onHostedEvent: (kind, windowId, listener) => { event = { kind, windowId, listener }; },
  };
  const state = load("./state.ts", {
    "@solara/settings": settings,
    "@solara/shell": { readDocument: () => null, writeDocument: () => {} },
    "../../lib/persistLatch": { persistenceRefused: () => false },
    zustand: { create: (initialize) => {
      const store = createStore(initialize);
      return Object.assign((select) => select(store.getState()), store);
    } },
    "../../store/browser": { useBrowser: { getState: () => browser } },
    "../../store/model": model,
    "../../store/replicaMode": { replicaDetached: false },
    "../../store/workspaceReads": { readWorkspace: () => browser },
    "../../store/workspaceCommands": {},
    "./sites": {},
    "../../store/nativeStore": {},
    "@solara/store": {},
  });
  const overlay = load("./OnboardingOverlay.tsx", {
    "react/jsx-runtime": require("react/jsx-runtime"),
    react: { useLayoutEffect: (effect) => effect() },
    "@solara/settings": settings,
    "react-native": { StyleSheet: { absoluteFill: {} } },
    "../../store/hooks": { useWindowId: () => "B" },
    "./state": state,
  });
  const render = () => overlay.OnboardingOverlay();
  render();
  return {
    ...state,
    dismissed: (windowId, session) => {
      assert.equal(event.kind, "onboarding");
      if (event.windowId === windowId) event.listener("dismissed", { session }, windowId);
    },
    props: () => render()?.props,
  };
}

test("closed-window replay keeps its request ID through resolution and the hosted overlay", () => {
  const f = fixture();
  f.startOnboarding("A", "intro", "presentation-1");
  assert.equal(f.useOnboarding.getState().windowId, "B");
  assert.equal(f.props().windowId, "B");
  assert.deepEqual(JSON.parse(f.props().state), { requestId: "presentation-1", session: 1 });
});

for (const resume of [false, true]) {
  test(`automatic ${resume ? "resume" : "start"} cannot reuse an earlier request or mount`, () => {
    const f = fixture();
    f.startOnboarding("B", "intro", "presentation-1");
    if (resume) f.resumeOnboarding({ startedAt: 1, completedAt: null, step: "tabs" });
    else f.startOnboarding("B");
    assert.deepEqual(JSON.parse(f.props().state), { requestId: null, session: 2 });
    f.dismissed("B", 1);
    assert.equal(f.useOnboarding.getState().windowId, "B");
  });
}

test("only the matching window and mount can dismiss onboarding", () => {
  const f = fixture();
  f.startOnboarding("B", "intro", "presentation-1");
  f.startOnboarding("B", "tabs", "presentation-2");
  f.useOnboarding.setState({ leaving: true, tourAfter: true });
  const active = f.useOnboarding.getState();
  f.dismissed("B", 1);
  f.dismissed("A", 2);
  f.dismissed("B", undefined);
  assert.equal(f.useOnboarding.getState(), active);
  f.dismissed("B", 2);
  const current = f.useOnboarding.getState();
  assert.equal(current.windowId, null);
  assert.equal(current.requestId, null);
  assert.equal(current.step, "intro");
  assert.equal(current.leaving, false);
  assert.equal(current.tourAfter, false);
  assert.equal(current.session, 2);
});
