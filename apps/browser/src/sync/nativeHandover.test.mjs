import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { test } from "node:test";
import { runInNewContext } from "node:vm";

const { transpileModule } = createRequire(import.meta.url)("typescript");
const source = readFileSync(new URL("./engine.ts", import.meta.url), "utf8");
const turn = () => new Promise((resolve) => setImmediate(resolve));

test("Swift drives sync: JS never dispatches a cycle, and quit aborts a Stop already in flight", { timeout: 5000 }, async () => {
  const stop = Promise.withResolvers();
  let stopInterrupted = false;
  let refreshes = 0;
  const events = {};
  const stalled = [];
  const runs = [];
  let paused = false;
  let stops = 0;
  let quit = 0;
  const beginQuit = () => {
    quit = Math.abs(quit) + 1;
    paused = "quit";
    if (stops > 0) stopInterrupted = true;
  };
  const cancelQuit = () => {
    quit = -quit;
    paused = false;
  };
  const doc = { v: 1, enabled: true, folder: "/sync", deviceId: "device", lastSyncedAt: 0, types: {}, profiles: {} };
  const native = {
    nativeSyncEnabled: () => true,
    addListener: (event, fn) => { events[event] = fn; },
    nativeSyncStarted: async () => true,
    runNativeSync: async () => { runs.push("now"); },
    pauseNativeSync: async () => { paused = "stop"; },
    stopNativeInstallation: async () => {
      stops++;
      await stop.promise;
      return !stopInterrupted;
    },
    resumeNativeSync: async () => { paused = false; },
  };
  const lifecycle = source.slice(source.indexOf("let nativeOwner:"), source.indexOf("function fencedAdapters("))
    + source.slice(source.indexOf("export async function stopSync("), source.indexOf("async function stopSyncInstallation("));
  const code = lifecycle.replace(/^export /gm, "") + "\n({ start: () => { nativeClaim = followNativeSync(SyncNative); return nativeClaim; }, stopSync, syncNow, scheduleSync, owner: () => nativeOwner })";
  const api = runInNewContext(transpileModule(code, { compilerOptions: { target: 9 } }).outputText, {
    __DEV__: true, SyncNative: native, quitGeneration: () => quit, doc, generation: 1, setTimeout, clearTimeout,
    timer: undefined, running: false, cycleFinished: undefined, finishCycle: undefined,
    syncRedesign: { on: false }, copyJson: (value) => JSON.parse(JSON.stringify(value)),
    sealing: null, pairingWrites: undefined, newerFormat: false, AFTER_EDIT_MS: 3000,
    loaded: true, locked: false, stopping: false, pairingRecovery: null, pairingCompleting: false,
    syncHeld: () => false, nativeOwnsWorkspace: () => true, nativeBusyWrites: () => 0,
    forceRequests: 0, forcePasswords: false, cycleForcesPasswords: false, extractedThisCycle: new Set(),
    pairingPending: () => false, again: false, watchExtensions: async () => {},
    publishStalled: (message) => { stalled.push(message); },
    publishUi: () => {},
    save: () => assert.fail("the mirror saved sync metadata"),
    refreshNativePresentation: async () => { refreshes++; },
    stopSyncInstallation: () => assert.fail("JS stop was reached with the Swift owner"),
  });

  await api.start();
  assert.equal(api.owner(), "native");
  assert.deepEqual(Object.keys(events).sort(), ["nativeSyncPresentation", "nativeSyncProjection", "nativeSyncStalled"]);
  api.scheduleSync(0);
  await turn();
  assert.deepEqual(runs, []);
  await api.syncNow();
  assert.deepEqual(runs, ["now"]);

  beginQuit();
  await api.syncNow();
  assert.deepEqual(runs, ["now"]);
  await api.stopSync();
  assert.equal(stalled.length, 1);
  cancelQuit();
  await turn();
  assert.equal(paused, false);

  let completed = 0;
  const first = api.stopSync().then(() => { completed++; });
  const second = api.stopSync().then(() => { completed++; });
  await turn();
  assert.equal(paused, "stop");
  assert.equal(stops, 1);
  assert.equal(completed, 0);
  beginQuit();
  assert.equal(paused, "quit");
  assert.equal(completed, 0);
  assert.equal(stopInterrupted, true);
  stop.resolve();
  await Promise.all([first, second]);
  assert.equal(completed, 2);
  assert.equal(refreshes, 0);
});

test("a Swift projection updates the mirror, and nothing applies while quitting or before Swift starts", async () => {
  const lifecycle = source.slice(source.indexOf("let nativeOwner:"), source.indexOf("const jsReplica"));
  const code = lifecycle + "\n({ applyNativeProjection, setOwner: (owner) => { nativeOwner = owner; }, document: () => doc, waiting: () => [...waitingForLoad] })";
  let quit = 0;
  let disk = "";
  const published = [];
  const context = {
    SyncNative: {}, quitGeneration: () => quit, syncHeld: () => false,
    doc: { types: {}, profiles: {}, scopes: {} }, generation: 1, waitingForLoad: new Set(["stale"]),
    recordsKnown: false, nativePasswordUi: undefined, savedJson: "", DOC: "sync.json", readDocument: () => disk,
    loaded: false, locked: true, load: () => assert.fail("an unchanged document was reloaded"),
    publishUi: (patch) => { published.push(patch); },
  };
  const api = runInNewContext(transpileModule(code, { compilerOptions: { target: 9 } }).outputText, context);
  const projection = JSON.stringify({
    status: "updated", pending: 2, waiting: ["engine-b"], heldPasswords: { default: 1 }, ledgerPause: null,
    document: { types: { tabs: true }, profiles: { default: { syncId: "a" } }, scopes: { app: { seq: 4 } } },
  });
  api.applyNativeProjection(projection);
  assert.deepEqual(published, []);
  api.setOwner("native");
  quit = 1;
  api.applyNativeProjection(projection);
  assert.deepEqual(published, []);
  quit = 0;
  disk = "saved";
  api.applyNativeProjection(projection);
  assert.deepEqual(JSON.parse(JSON.stringify(api.document())).scopes, { app: { seq: 4 } });
  assert.deepEqual(JSON.parse(JSON.stringify(api.waiting())), ["engine-b"]);
  assert.deepEqual(JSON.parse(JSON.stringify(published)), [{ pending: 2 }]);
  assert.equal(context.savedJson, "saved");
  assert.equal(context.loaded, true);
  assert.equal(context.locked, false);
});
