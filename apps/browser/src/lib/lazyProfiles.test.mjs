import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { stripTypeScriptTypes } from "node:module";
import { test } from "node:test";
import { runInNewContext } from "node:vm";

function harness(inventory = () => [""]) {
  let state = { profiles: { default: { id: "default" }, work: { id: "work" }, alias: { id: "alias", dataId: "work" } } };
  const subscribers = new Set();
  const events = new Set();
  const useBrowser = { getState: () => state, subscribe: (listener) => (subscribers.add(listener), () => subscribers.delete(listener)) };
  const context = { console, useBrowser,
    loadedProfiles: async () => inventory(),
    onProfileLoaded: (listener) => (events.add(listener), { remove: () => events.delete(listener) }),
  };
  const source = stripTypeScriptTypes(readFileSync(new URL("./lazyProfiles.ts", import.meta.url), "utf8"))
    .replace(/^import .*;\n/gm, "").replace(/^export /gm, "");
  const api = runInNewContext(`${source}\n({ startProfileInventory, engineProfileLoaded, onLoadedProfilesChanged, refreshLoadedProfiles });`, context);
  return { api, events, subscribers, updateProfiles: (profiles) => {
    const previous = state;
    state = { profiles };
    for (const listener of subscribers) listener(state, previous);
  }, event: (profile) => { for (const listener of events) listener({ profile }); } };
}

const tick = () => new Promise((resolve) => setImmediate(resolve));

test("the compatibility inventory forwards new loaded engines to existing consumers once", async () => {
  const { api, event, events, subscribers } = harness();
  const changes = [];
  const unsubscribe = api.onLoadedProfilesChanged(() => changes.push(api.engineProfileLoaded("work")));
  const stop = api.startProfileInventory();
  await tick();
  assert.equal(api.engineProfileLoaded(""), true);
  assert.equal(api.engineProfileLoaded("work"), false);
  event("work");
  event("work");
  event("unowned");
  assert.equal(api.engineProfileLoaded("work"), true);
  assert.deepEqual(changes, [false, true]);
  unsubscribe();
  stop();
  assert.equal(events.size, 0);
  assert.equal(subscribers.size, 0);
});

test("removing the last model profile for an engine drops its compatibility entry", async () => {
  const { api, event, updateProfiles } = harness();
  const stop = api.startProfileInventory();
  await tick();
  event("work");
  updateProfiles({ alias: { id: "alias", dataId: "work" } });
  assert.equal(api.engineProfileLoaded("work"), true);
  updateProfiles({ default: { id: "default" } });
  event("work");
  assert.equal(api.engineProfileLoaded("work"), false);
  stop();
});

test("refreshes and events from a retired session cannot affect its replacement", async () => {
  let release;
  let reads = 0;
  const { api, events } = harness(() => reads++ === 1 ? new Promise((resolve) => { release = resolve; }) : [""]);
  const stop = api.startProfileInventory();
  await tick();
  const refresh = api.refreshLoadedProfiles();
  const [oldEvent] = events;
  stop();
  const stopReplacement = api.startProfileInventory();
  release(["work"]);
  oldEvent({ profile: "work" });
  await refresh;
  assert.equal(api.engineProfileLoaded("work"), false);
  assert.equal(events.size, 1);
  stopReplacement();
});
