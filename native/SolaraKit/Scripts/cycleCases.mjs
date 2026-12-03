import assert from "node:assert/strict";
import { writeFileSync } from "node:fs";
import { registerHooks } from "node:module";
import { deflateRawSync } from "node:zlib";

const [output, ...extra] = process.argv.slice(2);
if (!output || extra.length) throw new Error("Pass only the synthetic output .json.deflate path");
process.env.NODE_ENV = "test";
const now = 1_800_000_000_000;
Date.now = () => now;
let randomness = 0x12345678;
Math.random = () => ((randomness = (Math.imul(randomness, 1664525) + 1013904223) >>> 0) / 2 ** 32);

const root = new URL("../../../", import.meta.url);
const load = (path) => import(new URL(path, root));
await load("apps/browser/src/test-loader.mjs");

const inspectModules = new Map([
  [new URL("packages/sync/src/scope.ts", root).href, `
export { applyAdapter as applyRecordedAdapter };

export function scopeRuntime(state: ScopeState) {
  return { waitingAfterPull: waitingAfterPull.get(state), downloadingRecently: downloadingRecently.get(state) };
}`],
  [new URL("apps/browser/src/sync/ledgerPasswords.ts", root).href, `
let recordedLedgerWrite: Promise<boolean> | undefined;

export async function settleRecordedLedgerWrite() {
  await recordedLedgerWrite;
}`],
  [new URL("apps/browser/src/sync/pinned.ts", root).href, `
let recordingPinProjection = false;

export function recordedPinProjection(profile, { kind, visible, changed, base, known, now, horizon }) {
  const make = { pins: pinnedAdapter, rows: pinnedRowsAdapter, order: pinnedOrderAdapter, looks: groupLooksAdapter, homes: pinnedHomesAdapter, tileFolders: tileFoldersAdapter }[kind];
  if (!make) throw new Error("Unexpected fixture pin adapter");
  recordingPinProjection = true;
  try {
    const result = make(profile).apply(new Map(visible), new Set(changed), (key) => base[key], { known: (key) => known.includes(key), now, horizon, joined: true });
    if (result instanceof Set) {
      if (kind !== "homes") throw new Error("Only homes can partially apply");
      return [...result];
    }
    return result !== false;
  } finally {
    recordingPinProjection = false;
  }
}

export function recordedTileFolders(reset = false) {
  if (reset) localFolders.clear();
  return Object.fromEntries([...localFolders].map(([profile, ids]) => [profile, [...ids]]));
}`],
]);
function instrumentCoordinator(source) {
  const replacements = [
    [
      "function profileAdapters(profileId: string, retiring: boolean, everyType = false): Adapter[] {",
      "function profileAdapters(profileId: string, retiring: boolean, everyType = false, fixtureExtensions?: (profile: string) => ExtensionsAdapter): Adapter[] {",
    ],
    [
      "...(t.extensions && ownsData && extensionSyncAvailable() ? [extensionsOf(profileId)] : []),",
      "...(t.extensions && ownsData && (fixtureExtensions || extensionSyncAvailable()) ? [(fixtureExtensions ?? extensionsOf)(profileId)] : []),",
    ],
    [
      'async function runCycle({ retiring = false, nativeTicket, interrupted }: { retiring?: boolean; nativeTicket?: string; interrupted?: () => boolean } = {}): Promise<"ok" | "idle" | "retry" | void> {',
      `export function recordedCycle(seed, fixture) {
  if (!SyncNative || doc.enabled) throw new Error("Recorded cycles require a fresh test engine");
  doc = { ...emptyDoc(), ...seed, enabled: true, folder: "synthetic-fixture", setupAt: 0 };
  metadataLoaded = true;
  return async (retiring) => {
    await runCycle({ retiring }, fixture);
    return { doc, waiting: [...waitingForLoad], pending: useSync.getState().pending, status: useSync.getState().status };
  };
}

async function runCycle({ retiring = false, nativeTicket, interrupted } = {}, fixture) {`,
    ],
    [
      '  const slow = setTimeout(() => !interrupted?.() && useSync.getState().status === "updated" && publishUi({ status: "updating" }), 1000);',
      "  const slow = undefined;",
    ],
    ["    await watchExtensions();\n    checkActive?.();", "    checkActive?.();"],
    ["const legacyTransport = folderTransport(native, folder);", "const legacyTransport = fixture.transport;"],
    ["adapters: fencedAdapters(appGuard.adapters, checkActive),", "adapters: appGuard.adapters.map((adapter) => fixture.observe(APP_SCOPE, app, adapter)),"],
    ["persist: persistJournal(APP_SCOPE, checkActive),", "persist: (batches) => fixture.persist(APP_SCOPE, batches),"],
    [
      "if (!retire && !engineProfileLoaded(engineProfile(profileId))) {",
      "if (!retire && !fixture.loaded(engineProfile(profileId))) {",
    ],
    ["profileAdapters(profileId, retire), transport, retire", "profileAdapters(profileId, retire, false, fixture.extensions), transport, retire"],
    ["adapters: fencedAdapters(scopeGuard.adapters, checkActive),", "adapters: scopeGuard.adapters.map((adapter) => fixture.observe(scope, state, adapter)),"],
    ["persist: persistJournal(scope, checkActive),", "persist: (batches) => fixture.persist(scope, batches),"],
    [
      'if (!retire && doc.types.extensions && !s.profiles[profileId]?.dataId && extensionSyncAvailable()) await extensionsOf(profileId).reconcile(visible(state, "ext:"), Date.now());',
      'if (!retire && doc.types.extensions && !s.profiles[profileId]?.dataId) await fixture.extensions(profileId).reconcile(visible(state, "ext:"), Date.now());',
    ],
    [
      "if (!interrupted?.() && (doc.v !== 2 || cycleGeneration === generation)) save();\n    if (doc.enabled && (doc.v !== 2 || cycleGeneration === generation)) {",
      "if (!fixture && (doc.v !== 2 || cycleGeneration === generation)) save();\n    if (!fixture && doc.enabled && (doc.v !== 2 || cycleGeneration === generation)) {",
    ],
  ];
  for (const [anchor, seam] of replacements) {
    const first = source.indexOf(anchor);
    if (first < 0 || source.indexOf(anchor, first + anchor.length) >= 0) throw new Error("The admitted cycle test seam moved: " + anchor.split("\n")[0]);
    source = source.replace(anchor, () => seam);
  }
  return source;
}

