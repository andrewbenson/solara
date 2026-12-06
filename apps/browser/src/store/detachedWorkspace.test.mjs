import assert from "node:assert/strict";
import { test } from "node:test";
import { readFileSync } from "node:fs";
import { runInNewContext } from "node:vm";
import ts from "typescript";

globalThis.__DEV__ = true;
let frozen = false;
let freezeCalls = 0;
let debugStartupRefusal;
let snapshots = 0;
const commands = [];
let projection = {};
const subscriptions = new Set();
globalThis.acTestNativeModules = {
  SolaraApp: { devWorkspaceReplicaDetached: () => true },
  SolaraStoreAdapter: {
    status: () => ({ active: !frozen, reason: "refused", debugStartupRefusal }),
    dispatchCommand: (json) => { commands.push(JSON.parse(json)); return JSON.stringify({ rev: 1, result: "new" }); },
    snapshot: () => { snapshots++; return null; },
    freeze: () => { freezeCalls++; return true; },
    readWorkspaceProjection: (keys) => JSON.stringify(Object.fromEntries(keys.map((key) => [key, projection[key] ?? { native: true }]))),
    engineProfile: (id) => {
      const [profile, original] = id.split("@");
      const key = original ?? profile;
      const dataId = projection.profiles?.[key]?.dataId ?? key;
      const engine = dataId === "default" ? "" : dataId;
      return original ? `${profile}@${engine}` : engine;
    },
    readTabProjection: (id) => JSON.stringify({ tab: { id, url: "https://fixture.invalid" }, engine: "webkit" }),
    addListener(event, listener) {
      assert.equal(event, "onWorkspaceProjection");
      subscriptions.add(listener);
      return { remove: () => subscriptions.delete(listener) };
    },
  },
};

const { useBrowser } = await import("./browser.ts");
const { attachReplica, guardNativeSet, hydrateFromNative, nativeOwnsWorkspace, nativeWrite, writeState } = await import("./nativeStore.ts");
const { engineProfile } = await import("./model.ts");
const { startPersistence } = await import("../lib/persist.ts");
const { readWorkspace, readWorkspaceTab } = await import("./workspaceReads.ts");
const { detachedWorkspaceProbe, watchWorkspace } = await import("../lib/devWorkspace.ts");
const { readTabProjection, watchWorkspaceProjection } = await import("@solara/store");

test("detached startup and refusal never attach, hydrate or fall back to replica writes", () => {
  startPersistence();
  assert.equal(snapshots, 0);
  assert.equal(freezeCalls, 0);
  assert.equal(nativeWrite({ name: "createWindow", args: [{}] }).result, "new");
  assert.deepEqual(commands, [{ name: "createWindow", args: [{}] }]);
  for (const use of [
    () => { const { getState } = useBrowser; getState(); },
    () => useBrowser(() => undefined),
    () => useBrowser.subscribe(() => {}),
    () => useBrowser.setState({}),
    () => guardNativeSet({}, false, () => assert.fail("read"), () => assert.fail("write")),
    () => writeState(useBrowser, () => ({})),
    () => hydrateFromNative(useBrowser),
    () => attachReplica(useBrowser),
    () => detachedWorkspaceProbe.setState(),
    () => detachedWorkspaceProbe.subscribe(),
  ]) assert.throws(use, /detached workspace replica/);
  debugStartupRefusal = "invalid";
  startPersistence();
  assert.equal(freezeCalls, 1);
  frozen = true;
  startPersistence();
  assert.equal(freezeCalls, 2);
  assert.equal(snapshots, 0);
});

test("native tab consumers can unsubscribe independently and ignore retired callbacks", () => {
  assert.equal(readTabProjection("a").tab.id, "a");
  assert.equal(readWorkspaceTab("a").url, "https://fixture.invalid");
  assert.deepEqual(readWorkspace("tabs"), { tabs: { native: true } });
  const called = [];
  const stopA = watchWorkspaceProjection(() => called.push("a"));
  const stopB = watchWorkspaceProjection(() => called.push("b"));
  const [first] = subscriptions;
  stopA();
  first({ tabs: ["a"] });
  for (const listener of subscriptions) listener({ tabs: ["b"] });
  stopB();
  assert.deepEqual(called, ["b"]);
  assert.equal(subscriptions.size, 0);
});

test("driver observations project only requested fields and end with the observer", () => {
  projection = { windows: { w: { profileId: "default" } }, tabs: {} };
  const observed = [];
  const stop = watchWorkspace(["windows"], (now, previous) => observed.push([now, previous]));
  const [receive] = subscriptions;
  projection.tabs = { t: {} };
  receive({ tabs: ["t"] });
  projection.windows = { w: { profileId: "work" } };
  receive({ layout: true });
  stop();
  projection.windows = {};
  receive({ layout: true });
  assert.deepEqual(observed, [[{ windows: { w: { profileId: "work" } } }, { windows: { w: { profileId: "default" } } }]]);
  assert.equal(subscriptions.size, 0);
});

test("shared and private profiles use their native engine data IDs in detached mode", () => {
  projection = { profiles: { travel: { id: "travel", dataId: "default" }, workCopy: { id: "workCopy", dataId: "work" } } };
  assert.equal(engineProfile("travel"), "");
  assert.equal(engineProfile("workCopy"), "work");
  assert.equal(engineProfile("incognito:w1@workCopy"), "incognito:w1@work");
});

test("native ownership loss stops detached commands without a replica reset event", () => {
  frozen = false;
  debugStartupRefusal = undefined;
  startPersistence();
  assert.equal(nativeOwnsWorkspace(), true);
  const before = commands.length;
  try {
    frozen = true;
    assert.equal(nativeOwnsWorkspace(), false);
    assert.equal(nativeWrite({ name: "createWindow", args: [{}] }), null);
    assert.equal(commands.length, before);
  } finally {
    frozen = false;
  }
});

test("a projection snapshot is stable before React installs the consumer subscription", () => {
  const source = readFileSync(new URL("./workspaceReads.ts", import.meta.url), "utf8");
  const code = ts.transpileModule(source, { compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 } }).outputText;
  let notify;
  let subscribe;
  let get;
  let value = 1;
  const exports = {};
  runInNewContext(code, {
    exports,
    require: (name) => ({
      react: {
        useMemo: (create) => create(),
        useSyncExternalStore: (watch, read) => { subscribe = watch; get = read; return get(); },
      },
      "@solara/store": { watchWorkspaceProjection: (listener) => { notify = listener; return () => { notify = undefined; }; } },
    }[name] ?? {}),
  });
  const first = exports.useNativeWorkspaceProjection(() => ({ value }), () => false);
  assert.equal(get(), first);

  value = 2;
  const stop = subscribe(() => {});
  const current = get();
  assert.equal(current.value, 2);
  assert.equal(get(), current);

  value = 3;
  notify({ reset: true });
  assert.equal(get().value, 3);
  stop();
  assert.equal(notify, undefined);
});
