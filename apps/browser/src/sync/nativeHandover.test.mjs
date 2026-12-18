import assert from "node:assert/strict";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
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
      assert.equal(paused, false);
      stops++;
      await stop.promise;
      return stopInterrupted ? "refused" : "stopped";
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
  assert.equal(paused, false);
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
    pendingNativePreferences: undefined, copyJson: (value) => JSON.parse(JSON.stringify(value)),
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

for (const [version, concurrent] of [[3, false], [3, true], [3, "during"], [4, false], [4, true], [4, "during"], [3, "refused"], [4, "rejected"], [3, "projection-between-toggles"], [3, "refused-after-rename"], ...[3, 4].flatMap((v) => ["opposite", "opposite-success", "presentation", "delayed"].map((scenario) => [v, scenario]))]) {
  test(`a settings toggle preserves v${version} after a Swift projection (concurrent=${concurrent})`, async () => {
    const heldWrite = ["opposite", "opposite-success", "presentation", "projection-between-toggles"].includes(concurrent);
    const failingWrite = concurrent === "refused" || concurrent === "rejected";
    const translated = source.slice(source.indexOf("let recoveringNativeState"), source.indexOf("type Journal"));
    const save = source.slice(source.indexOf("function saveNativePreferences"), source.indexOf("function receiptMetadata"));
    const projection = source.slice(source.indexOf("let nativeOwner:"), source.indexOf("const jsReplica"));
    const toggle = source.slice(source.indexOf("export function setTypeSynced"), source.indexOf("export function setProfileSynced")).replace(/^export /, "");
    const code = translated + save + projection + toggle + "\n({ load, setTypeSynced, present: () => applyNativePresentation('updated', null), settled: () => nativePreferenceWrites, project: (text) => { nativeOwner = 'native'; applyNativeProjection(text); } })";
    const metadata = { v: version, enabled: true, checkpointFormat: 1, deviceId: "device", types: { history: true, bookmarks: true }, profiles: {} };
    if (version === 4) metadata.joinTransaction = "paired";
    const installation = { ...metadata, v: version - 2, scopes: { app: { seq: 4 } } };
    let disk = JSON.stringify(metadata);
    let writes = 0;
    let renamed;
    const firstAttempt = Promise.withResolvers();
    const resumeWrite = Promise.withResolvers();
    const context = {
      SyncNative: {
        nativeSyncEnabled: () => true,
        writeNativeSyncPreferences: async (expected, value) => {
          assert.equal(disk, expected);
          writes++;
          if (heldWrite && writes <= 3 && (concurrent !== "opposite-success" || writes === 1)) {
            if (writes === 1) {
              firstAttempt.resolve();
              await resumeWrite.promise;
              if (concurrent === "opposite-success") { disk = value; return true; }
            }
            if (writes === 3) disk = JSON.stringify({ ...metadata, lastSyncedAt: 60 });
            return false;
          }
          if (concurrent === "refused" && writes <= 3) return false;
          if (concurrent === "refused-after-rename" && writes <= 3) {
            if (writes === 3) disk = renamed = value;
            return false;
          }
          if (concurrent === "rejected" && writes === 1) throw new Error("write rejected");
          if (writes === 1 && concurrent === "during") {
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
    const api = runInNewContext(transpileModule(code + "\nfunction save(edit) { return saveNativePreferences(edit); }", { compilerOptions: { target: 9 } }).outputText, context);
    api.load();
    api.project(JSON.stringify({ status: "updated", document: installation, waiting: [] }));
    if (concurrent === true) disk = JSON.stringify({ ...metadata, lastSyncedAt: 55 });
    if (concurrent === "delayed") {
      disk = JSON.stringify({ ...metadata, lastSyncedAt: 60 });
      api.project(JSON.stringify({ status: "updated", document: { ...installation, lastSyncedAt: 50 }, waiting: [] }));
    }
    api.setTypeSynced("history", false);
    if (heldWrite) {
      const firstWrite = api.settled();
      await firstAttempt.promise;
      disk = JSON.stringify({ ...metadata, lastSyncedAt: 50 });
      if (concurrent === "presentation") api.present();
      else api.project(JSON.stringify({ status: "updated", document: { ...installation, lastSyncedAt: 50 }, waiting: [] }));
      if (concurrent.startsWith("opposite")) api.setTypeSynced("history", true);
      else api.setTypeSynced("bookmarks", false);
      resumeWrite.resolve();
      assert.equal(await firstWrite, concurrent === "opposite-success");
    }
    if (failingWrite) {
      const firstWrite = api.settled();
      api.setTypeSynced("history", false);
      assert.equal(await firstWrite, false);
    }
    if (concurrent === "refused-after-rename") {
      const firstWrite = api.settled();
      api.setTypeSynced("history", true);
      assert.equal(await firstWrite, false);
      assert.equal(JSON.parse(renamed).types.history, false);
    }
    assert.equal(await api.settled(), true);
    const saved = JSON.parse(disk);
    if (["projection-between-toggles", "presentation"].includes(concurrent)) {
      assert.deepEqual({ ...saved.types, lastSyncedAt: saved.lastSyncedAt }, { history: false, bookmarks: false, lastSyncedAt: 60 });
    }
    assert.equal(saved.types.history, concurrent === "refused-after-rename" || String(concurrent).startsWith("opposite"));
    if (concurrent === "delayed") assert.equal(saved.lastSyncedAt, 60);
    assert.equal(saved.v, version);
    assert.equal(saved.checkpointFormat, 1);
    if (concurrent === true || concurrent === "during") assert.equal(saved.lastSyncedAt, 55);
    assert.equal(writes, { during: 2, opposite: 3, "opposite-success": 2, presentation: 4, refused: 4, rejected: 2, "projection-between-toggles": 4, "refused-after-rename": 4 }[concurrent] ?? 1);
  });
}

for (const scenario of ["success", "before-marker", "after-marker", "mid-delete", "replaced", "blocked-provider", "refused", "after-local-rename"]) {
  test(`JS Stop and Delete handles ${scenario}`, async (t) => {
    const folder = mkdtempSync(join(tmpdir(), "sync-delete-"));
    t.after(() => rmSync(folder, { recursive: true, force: true }));
    const chain = join(folder, "tag");
    const aside = join(folder, ".deleted-tag-chain-identity");
    const proof = aside + ".marker";
    mkdirSync(chain);
    writeFileSync(join(chain, ".chain-id"), scenario === "replaced" ? "replacement" : "chain-identity");
    writeFileSync(join(chain, "app"), "app records");
    writeFileSync(join(chain, "profile"), "profile records");
    const metadata = source.slice(source.indexOf("function logicalSyncDocument"), source.indexOf("function load()"));
    const stop = source.slice(source.indexOf("async function stopSyncInstallation("), source.indexOf("export function setTypeSynced("));
    const settings = source.slice(source.indexOf("export async function stopSyncForSettings("), source.indexOf("export async function stopSync("));
    const start = source.slice(source.indexOf("export async function turnOnSync("), source.indexOf("async function unlockWithPhrase("));
    const startup = source.slice(source.indexOf("function startAdmittedSync("));
    const active = { v: 1, enabled: true, deviceId: "device", folder, types: {} };
    let disk = JSON.stringify(active);
    let forgotten = 0;
    let attempts = 0;
    let setups = 0;
    const entered = Promise.withResolvers();
    const release = Promise.withResolvers();
    const native = {
      writeStoppedSyncMetadata: async (expected, text) => {
        assert.equal(expected, disk);
        if (scenario === "refused") return false;
        disk = text;
        if (scenario === "after-local-rename") throw new Error("directory sync failed");
        return true;
      },
      newDeviceId: () => "new-id",
      recordedSyncDeleteTarget: () => ({ tag: "tag", identity: "chain-identity" }),
      forget: async () => { forgotten++; },
      attemptSyncDeletion: async (id) => {
        const saved = JSON.parse(disk);
        assert.equal(saved.enabled, false);
        assert.equal(forgotten, 1);
        assert.deepEqual(saved.syncDeleteNotices.at(-1), { id, folder, tag: "tag", identity: "chain-identity" });
        attempts++;
        entered.resolve();
        if (scenario === "blocked-provider") await release.promise;
        if (scenario === "before-marker") return false;
        const { identity } = saved.syncDeleteNotices.at(-1);
        if (readFileSync(join(chain, ".chain-id"), "utf8") !== identity) return false;
        writeFileSync(join(chain, ".sync-data-deleted"), identity);
        if (scenario === "after-marker") return false;
        renameSync(chain, aside);
        renameSync(join(aside, ".sync-data-deleted"), proof);
        rmSync(join(aside, "app"));
        if (scenario === "mid-delete") return false;
        rmSync(aside, { recursive: true });
        rmSync(proof);
        return true;
      },
      createSync: async () => { setups++; return null; },
      enterPhrase: async () => { setups++; return { error: "words" }; },
    };
    const context = {
      SyncNative: native, stopping: false, metadataLoaded: true, newerFormat: false, turningOn: false,
      pairingRecovery: null, pairingAdmission: null, pairingNative: null, nativeCheckpointOnly: false,
      persistenceRefused: () => false, syncHeld: () => false, nativeReplicaSelected: () => false,
      clearTimeout: () => {}, timer: undefined, loading: undefined, running: false, locked: false,
      runCycle: async () => {}, doc: active, DOC: "sync.json", generation: 1,
      loaded: true, stateEra: 0, savedJson: disk, emptyDoc: () => ({ v: 1, enabled: false, deviceId: null }),
      isObject: (value) => !!value && typeof value === "object", readDocument: () => disk,
      clearJournal: () => {}, clearState: () => {}, publishUi: () => {}, publishStalled: () => {},
      __DEV__: false, load: () => { context.doc = JSON.parse(disk); context.savedJson = disk; },
      resetRuntime: () => {}, followNativeSync: () => {}, watchBrowserChanges: () => {},
      watchProfileLoads: () => {}, watchExtensions: () => {}, sealingPasswords: () => false, editJournal: () => {},
    };
    const code = (metadata + settings + stop + start + startup).replace(/^export /gm, "");
    const api = runInNewContext(transpileModule(code + "\n({ startAdmittedSync, stopSyncForSettings, turnOnSync, enterRecoveryPhrase })", { compilerOptions: { target: 9 } }).outputText, context);

    const stopped = api.stopSyncForSettings(true, 1, "device");
    if (scenario === "blocked-provider") {
      await entered.promise;
      assert.ok("error" in await api.turnOnSync("/new"));
      assert.ok("error" in await api.enterRecoveryPhrase("/new", "phrase"));
      release.resolve();
    }
    assert.equal(await stopped, scenario === "refused" ? "refused" : "stopped");
    if (scenario === "refused") {
      assert.equal(JSON.parse(disk).enabled, true);
      assert.equal(forgotten, 0);
      assert.equal(attempts, 0);
      return;
    }
    assert.equal(JSON.parse(disk).enabled, false);
    assert.equal(forgotten, 1);
    assert.equal(JSON.parse(disk).syncDeleteNotices.at(-1).folder, folder);
    const expected = scenario === "after-local-rename" ? 0 : 1;
    assert.equal(attempts, expected);
    api.startAdmittedSync();
    assert.equal(attempts, expected);
    if (scenario !== "blocked-provider") {
      assert.ok("error" in await api.turnOnSync("/new"));
      assert.ok("error" in await api.enterRecoveryPhrase("/new", "phrase"));
    }
    assert.equal(setups, 2);
    assert.equal(attempts, expected);
    if (scenario === "mid-delete") {
      assert.equal(existsSync(chain), false);
      assert.deepEqual(readdirSync(aside).sort(), [".chain-id", "profile"]);
      assert.equal(readFileSync(proof, "utf8"), "chain-identity");
    } else if (scenario === "success" || scenario === "blocked-provider") {
      assert.deepEqual(readdirSync(folder), []);
    } else {
      assert.equal(existsSync(aside), false);
      assert.equal(existsSync(join(chain, ".sync-data-deleted")), scenario === "after-marker");
      assert.equal(readFileSync(join(chain, "app"), "utf8"), "app records");
      assert.equal(readFileSync(join(chain, ".chain-id"), "utf8"), scenario === "replaced" ? "replacement" : "chain-identity");
    }
  });
}

for (const v of [3, 4]) {
  test(`JS presents native-only metadata and forwards Stop for disk v${v}`, async () => {
    const loader = source.slice(source.indexOf("let recoveringNativeState"), source.indexOf("type Journal"));
    const start = source.slice(source.indexOf("function startAdmittedSync("), source.indexOf("  if (__DEV__) {\n    (globalThis as { acSync?: object })")) + "\n}";
    const settings = source.slice(source.indexOf("export async function stopSyncForSettings("), source.indexOf("export async function stopSync(")).replace(/^export /, "");
    const stop = source.slice(source.indexOf("async function stopSyncInstallation("), source.indexOf("async function turnOff("));
    const readback = source.slice(source.indexOf("function adoptStopReadback("), source.indexOf("export function setTypeSynced("));
    const code = loader + start + settings + stop + readback + "\n({ startAdmittedSync, stopSyncForSettings })";
    let disk = JSON.stringify({ v, checkpointFormat: 1, enabled: true, deviceId: "fixture", joinTransaction: "fixture" });
    const ui = [];
    let stops = 0;
    const context = {
      __DEV__: false, nativeReplicaSelected: () => false, isObject: (value) => value !== null && typeof value === "object",
      SyncNative: { stopNativeInstallation: async () => { stops++; disk = '{"v":1,"enabled":false}'; return "stopped"; } },
      DOC: "sync.json", readDocument: () => disk, emptyDoc: () => ({ enabled: false }), defaultTypes: () => ({}),
      doc: {}, loaded: false, locked: false, metadataLoaded: false, savedJson: "", newerFormat: false, generation: 1, stateEra: 0,
      loadRemovals: () => {}, persistenceRefused: () => false, bootstrapValid: () => true, stopping: false, resetRuntime: () => {},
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

for (const v of [3, 4]) {
  test(`a drained v${v} preference edit reports refusal and rolls back before a later edit`, async () => {
    const save = source.slice(source.indexOf("function saveNativePreferences"), source.indexOf("function receiptMetadata"));
    const toggle = source.slice(source.indexOf("export function setTypeSynced"), source.indexOf("export function setProfileSynced")).replace(/^export /, "");
    const metadata = { v: v - 2, enabled: true, deviceId: "device", types: { history: true, bookmarks: true } };
    let disk = JSON.stringify(metadata);
    let accepting = false;
    const context = {
      doc: { ...metadata, scopes: { app: { seq: 4 } } },
      pendingNativePreferences: undefined, nativePreferenceWrites: Promise.resolve(true),
      nativeReplicaSelected: () => true, nativeQuitPaused: () => false, newerFormat: false,
      metadataLoaded: true, persistenceRefused: () => false, pairingAdmission: null,
      typePreferences: {}, generation: 1, savedJson: disk, DOC: "sync.json",
      SyncNative: { writeNativeSyncPreferences: async (expected, next) => {
        assert.equal(expected, disk);
        if (accepting) disk = next;
        return accepting;
      } },
      readDocument: () => disk, publishUi() {}, scheduleSync() {}, emptyDoc: () => ({}), defaultTypes: () => ({}),
      logicalSyncDocument: (value) => value, diskSyncMetadata: JSON.stringify,
    };
    const code = save + toggle + "\nfunction save(edit) { return saveNativePreferences(edit); }\n({ setTypeSynced, settled: () => nativePreferenceWrites })";
    const api = runInNewContext(transpileModule(code, { compilerOptions: { target: 9 } }).outputText, context);
    const failed = api.setTypeSynced("history", false);
    assert.equal(context.doc.types.history, false);
    assert.equal(await api.settled(), false);
    assert.equal(context.doc.types.history, true);
    assert.equal(await failed, false);
    assert.equal(context.doc.scopes.app.seq, 4);
    accepting = true;
    assert.equal(await api.setTypeSynced("bookmarks", false), true);
    assert.deepEqual(JSON.parse(disk).types, { history: true, bookmarks: false });
  });
}

for (const v of [3, 4]) {
  test(`profile toggle waits for its queued v${v} edit and returns refusal`, async () => {
    const save = source.slice(source.indexOf("function saveNativePreferences"), source.indexOf("function receiptMetadata"));
    const toggle = source.slice(source.indexOf("function applyProfilePreference"), source.indexOf("const remoteProfileRecord")).replace(/^export /gm, "");
    const row = { syncId: "profile", enabled: true };
    const disk = JSON.stringify({ v, enabled: true, deviceId: "device", profiles: { local: row }, types: {} });
    const entered = Promise.withResolvers();
    const release = Promise.withResolvers();
    const context = {
      doc: { ...JSON.parse(disk), scopes: {} },
      pendingNativePreferences: undefined, nativePreferenceWrites: Promise.resolve(true),
      nativeReplicaSelected: () => true, nativeQuitPaused: () => false, newerFormat: false,
      metadataLoaded: true, persistenceRefused: () => false, pairingAdmission: null,
      generation: 1, savedJson: disk, DOC: "sync.json",
      SyncNative: { writeNativeSyncPreferences: async () => {
        entered.resolve();
        await release.promise;
        return false;
      } },
      readDocument: () => disk, publishUi() {}, scheduleSync() {}, emptyDoc: () => ({}), defaultTypes: () => ({}),
      logicalSyncDocument: (value) => value, diskSyncMetadata: JSON.stringify,
      pushBookmarkSyncLinks: async () => true,
    };
    const code = save + toggle + "\nfunction save(edit) { return saveNativePreferences(edit); }\n({ setProfileSynced })";
    const api = runInNewContext(transpileModule(code, { compilerOptions: { target: 9 } }).outputText, context);
    let settled = false;
    const toggleResult = Promise.resolve(api.setProfileSynced("local", false)).then((result) => {
      settled = true;
      return result;
    });
    await entered.promise;
    await new Promise((resolve) => setImmediate(resolve));
    assert.equal(settled, false);
    release.resolve();
    assert.equal(await toggleResult, false);
    assert.equal(context.doc.profiles.local.enabled, true);
  });
}