const coordinatorURL = new URL("apps/browser/src/sync/engine.ts", root).href;
registerHooks({
  load(url, context, next) {
    const loaded = next(url, context);
    const inspect = inspectModules.get(url);
    const coordinator = url.startsWith(coordinatorURL + "?recorded=");
    if ((!inspect && !coordinator) || loaded.source == null) return loaded;
    const source = typeof loaded.source === "string" ? loaded.source : new TextDecoder().decode(loaded.source);
    const pinDispatch = "if (nativeOwnsWorkspace()) return applyNativePins";
    if (inspect?.includes("recordedPinProjection") && source.split(pinDispatch).length !== 7) throw new Error("The six native pin dispatch seams moved");
    let inspected = inspect?.includes("recordedPinProjection")
      ? source.replaceAll(pinDispatch, "if (!recordingPinProjection && nativeOwnsWorkspace()) return applyNativePins")
      : source;
    if (inspect?.includes("settleRecordedLedgerWrite")) {
      const receipt = "    return writing;";
      if (source.split(receipt).length !== 2) throw new Error("The ledger receipt seam moved");
      inspected = source.replace(receipt, "    recordedLedgerWrite = writing;\n" + receipt);
    }
    return { ...loaded, source: coordinator ? instrumentCoordinator(source) : inspected + "\n" + inspect + "\n" };
  },
});


let fixtureNative;
let nativeWorkspace = false;
const { requireNativeModule } = await load("apps/browser/src/test-native/expo.ts");
const fakeSettings = requireNativeModule("SolaraSettings");
globalThis.acTestNativeModules = {
  SolaraSyncAdapter: {
    chainStatus: async (folder) => folder === "synthetic-fixture" ? "ok" : "unavailable",
    deviceName: () => fixtureNative.name(),
    newDeviceId: () => fixtureNative.newDeviceId(),
    readPasswords: (...args) => fixtureNative.readPasswords(...args),
    get useSealedPasswords() { return fixtureNative.sealed ? () => true : undefined; },
    readPasswordsWithMark: (...args) => fixtureNative.readMarked(...args),
    checkSealed: (...args) => fixtureNative.checkSealed(...args),
    saveSealedPassword: (...args) => fixtureNative.saveSealed(...args),
    migrateLedger: async () => { throw new Error("Fixture already has a ledger"); },
  },
  SolaraStoreAdapter: {
    status: () => ({ active: nativeWorkspace }),
    snapshot: () => null,
    dispatch: (json) => JSON.stringify(fixtureNative.dispatch(JSON.parse(json))),
  },
  SolaraSettings: { ...fakeSettings, libraryCommand: (...args) => globalThis.fixtureLibraryCommand(...args) },
};
const { ApplyRefusal, Clock, canonical, emptyScope, extensionsAdapter, scopeRuntime } = await load("packages/sync/src/index.ts");
const { applyRecordedAdapter } = await load("packages/sync/src/scope.ts");
const { passwordsAdapter } = await load("apps/browser/src/sync/adapters.ts");
const { useBrowser } = await load("apps/browser/src/store/browser.ts");
const { settleRecordedLedgerWrite } = await load("apps/browser/src/sync/ledgerPasswords.ts");
const { newTileFolder } = await load("apps/browser/src/store/tileFolders.ts");
const { recordedPinProjection, recordedTileFolders } = await load("apps/browser/src/sync/pinned.ts");
const { standDown, startNativeStore, withApplier } = await load("apps/browser/src/store/nativeStore.ts");
const { syncRedesign } = await load("apps/browser/src/sync/redesignSwitch.ts");
const stub = await load("apps/browser/src/test-native/index.ts");
const { engineProfile } = await load("apps/browser/src/store/model.ts");

const S = () => useBrowser.getState();
const device = "local";
const literalWirePair = "\u{f0000}\u{f0001}";
const theme = { mode: "auto", stops: [{ color: { r: 0.2, g: 0.3, b: 0.4, a: 1 }, x: 0.2, y: 0.8 }], strength: 0.6 };
const extensionID = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const remoteExtensionID = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const losingBookmarkID = "00000000-0000-4000-8000-000000000002";
const losingBookmarkKey = "bm:" + losingBookmarkID;
const bm = "bm:remote-\udfff-bookmark";
const oldHistory = "h:https://evicted.example/";
const newHistory = "h:https://new-visit.example/";
const localPassword = "pw:https://local.example\nfixture";
const keptPassword = "pw:https://kept.example\nfixture";
const remotePassword = "pw:https://remote.example\nfixture";
const login = (origin, password) => ({ origin, url: origin, username: "fixture", password, created: now - 50 });
const pw = (origin, p) => ({ o: origin, u: "fixture", p });
const clone = (value) => JSON.parse(JSON.stringify(value));
const emptyListing = () => ({ files: [], pending: [], damaged: [], present: [] });
const seed = (entries, seq = 1) => {
  const clock = new Clock("remote", undefined, () => now + 100);
  return { v: 1, kind: "log", device: "remote", seq, at: now + 100, ops: entries.map(([k, v]) => ({ k, h: clock.tick(), v })) };
};
const remoteFile = (id, entries) => ({ id, payload: JSON.stringify(seed(entries)) });
const listed = (...files) => ({ ...emptyListing(), present: files.map(({ id }) => id), files });
const nativeTimeout = globalThis.setTimeout;
const updateProfile = S().updateProfile;
const runtime = (state) => Object.fromEntries(Object.entries(state).map(([scope, value]) => [scope, scopeRuntime(value)]));
const baseView = (prefix, state) => Object.fromEntries(Object.entries(state.base).filter(([key]) => key.startsWith(prefix)));


