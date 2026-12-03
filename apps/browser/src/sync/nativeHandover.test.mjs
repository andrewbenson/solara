import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { test } from "node:test";
import { runInNewContext } from "node:vm";

const { transpileModule } = createRequire(import.meta.url)("typescript");
const source = readFileSync(new URL("./engine.ts", import.meta.url), "utf8");
const turn = () => new Promise((resolve) => setImmediate(resolve));

test("quit revokes a slow cycle and aborts a Stop already in flight", { timeout: 1000 }, async () => {
  const chain = Promise.withResolvers();
  const stop = Promise.withResolvers();
  let stopInterrupted;
  const events = {};
  const outcomes = [];
  const stalled = [];
  let reading = false;
  let saves = 0;
  let paused = false;
  let stops = 0;
  const doc = { v: 1, enabled: true, folder: "/sync", deviceId: "device", lastSyncedAt: 0 };
  const native = {
    nativeSyncEnabled: () => true,
    addListener: (event, fn) => { events[event] = fn; },
    claimNativeSync: async () => true,
    scheduleNativeSync: async () => {},
    checkpointNativeSync: async () => assert.fail("unexpected checkpoint"),
    readNativeSyncFiles: async () => assert.fail("unexpected folder read"),
    writeNativeSyncFile: async () => assert.fail("unexpected folder write"),
    runNativeSync: async () => {},
    acceptNativeSyncCycle: async () => true,
    finishNativeSyncCycle: async (_ticket, outcome) => { outcomes.push(outcome); },
    pauseNativeSync: async (interrupt) => {
      paused = interrupt ? "quit" : "stop";
    },
    resumeNativeSync: async () => { paused = false; },
    chainStatus: () => { reading = true; return chain.promise; },
  };
  const lifecycle = source.slice(source.indexOf("let nativeOwner:"), source.indexOf("function fencedAdapters("))
    + source.slice(source.indexOf("export async function stopSync("), source.indexOf("async function stopSyncInstallation("));
  const code = lifecycle.replace(/^export /gm, "") + "\n({ start: () => { nativeClaim = claimNativeSync(SyncNative); return nativeClaim; }, pauseSyncForQuit, resumeSyncAfterQuit, stopSync })";
  const api = runInNewContext(transpileModule(code, { compilerOptions: { target: 9 } }).outputText, {
    __DEV__: true, SyncNative: native, doc, generation: 1, setTimeout, clearTimeout,
    timer: undefined, running: false, cycleFinished: undefined, finishCycle: undefined,
    sealing: null, pairingWrites: undefined, nativeCheckpointFailed: false, newerFormat: false,
    loaded: true, locked: false, stopping: false, pairingRecovery: null, pairingCompleting: false,
    syncHeld: () => false, nativeOwnsWorkspace: () => true, nativeBusyWrites: () => 0,
    forceRequests: 0, forcePasswords: false, cycleForcesPasswords: false, extractedThisCycle: new Set(),
    pairingPending: () => false, again: false, watchExtensions: async () => {},
    publishStalled: (message) => { stalled.push(message); },
    save: () => { saves++; },
    stopSyncInstallation: async (_deleteData, interrupted) => {
      stops++;
      stopInterrupted = interrupted;
      await stop.promise;
    },
  });

  await api.start();
  events.nativeSyncCycle({ ticket: "ordinary", forcePasswords: false });
  await turn();
  assert.equal(reading, true);
  assert.equal(await api.pauseSyncForQuit(), true);
  assert.equal(paused, "quit");
  assert.deepEqual(outcomes, []);
  await api.stopSync();
  assert.equal(stalled.length, 1);

  api.resumeSyncAfterQuit();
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
  assert.equal(await api.pauseSyncForQuit(), true);
  assert.equal(paused, "quit");
  assert.equal(completed, 0);
  assert.equal(stopInterrupted?.(), true);
  stop.resolve();
  await Promise.all([first, second]);
  assert.equal(completed, 2);
});
