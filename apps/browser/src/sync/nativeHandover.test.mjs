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
    sealing: null, pairingWrites: undefined, nativePreferenceWrites: undefined, newerFormat: false, AFTER_EDIT_MS: 3000,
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

for (const [version, concurrent] of [[3, false], [3, true], [3, "during"], [4, false], [4, true], [4, "during"]]) {
  test(`a settings toggle preserves v${version} after a Swift projection (concurrent=${concurrent})`, async () => {
    const translated = source.slice(source.indexOf("let recoveringNativeState"), source.indexOf("type Journal"));
    const save = source.slice(source.indexOf("function saveNativePreferences"), source.indexOf("function receiptMetadata"));
    const projection = source.slice(source.indexOf("let nativeOwner:"), source.indexOf("const jsReplica"));
    const toggle = source.slice(source.indexOf("export function setTypeSynced"), source.indexOf("export function setProfileSynced")).replace(/^export /, "");
    const code = translated + save + projection + toggle + "\n({ load, setTypeSynced, settled: () => nativePreferenceWrites, project: (text) => { nativeOwner = 'native'; applyNativeProjection(text); } })";
    const metadata = { v: version, enabled: true, checkpointFormat: 1, deviceId: "device", types: { history: true }, profiles: {} };
    if (version === 4) metadata.joinTransaction = "paired";
    const installation = { ...metadata, v: version - 2, scopes: { app: { seq: 4 } } };
    let disk = JSON.stringify(metadata);
    let writes = 0;
    const context = {
      SyncNative: {
        nativeSyncEnabled: () => true,
        writeNativeSyncPreferences: async (expected, value) => {
          assert.equal(disk, expected);
          if (++writes === 1 && concurrent === "during") {
            disk = JSON.stringify({ ...metadata, lastSyncedAt: 55 });
            api.project(JSON.stringify({ status: "updated", document: { ...installation, lastSyncedAt: 55 }, waiting: [] }));
            return false;
          }
          disk = value;
          return true;
        },
      }, DOC: "sync.json", quitGeneration: () => 0, syncHeld: () => false,
      doc: {}, savedJson: "", metadataLoaded: false, newerFormat: false, pairingAdmission: null, generation: 1,
      typePreferences: {}, recordsKnown: false, loaded: false, locked: false, nativePasswordUi: undefined,
      waitingForLoad: new Set(), loadRemovals: () => {}, persistenceRefused: () => false,
      isObject: (value) => !!value && typeof value === "object", bootstrapValid: () => true,
      copyJson: (value) => JSON.parse(JSON.stringify(value)), emptyDoc: () => ({}), defaultTypes: () => ({}), publishUi: () => {},
      scheduleSync: () => {}, readDocument: () => disk,
      writeDocumentIfCurrent: (_, expected, value) => { assert.equal(disk, expected); disk = value; return true; },
    };
    const api = runInNewContext(transpileModule(code + "\nfunction save() { return saveNativePreferences(); }", { compilerOptions: { target: 9 } }).outputText, context);
    api.load();
    api.project(JSON.stringify({ status: "updated", document: installation, waiting: [] }));
    if (concurrent === true) disk = JSON.stringify({ ...metadata, lastSyncedAt: 55 });
    api.setTypeSynced("history", false);
    await api.settled();
    const saved = JSON.parse(disk);
    assert.equal(saved.types.history, false);
    assert.equal(saved.v, version);
    assert.equal(saved.checkpointFormat, 1);
    if (concurrent) assert.equal(saved.lastSyncedAt, 55);
    assert.equal(writes, concurrent === "during" ? 2 : 1);
  });
}

for (const v of [3, 4]) {
  test(`JS presents native-only metadata and forwards Stop for disk v${v}`, async () => {
    const loader = source.slice(source.indexOf("let recoveringNativeState"), source.indexOf("type Journal"));
    const start = source.slice(source.indexOf("function startAdmittedSync("), source.indexOf("  if (__DEV__) {\n    (globalThis as { acSync?: object })")) + "\n}";
    const settings = source.slice(source.indexOf("export async function stopSyncForSettings("), source.indexOf("export async function stopSync(")).replace(/^export /, "");
    const stop = source.slice(source.indexOf("async function stopSyncInstallation("), source.indexOf("async function turnOff("));
    const code = loader + start + settings + stop + "\n({ startAdmittedSync, stopSyncForSettings })";
    let disk = JSON.stringify({ v, checkpointFormat: 1, enabled: true, deviceId: "fixture", joinTransaction: "fixture" });
    const ui = [];
    let stops = 0;
    const context = {
      __DEV__: false, nativeReplicaSelected: () => false, isObject: (value) => value !== null && typeof value === "object",
      SyncNative: { stopNativeInstallation: async () => { stops++; disk = '{"v":1,"enabled":false}'; return true; } },
      DOC: "sync.json", readDocument: () => disk, emptyDoc: () => ({ enabled: false }), defaultTypes: () => ({}),
      doc: {}, loaded: false, locked: false, metadataLoaded: false, savedJson: "", newerFormat: false, generation: 1,
      loadRemovals: () => {}, persistenceRefused: () => false, bootstrapValid: () => true, stopping: false,
      syncRedesign: { on: false }, publishStalled: (error) => assert.fail(error), publishUi: (patch) => ui.push(patch),
      NEWER_FORMAT: "newerFormat", NATIVE_CHECKPOINT: "This installation requires the native sync engine. You can still stop sync.",
    };
    const api = runInNewContext(transpileModule(code, { compilerOptions: { target: 9 } }).outputText, context);
    api.startAdmittedSync();
    assert.equal(ui[0].status, "stalled");
    assert.match(ui[0].error, /native sync engine/);
    assert.equal(context.doc.enabled, true);
    assert.equal(await api.stopSyncForSettings(false, 1, "fixture"), "stopped");
    assert.equal(stops, 1);
    assert.equal(context.doc.enabled, false);
    assert.equal(ui.at(-1).status, "off");
  });
}