function pinProjection(state, window) {
  const projected = [];
  for (const id of state.windows[window].tabIds) {
    const tab = state.tabs[id];
    if (!tab) continue;
    const group = Object.values(state.groups).find((group) => group.tabIds.includes(id));
    if (!tab.pinned && !group?.pinned) continue;
    projected.push({ key: tab.pinKey ?? id, group: group?.pinKey ?? group?.id ?? null, url: tab.url,
      home: tab.pinnedUrl ?? null, row: !!tab.pinnedAsRow, groupName: group?.name ?? null });
  }
  return projected;
}

async function record(mode) {
  standDown();
  recordedTileFolders(true);
  nativeWorkspace = mode === "legacy-written";
  const redesign = !nativeWorkspace;
  syncRedesign.on = redesign;
  const joining = mode === "theme-retry";
  const retiring = mode === "retiring";
  const wire = mode === "wire";
  const marker = wire ? literalWirePair : "";
  const name = () => wire ? "Fixture " + marker : "Fixture Mac";
  const wrapped = mode === "wrapped-keys";
  const wrappedLedger = mode === "wrapped-ledger";
  const sharedID = wrapped ? "shared\ufffd" : "shared" + marker;
  stub.docs.clear();
  S().hydrate({});
  useBrowser.setState({ updateProfile });
  const alias = S().createProfile({ name: "Alias", shareWith: "default" });
  if (wrapped) S().updateProfile(alias, { theme: { ...theme, strength: 0.3 } });
  const lazy = S().createProfile({ name: "Lazy" });
  const open = S().createWindow({ url: "https://open.example/" });
  if (mode === "wire") {
    const tab = S().windows[open].tabIds[0];
    useBrowser.setState({ tabs: { ...S().tabs, [tab]: { ...S().tabs[tab], title: "Open " + literalWirePair } } });
  }
  if (wire) S().updateProfile("default", { name: "Local profile " + marker });
  const pin = S().newTab(open, { url: "https://pin.example/" });
  const row = S().newTab(open, { url: "https://row.example/" });
  const tile = S().newTab(open, { url: "https://tile.example/", background: true });
  const groupTab = S().newTab(open, { url: "https://group.example/", background: true });
  S().pinTabs([pin, tile], true);
  useBrowser.setState(newTileFolder(S(), [pin, tile], "Tiles").state);
  const retryTab = nativeWorkspace ? S().newTab(open, { url: "https://home-retry.example/", background: true }) : undefined;
  const group = S().groupTabs(retryTab ? [groupTab, retryTab] : [groupTab], { pinned: true, name: "Group" });
  S().updateGroup(group, { color: "none" });
  if (wire) {
    useBrowser.setState({
      tabs: { ...S().tabs, [row]: { ...S().tabs[row], pinKey: "wire-row" + marker },
        [groupTab]: { ...S().tabs[groupTab], pinnedUrl: "https://group-home.example/" + marker },
        [pin]: { ...S().tabs[pin], pinKey: "wire-tile" + marker, title: "Pin " + marker, tileFolder: { ...S().tabs[pin].tileFolder, name: "Tile " + marker } } },
      groups: { ...S().groups, [group]: { ...S().groups[group], pinKey: "wire-group" + marker } },
    });
  }
  S().pinTabs([row], true, true);
  S().updateSettings({ showFullUrl: true });
  if (wire) S().updateSettings({
    customSearchUrl: "https://search.example/" + marker,
    developerMode: { default: { on: ["wire" + marker + ".example"], off: [], reload: "reload" } },
  });
  S().updateProfile("default", { theme: { ...theme, angle: 18, ...(wire ? { fixture: marker } : {}) } });
  const state = {
    app: { ...emptyScope(), joined: true },
    "p:primary": { ...emptyScope(), joined: true, seq: 6, vv: { local: 6 } },
    "p:retired": { ...emptyScope(), joined: true, seq: 22, vv: { local: 22 } },
  };
  state["p:primary"].records[oldHistory] = { h: new Clock("local", undefined, () => now - 500).tick(), v: { t: "Evicted", n: 1, vt: [now - 500] }, o: [device, 1] };
  state["p:primary"].base[oldHistory] = canonical(state["p:primary"].records[oldHistory].v);
  state["p:retired"].base["tabs:local"] = canonical({ n: name(), tabs: [] });
  if (retiring) {
    state.app.base["dev:local"] = canonical({ n: name() });
    state["p:primary"].base["tabs:local"] = canonical({ n: name(), tabs: [{ u: "https://open.example/", t: "" }] });
  }
  const links = {
    default: { syncId: "primary", enabled: true },
    [alias]: { syncId: sharedID, enabled: true },
    [lazy]: { syncId: "lazy", enabled: true },
    "p-ghost-1": { syncId: "retired", enabled: true, retire: true },
  };
  const newProfileIDs = mode === "fact" ? { [lazy]: "lazy" } : {};
  if (mode === "fact") delete links[lazy];
  if (joining) {
    delete links.default;
    state.app.joined = false;
    state.app.awaitRemote = true;
  }
  const remoteRemoval = seed([["prof:orphan", { n: "Orphan", c: "blue" }]]).ops[0];
  const removing = mode === "fact" ? [{ root: "orphan", ids: ["orphan"], h: { orphan: remoteRemoval.h } }] : [];
  if (removing.length) {
    state.app.records[remoteRemoval.k] = { v: remoteRemoval.v, h: remoteRemoval.h, o: ["remote", 1] };
    state.app.base[remoteRemoval.k] = canonical(remoteRemoval.v);
  }
  const retired = { ["p:" + sharedID]: 8 };
  const loaded = [""];
  const bookmarks = {
    nodes: {
      "bar@default": { kind: "folder", id: "bar@default", parentId: null, title: "Bookmarks Bar", children: [], addedAt: 0 },
      "other@default": { kind: "folder", id: "other@default", parentId: null, title: "Other Bookmarks", children: [], addedAt: 0 },
    },
    roots: { default: { bar: "bar@default", other: "other@default" } },
  };
  const firstHome = `pgh:${groupTab}`;
  const retryHome = `pgh:${retryTab}`;
  const agreedHome = "https://agreed-home.example/";
  if (nativeWorkspace) {
    const primary = state["p:primary"];
    for (const [key, value] of [[firstHome, S().tabs[groupTab].pinnedUrl], [retryHome, agreedHome]]) {
      primary.base[key] = canonical(value);
      primary.records[key] = { h: lastLocal(), v: value, o: [device, 1] };
    }
  }
  const binding = { engine: "", generation: "7", link: "synthetic-fixture\nlocal@0\nprimary" };
  const bookmark = { ...binding, revision: "9", ready: true, readyForSync: mode !== "deferred", document: JSON.stringify(bookmarks), facts: "{}" };
  if (mode === "fact" || wire) {
    const id = "00000000-0000-4000-8000-000000000001";
    bookmarks.nodes["bar@default"].children.push(id);
    bookmarks.nodes[id] = { kind: "url", id, parentId: "bar@default", title: wire ? "Local bookmark " + marker : "wire \ud800", url: "https://local-bookmark.example/", addedAt: now - 20 };
    bookmark.document = JSON.stringify(bookmarks);
    bookmark.facts = JSON.stringify({ ["bm:" + id]: { seq: "4", at: now + 200, after: null, link: binding.link } });
  }
  if (mode === "bookmark-clear") {
    const winning = { k: "u", p: "bar", t: "Winning bookmark", u: "https://winning-bookmark.example/", a: now - 10, pos: "U" };
    state["p:primary"].records[losingBookmarkKey] = { h: seed([[losingBookmarkKey, winning]]).ops[0].h, v: winning, o: ["peer", 1] };
    state["p:primary"].base[losingBookmarkKey] = canonical({ ...winning, t: "Previous bookmark" });
    bookmarks.nodes["bar@default"].children.push(losingBookmarkID);
    bookmarks.nodes[losingBookmarkID] = {
      kind: "url", id: losingBookmarkID, parentId: "bar@default", title: "Losing bookmark", url: winning.u, addedAt: winning.a,
    };
    bookmark.document = JSON.stringify(bookmarks);
    bookmark.facts = JSON.stringify({
      [losingBookmarkKey]: { seq: "21", at: now - 50, after: null, link: binding.link },
      unrelated: { seq: "22", at: now - 50, after: null, link: binding.link },
    });
  }
  const hostCalls = [];
  const intents = [];
  const fixtureErrors = [];
  const effects = [];
  let bookmarkReads = 0;
  let bookmarkCheckpoint;
  let releaseHistoryDelete;
  let historyDeleteFinished = false;
  let attempt = 0;
  globalThis.acTestBookmarkWriter = {
    state: () => ({ state: "owned", generation: binding.generation }),
    snapshot: () => {
      if (++bookmarkReads === 3 && mode === "stale") bookmark.revision = "10";
      return bookmark;
    },
    setBookmarkSyncLinks: (json) => {
      const links = JSON.parse(json);
      const ok = binding.generation !== "8";
      hostCalls.push({ kind: "bookmarkLinks", links, ok });
      if (ok) bookmarkCheckpoint = { generation: binding.generation, links };
      return ok;
    },
    replaceWithRecords: (_profile, document, revision, engine, generation, _request, observations, link) => {
      const ok = mode !== "refused";
      hostCalls.push({ kind: "replace", document, revision, engine, generation, observations: JSON.parse(observations), link, ok });
      if (!ok) throw Object.assign(new Error("fixture refused"), { code: "expired" });
      bookmark.document = document;
      bookmark.revision = String(Number(revision) + 1);
      return { revision: bookmark.revision };
    },
    ackBookmarkFacts: (_profile, engine, records, link, generation) => {
      const accepted = JSON.parse(records);
      hostCalls.push({ kind: "acknowledge", engine, generation, link, records: accepted, ok: true });
      const facts = JSON.parse(bookmark.facts);
      for (const { key, seq } of accepted) if (facts[key] && BigInt(facts[key].seq) <= BigInt(seq)) delete facts[key];
      bookmark.facts = JSON.stringify(facts);
      return true;
    },
    observeBookmarkRecords: (_profile, engine, records, link, generation) => {
      hostCalls.push({ kind: "observe", engine, generation, link, records: JSON.parse(records), ok: true });
      return true;
    },
    clearBookmarkFacts: (_profile, engine, records, generation) => {
      const keys = JSON.parse(records);
      const ok = mode !== "bookmark-clear" || attempt > 0;
      hostCalls.push({ kind: "clear", engine, generation, link: binding.link, records: keys, ok });
      if (!ok) return false;
      const facts = JSON.parse(bookmark.facts);
      for (const { key, seq } of keys) {
        if (facts[key] && BigInt(facts[key].seq) <= BigInt(seq)) delete facts[key];
      }
      bookmark.facts = JSON.stringify(facts);
      return true;
    },
  };
  globalThis.fixtureLibraryCommand = async (method, engine, args) => {
    if (method === "addHistoryVisits") {
      hostCalls.push({ kind: "historyAdd", engine, visits: args.pages, tolerance: args.toleranceMs });
      if (mode === "history-refused") throw new Error("fixture history add refusal");
      return args.pages.length;
    }
    if (method === "deleteHistory") {
      hostCalls.push({ kind: "historyDelete", engine, urls: args.urls });
      if (mode === "history-refused") await new Promise((release) => { releaseHistoryDelete = release; });
      historyDeleteFinished = true;
    }
  };
  globalThis.setTimeout = (callback, delay, ...args) => {
    if (delay !== 250) return nativeTimeout(callback, delay, ...args);
    hostCalls.push({ kind: "sleep", delay });
    queueMicrotask(callback);
    return 0;
  };
  useBrowser.setState({
    historyReady: { default: true },
    history: { default: [{ url: "https://local-visit.example/", title: "Local visit" + marker, favicon: null, visits: 1, lastVisit: now - 200, visitTimes: [now - 200] }] },
    historyFloor: { default: now - 400 },
  });
  stub.current.device = device;
  const logins = [login("https://local.example", "fixture-local" + marker)];
  stub.passwordStores.set(device, new Map(logins.map((row) => [row.origin + "\n" + row.username, row])));
  let passwordReads = 0;
  const sealedValue = (o, s) => ({ o, u: "fixture", s });
  const sealed = mode === "sealed-retry" || wrappedLedger;
  const marked = sealed ? [{
    origin: "https://local-sealed.example", username: "synthetic" + literalWirePair,
    s: "synthetic-local-token", created: now - 20, modified: now - 20,
  }] : [];
  const ledgerScope = "synthetic-fixture\nlocal@0\nprimary";
  let mark = null;
  globalThis.acTestEngineCall = (method, engine, args) => {
    if (method !== "ac_passwords_mark") return undefined;
    mark = args.value;
    hostCalls.push({ kind: "ledgerMark", engine, mark });
    return { ok: true };
  };
  const remotePin = "pin:t:fixture-remote-member";
  const remoteRow = "pin:t:fixture-remote-row";
  fixtureNative = {
    sealed,
    name,
    newDeviceId: () => {
      if (mode !== "fact") throw new Error("Unexpected new fixture profile");
      return "lazy";
    },
    readPasswords: async (engine) => {
      if (++passwordReads === 2) {
        const kept = login("https://kept.example", "fixture-kept");
        stub.passwordStores.get(device).set(kept.origin + "\n" + kept.username, kept);
      }
      const rows = await stub.readLogins();
      hostCalls.push({ kind: "readLogins", engine, rows: clone(rows) });
      return rows;
    },
    readMarked: async (engine) => {
      hostCalls.push({ kind: "readMarked", engine, rows: clone(marked) });
      return { mark, logins: clone(marked) };
    },
    checkSealed: async (values) => values.map(() => true),
    saveSealed: async (engine, origin, username, token, replacing) => {
      const ok = attempt > 0 || origin === "https://remote.example";
      hostCalls.push({ kind: "saveSealed", engine, origin, username, token, replacing, ok });
      if (ok) marked.push({ origin, username, s: token, created: now - 50, modified: now - 50 });
      return ok;
    },
    dispatch: (command) => {
      if (command.name === "settlePinChoices") {
        const [profile, published] = command.args;
        const choices = { ...S().pinChoices };
        const remaining = Object.fromEntries(Object.entries(choices[profile] ?? {}).filter(([key, stamp]) => published[key] !== stamp));
        if (Object.keys(remaining).length) choices[profile] = remaining;
        else delete choices[profile];
        withApplier(() => useBrowser.setState({ pinChoices: choices }));
        return { rev: 0, result: true };
      }
      if (["applyState", "beginFromSync", "endFromSync"].includes(command.name)) return { rev: 0, result: true };

      if (command.name !== "syncPinsApply") throw new Error("Unexpected synthetic command");
      const [profile, inputs] = command.args;
      const result = inputs.kind === "rows" && attempt === 0 ? false : withApplier(() => recordedPinProjection(profile, inputs));
      hostCalls.push({ kind: "nativePins", profile, inputs, result });
      return { rev: 0, result };
    },
  };
  startNativeStore();

  const localExtensions = {
    ready: true,
    extensions: [{ id: extensionID, version: "1.0", syncable: true, enabled: true, incognito: false, pinned: false, fingerprints: [], ...(wire ? { approved: true, fingerprint: "synthetic-fingerprint" + marker } : {}) }],
    pending: [],
  };
  const extensionIntents = { [extensionID]: { kind: "installed", g: 3 } };
  const extensions = extensionsAdapter({
    read: async () => localExtensions,
    change: async (intent) => {
      hostCalls.push({ kind: "extensionChange", intent, ok: true });
      if (intent.kind === "install") localExtensions.pending.push(intent.id);
      return true;
    },
    intents: () => extensionIntents,
    settleIntents: (published) => {
      hostCalls.push({ kind: "settleExtensions", published: clone(published) });
      for (const id of Object.keys(published)) delete extensionIntents[id];
    },
    keepInstalled: (id) => hostCalls.push({ kind: "keepExtension", id }),
  });
  if (mode === "history-refused") {
    const entry = S().history.default[0];
    const key = "h:" + entry.url;
    const value = { t: entry.title, n: entry.visits, vt: entry.visitTimes };
    state["p:primary"].records[key] = { v: value, h: lastLocal(), o: [device, 1] };
    state["p:primary"].base[key] = canonical(value);
  }
  function lastLocal() { return new Clock(device, undefined, () => now - 1).tick(); }
  const angleKey = "pth:primary:angle";
  if (joining) {
    const actual = S().updateProfile;
    useBrowser.setState({ updateProfile: (id, patch) => {
      if (attempt === 0 && Object.keys(patch).length === 1 && patch.theme) throw new Error("synthetic theme refusal");
      return actual(id, patch);
    } });
    state.app.records[angleKey] = { v: { a: 72 }, h: lastLocal(), o: ["peer", 1] };
  }
  const malformedApp = [
    ["set:fixture-\ud800", null],
    ["share:shared\ud800", null],
    ["pth:shared\ud800", { t: theme }],
  ];
  const malformedPassword = "pw:https://collision.example\n\ud800";
  const malformedProfile = [
    [malformedPassword, null],
    ["devmode:on:fixture-\ud800", null],
    ["ext:fixture-\ud800", null],
  ];
  if (wrapped) {
    const [themeKey, themeValue] = malformedApp[2];
    state.app.records[themeKey] = { v: themeValue, h: lastLocal(), o: ["peer", 1] };
    state.app.unapplied.push(themeKey);
    const extensionKey = "ext:agreed-\ud800";
    const extensionValue = { on: true, inc: false, pin: false };
    state["p:primary"].records[extensionKey] = { v: extensionValue, h: lastLocal(), o: ["peer", 1] };
    state["p:primary"].base[extensionKey] = canonical(extensionValue);
  }
  const appEntries = nativeWorkspace ? [] : [
    ["prof:primary", { n: mode === "wire" ? "Remote Profile " + literalWirePair : "Remote Profile", c: "blue", i: null, d: true }],
    ["pth:primary", { t: theme }],
    ...(joining ? [] : [[angleKey, { a: 72 }]]),
    ["set:bookmarksBar", { v: "always" }],
    ...(wrapped ? malformedApp : []),
  ];
  const listings = {
    app: listed(remoteFile("remote-app", appEntries)),
    "p:primary": listed(remoteFile("remote-primary", [
      ...(mode === "bookmark-clear" ? [] : [[bm, { k: "u", p: "bar", t: "Remote \udfff", u: "https://remote.example/", a: now - 10, pos: "U" }]]),
      [newHistory, { t: "New visit" + marker, n: 1, vt: [now - 100] }],
      ["tabs:remote", { n: "Remote", tabs: [{ u: "https://remote-tab.example/", t: "Remote tab" }] }],
      [remotePassword, sealed ? sealedValue("https://remote.example", "synthetic-remote-token") : pw("https://remote.example", "fixture-remote" + marker)],
      [keptPassword, sealed ? sealedValue("https://kept.example", "synthetic-kept-token") : pw("https://kept.example", "fixture-other")],
      ...(wrapped ? malformedProfile : []),
      ...(wrappedLedger ? [[malformedPassword, { o: "https://collision.example", u: "\ud800", s: "synthetic-lone-token" }]] : []),
      ...(mode === "history-refused" ? [["h:https://local-visit.example/", null]] : []),
      ...(nativeWorkspace ? [
        [firstHome, "https://remote-home.example/"],
        [retryHome, "https://remote-retry-home.example/"],
        [remotePin, { g: group, u: "https://remote-member.example/", t: null, i: null, ti: "", pos: "U" }],
        [remoteRow, { g: null, u: "https://remote-row.example/", t: null, i: null, ti: "", pos: "V" }],
        ["pinrow:fixture-remote-row", 1],
      ] : []),
      ["ext:" + remoteExtensionID, { on: false, inc: false, pin: true }],
      ...(nativeWorkspace ? [] : [["devmode:on:example.test", { v: 1 }]]),
    ])),
    ["p:" + sharedID]: emptyListing(),
    "p:retired": emptyListing(),
    "p:lazy": emptyListing(),
  };
  if (nativeWorkspace) {
    listings["p:primary"].pending.push("pin-home-download");
    listings["p:primary"].present.push("pin-home-download");
  }
  if (mode === "deferred") {
    listings["p:primary"].pending.push("pending");
    listings["p:primary"].damaged.push({ id: "damaged", age: 0 });
    listings["p:primary"].present.push("pending", "damaged");
  }
  if (mode === "wire") {
    const scope = listings["p:primary"];
    for (let seq = 1; seq <= 41; seq++) {
      const id = "wire-" + seq;
      scope.files.push({ id, payload: JSON.stringify(seed([], seq)) });
      scope.present.push(id);
    }
    const snapshot = {
      v: 1, kind: "snapshot", device: "peer", at: now - 700_000, vv: { peer: 1 }, seen: { peer: now - 700_000 },
      records: {
        ["tabs:wire-\ud800"]: { h: lastLocal(), v: { n: "Wire", tabs: [{ u: "https://wire.example/", t: "\udfff" }] }, o: ["peer", 1] },
        ["tabs:wire-\u{f0000}\u{f0001}"]: { h: lastLocal(), v: { n: "Wire", tabs: [{ u: "https://literal.example/", t: "\u{f0000}\u{f0001}" }] }, o: ["peer", 1] },
        ["tabs:wire-�"]: { h: lastLocal(), v: { n: "Wire", tabs: [{ u: "https://replacement.example/", t: "�" }] }, o: ["peer", 1] },
      },
    };
    scope.files.push({ id: "wire-snapshot", payload: JSON.stringify(snapshot) });
    scope.present.push("wire-snapshot");
    const mixed = scope.files[0];
    const file = JSON.parse(mixed.payload);
    file.ops.push({ k: "tabs:remote", h: new Clock("remote", undefined, () => now + 200).tick(), v: { n: "Wire", tabs: [{ u: "https://remote-tab.example/", t: "\ud800" }] } });
    mixed.payload = JSON.stringify(file);
  }
  const lastClock = lastLocal();
  const files = {};
  let fileID = 0;
  const transport = {
    async read(scope, known) {
      effects.push({ read: scope, known });
      const initial = listings[scope];
      if (!initial) throw new Error("Missing synthetic listing");
      const written = files[scope] ?? [];
      return {
        ...initial,
        files: [...initial.files, ...written].filter(({ id }) => !known.includes(id)),
        present: [...initial.present, ...written.map(({ id }) => id)],
      };
    },
    async write(scope, payload) {
      const id = "f" + ++fileID;
      (files[scope] ??= []).push({ id, payload });
      effects.push({ write: scope, id, payload });
      return id;
    },
    async remove(scope, ids) {
      effects.push({ remove: scope, ids });
    },
  };
  const observe = (scope, state, adapter) => ({
    ...adapter,
    apply: async (view, changed, base, records) => {
      const prefix = adapter.prefix;
      const intent = {
        scope, prefix, changed: [...changed], visible: Object.fromEntries(view), base: baseView(prefix, state),
        stamps: Object.fromEntries(Object.entries(state.records).filter(([key]) => key.startsWith(prefix)).map(([key, value]) => [key, value.h])),
        now: records.now, horizon: records.horizon, joined: records.joined,
      };
      try {
        const outcome = mode === "sealed-retry" && attempt === 0 && prefix === "devmode:" ? false : await adapter.apply(view, changed, base, records);
        intents.push({ ...intent, result: outcome instanceof Set ? { written: [...outcome] } : outcome === false ? "failed" : "applied" });
        return outcome;
      } catch (error) {
        if (nativeWorkspace && (prefix === "pin" || prefix === "pgh:")) fixtureErrors.push(error);
        intents.push({ ...intent, result: error instanceof ApplyRefusal ? { refused: [...error.refused] } : "failed" });
        throw error;
      }
    },
  });
  const { recordedCycle } = await load("apps/browser/src/sync/engine.ts?recorded=" + mode);
  const initial = { deviceId: device, clock: lastClock, joining, profiles: links, scopes: state, retired, removing };
  const cycle = recordedCycle(initial, {
    transport, observe, loaded: (engine) => loaded.includes(engine), extensions: () => extensions,
    persist: async (scope, batches) => effects.push({ journal: scope, batches: batches.map((item) => JSON.stringify(item)) }),
  });
  const cases = [];
  let cycleDoc = initial;
  let waitingAtStart = [];
  for (let i = 0; i < (nativeWorkspace || mode === "sealed-retry" || joining || mode === "fact" || mode === "bookmark-replaced" || mode === "bookmark-clear" ? 2 : 1); i++) {
    attempt = i;
    if (mode === "bookmark-replaced" && i === 1) bookmark.generation = binding.generation = "8";
    if (nativeWorkspace && i === 1) {
      const tab = S().tabs[retryTab];
      withApplier(() => useBrowser.setState({ tabs: { ...S().tabs, [retryTab]: { ...tab, pinnedUrl: agreedHome } } }));
    }
    const frozenListings = Object.fromEntries(Object.entries(listings).map(([scope, listing]) => [
      scope, { ...listing, files: [...listing.files, ...(files[scope] ?? [])], present: [...listing.present, ...(files[scope] ?? []).map(({ id }) => id)] },
    ]));
    const input = clone({
      mode, attempt, fileID, retiring, now, device, lastClock: cycleDoc.clock, deviceName: name(), joining: cycleDoc.joining, redesign, nativeWorkspace,
      waitingAtStart, state: cycleDoc.scopes, links: cycleDoc.profiles, retired: cycleDoc.retired, removing: cycleDoc.removing, newProfileIDs, loaded, listings: frozenListings,
      browser: S(), bookmark, firstHome, retryHome, agreedHome, localExtensions, extensionIntents, logins, alias, lazy, runtime: runtime(cycleDoc.scopes),
      tileFolders: recordedTileFolders(), sealed, ledgerScope, ledger: stub.docs.get("sync-pw-ledger.json"), marked, mark, bookmarkCheckpoint,
    });
    const { doc, waiting, pending, status } = await cycle(retiring);
    if (sealed) await settleRecordedLedgerWrite();
    cycleDoc = doc;
    waitingAtStart = waiting;
    if (fixtureErrors.length) throw fixtureErrors[0];
    assert.equal(status, (joining && i === 0) || (mode === "bookmark-replaced" && i === 1) ? "stalled" : "updated", mode);
    if (mode === "history-refused") {
      assert.deepEqual(hostCalls.filter(({ kind }) => kind.startsWith("history")).map(({ kind }) => kind), ["historyDelete", "historyAdd"]);
      assert.equal(typeof releaseHistoryDelete, "function");
      assert.equal(historyDeleteFinished, false);
    }
    if (mode === "bookmark-clear") {
      assert.deepEqual(hostCalls.filter(({ kind }) => ["replace", "observe", "clear"].includes(kind)).map(({ kind }) => kind),
        i === 0 ? ["replace", "clear"] : ["observe", "clear"]);
      assert.deepEqual(hostCalls.find(({ kind }) => kind === "clear").records, [{ key: losingBookmarkKey, seq: "21" }]);
      assert.equal(JSON.parse(bookmark.document).nodes[losingBookmarkID].title, "Winning bookmark");
      assert.equal(losingBookmarkKey in JSON.parse(bookmark.facts), i === 0);
    }
    if (wrapped || wrappedLedger) {
      const keys = wrapped ? [...malformedApp, ...malformedProfile].map(([key]) => key) : [malformedPassword];
      for (const key of keys) {
        const intent = intents.find(({ changed }) => changed.includes(key));
        assert.ok(intent, "each malformed key reached its admitted adapter");
        assert.equal(doc.scopes[intent.scope].unapplied.includes(key), wrappedLedger, "expected JS receipt for malformed key");
      }
    }
    const expected = clone({
      status, bookmarkCheckpoint, ledger: stub.docs.get("sync-pw-ledger.json"), clock: doc.clock, state: doc.scopes, joining: doc.joining, runtime: runtime(doc.scopes), tileFolders: recordedTileFolders(),
      pending, links: doc.profiles, retired: doc.retired ?? {}, removing: doc.removing ?? [], waiting, effects, intents, hostCalls,
      bookmarkFacts: JSON.parse(bookmark.facts), history: S().history.default, floor: S().historyFloor.default, profile: S().profiles.default,
      pins: nativeWorkspace ? pinProjection(S(), open) : undefined,
    });
    if (mode === "history-refused") {
      releaseHistoryDelete();
      await Promise.resolve();
      assert.equal(historyDeleteFinished, true);
      assert.equal(JSON.stringify(S().history.default) === JSON.stringify(input.browser.history.default), true);
    }
    cases.push({ input, expected });
    effects.length = intents.length = hostCalls.length = 0;
  }
  globalThis.setTimeout = nativeTimeout;
  return cases;
}

