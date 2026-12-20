import assert from "node:assert/strict";
import { writeFileSync } from "node:fs";
import "./legacy-bookmark-harness.mjs";

const [path, ...extra] = process.argv.slice(2);
assert.ok(path && !extra.length, "Pass a synthetic fixture output path");
const load = (path) => import(new URL(path, import.meta.url));
await load("../../../apps/browser/test-fixtures/test-loader.mjs");

let time = 1_800_000_000_000;
Date.now = () => time;
Math.random = () => 0.5;
let nextTimer = 0;
const activeTimers = new Map();
globalThis.setTimeout = (fn, delay) => {
  activeTimers.set(++nextTimer, { fn, delay });
  return nextTimer;
};
globalThis.clearTimeout = (id) => activeTimers.delete(id);
const scheduled = () => [...activeTimers.values()].at(-1);
const runScheduled = () => {
  const id = [...activeTimers.keys()].at(-1);
  const { fn } = activeTimers.get(id);
  activeTimers.delete(id);
  fn();
};
globalThis.__DEV__ = false;
const folder = new Map();
const events = [];
let pauseRead;
let recording = false;
const native = {
  createSync: async () => "fixture",
  newDeviceId: () => "fixtureprofile",
  deviceName: () => "Fixture Mac",
  unlock: async () => true,
  chainStatus: async () => {
    if (pauseRead) await pauseRead;
    return "ok";
  },
  write: async (_folder, scope, payload) => {
    const id = `f${folder.size + 1}`;
    folder.set(id, { scope, payload });
    if (recording) events.push({ event: "publish", scope, id, payload });
    return id;
  },
  read: async (_folder, scope, known) => {
    const here = [...folder].filter(([, file]) => file.scope === scope);
    return {
      files: here.filter(([id]) => !known.includes(id)).map(([id, file]) => ({ id, payload: file.payload })),
      pending: [], damaged: [], present: here.map(([id]) => id),
    };
  },
  remove: async (_folder, _scope, ids) => ids.forEach((id) => folder.delete(id)),
  openLocal: async (sealed) => JSON.parse(sealed).body,
  sealLocal: async (body, kind, part) => JSON.stringify({ body, kind: kind ?? null, part: part ?? null }),
  useSealedPasswords: () => {},
  checkSealed: async () => [],
  saveSealedPassword: async () => false,
  migrateLedger: async () => null,
  readPasswords: async () => null,
};
globalThis.acTestNativeModules = { SolaraSyncAdapter: native };

const shell = await load("../../../apps/browser/test-fixtures/test-native/index.ts");
const { useBrowser } = await load("../../../apps/browser/test-fixtures/workspace/legacyWorkspace.ts");
const subscribe = useBrowser.subscribe;
const subscriptions = [];
useBrowser.subscribe = (...args) => {
  const unsubscribe = subscribe(...args);
  subscriptions.push(unsubscribe);
  return unsubscribe;
};
function disconnectBrowser() {
  for (const unsubscribe of subscriptions.splice(0)) unsubscribe();
}
const { syncRedesign } = await load("../../../apps/browser/test-fixtures/sync/redesignSwitch.ts");
const { BATCH_PREFIX, DELTA_PREFIX } = await load("../../../apps/browser/test-fixtures/sync/stateDeltas.ts");
const store = shell.shellNativeModules.SolaraShell;
const save = store.saveDocument;
store.saveDocument = async (name, text) => {
  await save(name, text);
  if (recording) events.push({ event: "save", name, ...JSON.parse(text) });
};
const remove = store.removeDocument;
store.removeDocument = (name) => {
  remove(name);
  if (recording) events.push({ event: "remove", name });
};
async function settle() {
  for (let i = 0; i < 10; i++) await new Promise((resolve) => setImmediate(resolve));
}
function disk() {
  return Object.fromEntries([...shell.docs].filter(([name, text]) => name.startsWith("sync-") && name.endsWith(".nns") && text)
    .map(([name, text]) => [name, JSON.parse(text)]));
}
const fixtures = [];
for (const cohort of ["legacy", "sealed"]) {
  syncRedesign.on = cohort === "sealed";
  shell.docs.clear();
  folder.clear();
  events.length = 0;
  activeTimers.clear();
  useBrowser.getState().hydrate({});
  useBrowser.setState({ bookmarksReady: { default: true } });
  const engine = await load(`../../../apps/browser/test-fixtures/sync/engine.ts?journal-recording=${cohort}`);
  engine.startSync();
  assert.ok("ok" in (await engine.turnOnSync("/fixture")));
  await engine.syncNow();
  await settle();
  const before = { metadata: shell.docs.get("sync.json"), files: disk() };
  const title = "Journal fixture 📌";
  useBrowser.getState().addBookmark({ profileId: "default", url: "https://journal.invalid/", title });
  time += 5000;
  recording = true;
  await engine.syncNow();
  await settle();
  recording = false;

  const publishAt = events.findIndex((entry) => entry.event === "publish" && JSON.parse(entry.payload).ops?.some((op) => op.v?.t === title));
  assert.ok(publishAt >= 0, `The real coordinator published the local bookmark (${cohort}, ${events.length} events, ${engine.useSync.getState().status})`);
  const publication = events[publishAt];
  const saveAt = events.findIndex((entry) => entry.event === "save" && entry.name.startsWith(BATCH_PREFIX) &&
    JSON.parse(entry.body).journal[publication.scope]?.some((batch) => JSON.stringify(batch) === publication.payload));
  assert.ok(saveAt >= 0 && saveAt < publishAt);
  const staged = events[saveAt];
  const pruneAt = events.findIndex((entry) => entry.event === "remove" && entry.name === staged.name);
  const checkpointAt = events.findIndex((entry, i) =>
    i > publishAt && entry.event === "save" && (entry.name === "sync-state.nns" || entry.name.startsWith(DELTA_PREFIX)));
  assert.ok(checkpointAt > publishAt && pruneAt > checkpointAt);
  const after = { metadata: shell.docs.get("sync.json"), files: disk() };
  const periodic = scheduled().delay;
  disconnectBrowser();
  const live = await load(`../../../apps/browser/test-fixtures/sync/engine.ts?journal-restart=${cohort}`);
  activeTimers.clear();
  live.startSync();
  await settle();
  const startup = scheduled().delay;
  useBrowser.getState().addBookmark({ profileId: "default", url: "https://scheduler.invalid/", title: "Scheduler fixture" });
  const edited = scheduled().delay;
  let resume;
  pauseRead = new Promise((resolve) => { resume = resolve; });
  const cycle = live.syncNow();
  await settle();
  const duringCycle = scheduled().delay;
  useBrowser.setState((state) => ({ settings: { ...state.settings } }));
  const browserEditDuringCycle = scheduled().delay;
  live.setTypeSynced("tabs", true);
  const syncPreferenceDuringCycle = scheduled().delay;
  await live.syncNow();
  resume();
  pauseRead = undefined;
  await cycle;
  const again = scheduled().delay;
  runScheduled();
  await settle();
  const idle = scheduled().delay;
  fixtures.push({
    cohort, time, before, staged, publication, checkpoint: events[checkpointAt], prune: events[pruneAt],
    after, cadence: { startup, edited, duringCycle, browserEditDuringCycle, syncPreferenceDuringCycle, again, idle, periodic },
  });
  disconnectBrowser();
}
writeFileSync(path, JSON.stringify(fixtures, null, 2) + "\n");
