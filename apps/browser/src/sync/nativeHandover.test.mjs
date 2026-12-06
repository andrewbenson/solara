import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { test } from "node:test";
import { runInNewContext } from "node:vm";

const { transpileModule } = createRequire(import.meta.url)("typescript");
const source = readFileSync(new URL("./engine.ts", import.meta.url), "utf8");
const turn = () => new Promise((resolve) => setImmediate(resolve));

test("quit revokes a slow cycle and aborts a Stop already in flight", { timeout: 5000 }, async () => {
  const chain = Promise.withResolvers();
  const stop = Promise.withResolvers();
  let stopInterrupted = false;
  let refreshes = 0;
  const events = {};
  const outcomes = [];
  const stalled = [];
  let reading = false;
  let saves = 0;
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
    claimNativeSync: async () => true,
    scheduleNativeSync: async () => {},
    computeNativeSyncCycle: () => { reading = true; return chain.promise; },
    runNativeSync: async () => {},
    acceptNativeSyncCycle: async () => true,
    finishNativeSyncCycle: async (_ticket, outcome) => { outcomes.push(outcome); },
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
  const code = lifecycle.replace(/^export /gm, "") + "\n({ start: () => { nativeClaim = claimNativeSync(SyncNative); return nativeClaim; }, stopSync })";
  const api = runInNewContext(transpileModule(code, { compilerOptions: { target: 9 } }).outputText, {
    __DEV__: true, SyncNative: native, quitGeneration: () => quit, doc, generation: 1, setTimeout, clearTimeout,
    timer: undefined, running: false, cycleFinished: undefined, finishCycle: undefined,
    savingNativePreferences: false, syncRedesign: { on: false }, copyJson: (value) => JSON.parse(JSON.stringify(value)),
    sealing: null, pairingWrites: undefined, newerFormat: false,
    loaded: true, locked: false, stopping: false, pairingRecovery: null, pairingCompleting: false,
    syncHeld: () => false, nativeOwnsWorkspace: () => true, nativeBusyWrites: () => 0,
    forceRequests: 0, forcePasswords: false, cycleForcesPasswords: false, extractedThisCycle: new Set(),
    pairingPending: () => false, again: false, watchExtensions: async () => {},
    publishStalled: (message) => { stalled.push(message); },
    save: () => { saves++; },
    refreshNativePresentation: async () => { refreshes++; },
    stopSyncInstallation: () => assert.fail("JS stop was reached with the Swift owner"),
  });

  await api.start();
  events.nativeSyncCycle({ ticket: "ordinary", forcePasswords: false });
  await turn();
  assert.equal(reading, true);
  beginQuit();
  assert.equal(paused, "quit");
  assert.deepEqual(outcomes, []);
  await api.stopSync();
  assert.equal(stalled.length, 1);

  cancelQuit();
  await turn();
  assert.equal(paused, false);
  chain.resolve("ok");
  await turn();
  assert.deepEqual(outcomes, ["interrupted"]);
  assert.equal(doc.lastSyncedAt, 0);
  assert.equal(saves, 0);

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

test("a Swift projection preserves preferences and local profile changes made during the cycle", async () => {
  let projected = Promise.withResolvers();
  let waitingForCheckpointRecovery = true;
  const initial = {
    bootstrap: { phase: "ready" },
    types: { tabs: true, passwords: true },
    profiles: { revived: { syncId: "revived" }, deleted: { syncId: "deleted" } },
    retired: { "p:revived": 5, "p:other": 6 },
    removing: [{ root: "revived" }],
    scopes: { app: { seq: 1 } },
  };
  const lifecycle = source.slice(source.indexOf("let nativeOwner:"), source.indexOf("const jsReplica"));
  const code = lifecycle + "\n({runNativeOrdinary, document: () => doc})";
  const saved = [];
  const context = {
    SyncNative: { computeNativeSyncCycle: () => projected.promise }, quitGeneration: () => 0,
    doc: initial, generation: 1, syncRedesign: { on: false }, copyJson: (value) => JSON.parse(JSON.stringify(value)),
    savingNativePreferences: false, waitingForLoad: new Set(),
    recordsKnown: false, nativePasswordUi: undefined, savedJson: "", DOC: "sync.json", readDocument: () => "",
    publishUi: () => {},
    publishStalled: () => {},
    save: () => {
      if (!waitingForCheckpointRecovery) saved.push(api.document());
    },
  };
  const api = runInNewContext(transpileModule(code, { compilerOptions: { target: 9 } }).outputText, context);
  const running = api.runNativeOrdinary("ticket", false, () => false);
  initial.bootstrap = { phase: "onboarding-completed" };
  initial.types.tabs = false;
  delete initial.profiles.deleted;
  initial.profiles.added = { syncId: "added" };
  delete initial.retired["p:revived"];
  delete initial.removing;
  initial.scopes["p:added"] = { awaitRemote: true };
  context.savingNativePreferences = true;
  projected.resolve(null);
  assert.equal(await running, "retry");
  assert.equal(saved.length, 0);

  projected = Promise.withResolvers();
  waitingForCheckpointRecovery = false;
  const retried = api.runNativeOrdinary("retry", false, () => false);
  projected.resolve(JSON.stringify({
    status: "updated", pending: 0, waiting: [],
    document: {
      bootstrap: { phase: "ready" },
      types: { tabs: true, passwords: true },
      profiles: { revived: { syncId: "revived", themeAdopting: true }, deleted: { syncId: "deleted" }, discovered: { syncId: "discovered" } },
      retired: { "p:revived": 5, "p:other": 7 },
      removing: [{ root: "revived" }],
      scopes: { app: { seq: 2 } },
    },
  }));

  assert.equal(await retried, "ok");
  assert.deepEqual(JSON.parse(JSON.stringify(saved)), [{
    bootstrap: { phase: "onboarding-completed" },
    types: { tabs: false, passwords: true },
    profiles: {
      revived: { syncId: "revived", themeAdopting: true },
      discovered: { syncId: "discovered" },
      added: { syncId: "added" },
    },
    retired: { "p:other": 7 },
    seqs: {},
    scopes: { app: { seq: 2 }, "p:added": { awaitRemote: true } },
  }]);
});