async function recordPasswordKeyProbes() {
  const origin = "https://collision.example";
  const localUser = "\ufffd";
  const loneUser = "\ud800";
  const localKey = `pw:${origin}\n${localUser}`;
  const loneKey = `pw:${origin}\n${loneUser}`;
  const cef = stub.solaraCoreNativeModules.SolaraCEF;
  const { savePassword, deletePassword } = cef;
  syncRedesign.on = true;
  stub.current.device = device;
  const results = [];
  for (const scenario of ["base-only-tombstone", "live-tombstone", "live-record", "refused-save", "representable-refused-save"]) {
    const row = { ...login(origin, "synthetic-original"), username: localUser };
    const storeKey = `${origin}\n${localUser}`;
    const rows = new Map([[storeKey, row]]);
    stub.passwordStores.set(device, rows);
    const representable = scenario === "representable-refused-save";
    const key = representable ? localKey : loneKey;
    const value = scenario.endsWith("tombstone") ? null : { o: origin, u: representable ? localUser : loneUser, p: "synthetic-peer" };
    const agreed = { o: origin, u: localUser, p: "synthetic-original" };
    const state = { ...emptyScope(), joined: true };
    state.base[localKey] = canonical(agreed);
    if (scenario !== "base-only-tombstone") state.records[localKey] = { h: "1", v: agreed, o: ["local", 1] };
    state.records[key] = { h: "2", v: value, o: ["peer", 1] };
    let deletes = 0;
    let saves = 0;
    cef.deletePassword = async (...args) => {
      deletes++;
      return deletePassword(...args);
    };
    cef.savePassword = async (...args) => {
      saves++;
      return scenario.endsWith("refused-save") ? { ok: false } : savePassword(...args);
    };
    globalThis.setTimeout = (callback, delay, ...args) => delay === 250 ? queueMicrotask(callback) : nativeTimeout(callback, delay, ...args);
    try {
      const adapter = passwordsAdapter("default", () => true, async () => [...rows.values()]);
      const left = await applyRecordedAdapter(state, adapter, new Set([key]), now, 1e12, true);
      const preserved = rows.get(storeKey) === row;
      assert.equal(preserved, !representable);
      assert.equal(left.has(key), scenario.endsWith("refused-save"));
      assert.equal(deletes, representable ? 1 : 0);
      assert.equal(saves, scenario.endsWith("tombstone") ? 0 : 1);
      results.push({ input: { mode: "password-key-probe", scenario }, expected: { preserved, unapplied: left.has(key), deletes, saves } });
    } finally {
      cef.savePassword = savePassword;
      cef.deletePassword = deletePassword;
      globalThis.setTimeout = nativeTimeout;
    }
  }
  return results;
}

const cases = [];
for (const mode of ["deferred", "refused", "stale", "fact", "legacy-written", "retiring", "history-refused", "sealed-retry", "theme-retry", "wire", "bookmark-replaced", "bookmark-clear", "wrapped-keys", "wrapped-ledger"]) cases.push(...await record(mode));
cases.push(...await recordPasswordKeyProbes());
writeFileSync(output, deflateRawSync(JSON.stringify(cases)));
