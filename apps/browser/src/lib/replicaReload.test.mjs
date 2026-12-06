import assert from "node:assert/strict";
import { test } from "node:test";

const listeners = new Set();
const removed = [];
const sent = [];
let frozen = false;
globalThis.acTestNativeModules = {
  SolaraStoreAdapter: {
    status: () => ({ active: true, frozen }),
    dispatch(json) {
      sent.push(...[JSON.parse(json)].flat().map(({ name }) => name));
      return JSON.stringify({ rev: 1, patches: [] });
    },
    freeze: () => true,
    addListener(_event, listener) {
      listeners.add(listener);
      return { remove: () => { listeners.delete(listener); removed.push(listener); } };
    },
  },
};

const { useBrowser } = await import("../store/browser.ts");
const { attachReplica, nativeStoreActive, nativeStoreRev, standDown, startNativeStore, whileReplicaAttached } = await import("../store/nativeStore.ts");

test("reattachment retires callbacks from the previous owner and stand-down detaches the current subscription", () => {
  startNativeStore();
  attachReplica(useBrowser);
  assert.equal(listeners.size, 1);
  attachReplica(useBrowser);
  assert.equal(listeners.size, 1);
  assert.equal(removed.length, 1);
  assert.equal(sent.includes("createWindow"), false);

  const before = nativeStoreRev();
  removed[0]({ event: JSON.stringify({ rev: before + 1, patch: { rev: before + 1 } }) });
  removed[0]({ event: JSON.stringify({ reset: true }) });
  assert.equal(nativeStoreActive(), true, "a queued reset from the retired replica must be ignored");
  standDown();
  assert.equal(nativeStoreRev(), before, "a callback queued by a retired replica must be ignored");
  assert.equal(listeners.size, 0);
});

test("probing a reset native owner removes the old native and mirror subscriptions", () => {
  startNativeStore();
  let unsubscribed = false;
  attachReplica({
    getState: useBrowser.getState,
    setState: useBrowser.setState,
    subscribe() { return () => { unsubscribed = true; }; },
  });
  frozen = true;
  assert.equal(startNativeStore().active, false);
  assert.equal(listeners.size, 0);
  assert.equal(unsubscribed, true);
});

test("native ownership loss tears down replica observers without another status probe", () => {
  frozen = false;
  startNativeStore();
  attachReplica(useBrowser);
  let stops = 0;
  whileReplicaAttached(() => () => { stops++; });
  frozen = true;
  for (const listener of [...listeners]) listener({ event: JSON.stringify({ reset: true }) });
  assert.equal(nativeStoreActive(), false);
  assert.equal(listeners.size, 0);
  assert.equal(stops, 1);
});

test("reattaching an active replica restarts its compatibility observers", () => {
  frozen = false;
  startNativeStore();
  attachReplica(useBrowser);
  let starts = 0;
  let stops = 0;
  whileReplicaAttached(() => {
    starts++;
    return () => { stops++; };
  });
  attachReplica(useBrowser);
  assert.equal(starts, 2);
  assert.equal(stops, 1);
  standDown();
  assert.equal(stops, 2);
});
