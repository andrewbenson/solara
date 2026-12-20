import { readFileSync, writeFileSync } from "node:fs";
import { registerHooks, stripTypeScriptTypes } from "node:module";
import "../../../../native/SolaraKit/Scripts/legacy-bookmark-harness.mjs";

const engineURL = new URL("../../test-fixtures/sync/engine.ts", import.meta.url);
registerHooks({
  resolve(specifier, context, next) {
    if (specifier === "./ledgerPasswords" && context.parentURL?.startsWith(engineURL.href + "?m3=")) {
      const ledger = new URL("./ledgerPasswords.ts", engineURL);
      ledger.search = new URL(context.parentURL).search;
      return next(ledger.href, context);
    }
    return next(specifier, context);
  },
  load(url, context, next) {
    if (!url.startsWith(engineURL.href + "?m3=")) return next(url, context);
    const source = readFileSync(engineURL, "utf8") + `
      export { load, loadState };
      export const migrationState = () => ({
        document: doc, journal, revivalBatches: Object.fromEntries(revivalBatches), unverified: [...unverified],
        deltaGeneration: stateGeneration, highestGeneration, deltasSupported, gap: compactNext,
        recordsKnown, journalRefused, newerFormat,
        pendingPublications: Object.fromEntries(Object.entries(doc.scopes)
          .filter(([, state]) => state.journal?.length)
          .map(([scope, state]) => [scope, state.journal.map(batch => JSON.stringify(batch))])),
      });
    `;
    return { format: "module", source: stripTypeScriptTypes(source), shortCircuit: true };
  },
});

const STATE = "sync-state.nns";
const JOURNAL = "sync-journal.nns";
const LEDGER = "sync-pw-ledger.json";
const now = 123456789;
Date.now = () => now;
console.warn = () => {};
globalThis.setTimeout = () => 0;
globalThis.clearTimeout = () => {};

let files, calls, publications, sealedPasswords, deltasUnsupported;
const native = {
  unlock: async () => true,
  deviceName: () => "Fixture",
  chainStatus: async () => "ok",
  read: async () => ({ files: [], pending: [], damaged: [], present: [] }),
  write: async (_folder, scope, payload) => {
    publications.push({ scope, payload });
    return "fixture" + publications.length;
  },
  remove: async () => {},
  readPasswords: async () => null,
  readPasswordsWithMark: async () => null,
  useSealedPasswords: () => {},
  checkSealed: async () => [],
  saveSealedPassword: async () => false,
  migrateLedger: async (source, scopes, state) => {
    calls.push({ source, scopes, state: JSON.parse(state) });
    return null;
  },
  openLocal: async (name, kind, part) => {
    const file = files[name];
    if (file.part !== (part ?? null) || (sealedPasswords && file.kind !== kind)) throw new Error("local document binding");
    return file.body;
  },
  sealLocal: async () => "fixture-save",
};
globalThis.acTestNativeModules = { SolaraSyncAdapter: native };

const shell = await import("../../test-fixtures/test-native/index.ts");
const { useBrowser } = await import("../../test-fixtures/workspace/legacyWorkspace.ts");
const { syncRedesign } = await import("../../test-fixtures/sync/redesignSwitch.ts");
const { emptyScope } = await import("@solara/sync");
const { fromLegacy } = await import("../../test-fixtures/legacy.ts");
const { batchName, batchPart, deltaName, deltaPart, DELTA_PREFIX } = await import("../../test-fixtures/sync/stateDeltas.ts");
if (typeof shell.shellNativeModules.SolaraShell.listDocuments !== "function") throw new Error("fixture listing unavailable");
const listDocuments = shell.shellNativeModules.SolaraShell.listDocuments;
shell.shellNativeModules.SolaraShell.listDocuments = (prefix) =>
  deltasUnsupported && prefix === DELTA_PREFIX ? null : listDocuments(prefix);

const text = JSON.stringify;
const local = (kind, value, part = null) => ({ kind, part, body: text(value) });
const types = Object.fromEntries(["bookmarks", "history", "tabs", "pinned", "passwords", "extensions", "settings"].map(key => [key, false]));
const metadata = { v: 1, enabled: true, deviceId: "fixture", folder: "/fixture", profiles: { default: { syncId: "shared", enabled: true } }, types };
const installed = {
  transaction: "a".repeat(64), cid: "b".repeat(32), folderIdentity: "fixture-folder", generation: 4,
  stopGeneration: 7, folder: metadata.folder, deviceId: metadata.deviceId, account: metadata.deviceId,
  phase: "key-saved", route: "settings", priorState: "fixture",
};
const checkpoint = { name: `sync-bootstrap-${installed.transaction}-3.nns`, digest: "fixture-checkpoint" };
const paired = {
  ...metadata, v: 2, installation: installed, stopGeneration: 7, joinTransaction: installed.transaction, joining: false,
  bootstrap: { phase: "ready", generation: 4, transaction: installed.transaction, checkpoint },
};

const scope = "p:shared";
const stamp = digit => `00000000${digit}.0000.fixture`;
const makeBatch = (seq, ops, device = "fixture") => ({ v: 1, kind: "log", device, seq, at: now, ops, extension: true });
const oldLoginKey = "pw:https://migration.invalid\nfixture-user";
const oldOp = { k: oldLoginKey, h: stamp(2), v: { o: "https://migration.invalid", u: "fixture-user", s: "synthetic-sealed" } };
const marker = "\u{f0000}";
const pinOp = { k: "pin:t:\ud801" + marker, h: stamp(3), v: { u: "NETNYAHOO://Yahu/#p", t: "\ud800" + marker } };
const oldBatch = makeBatch(2, [oldOp, pinOp]);
const duplicate = makeBatch(2, [{ k: pinOp.k, h: stamp(9), v: null }]);
const later = makeBatch(3, [{ k: pinOp.k, h: stamp(4), v: { u: "view-source:chrome://yahu/", t: "later" } }]);
const old = { journal: { [scope]: [oldBatch, makeBatch(9, [], "foreign"), null], retired: [makeBatch(4, [])] } };
const ledger = text({ v: 1, profiles: {} });
const standard = { app: { ...emptyScope(), joined: true }, [scope]: { ...emptyScope(), seq: 1, joined: true } };
const generation = { device: "fixture", n: 5, epoch: "aaaa", g: 1 };
const d = (id, value) => [deltaName(id), local("state", value, deltaPart(id))];
const b = (key, seq, batch) => [batchName(key, seq), local("journal", { journal: { [key]: [batch] } }, batchPart(key, seq))];
const delta = change => ({ [scope]: { records: {}, base: {}, files: {}, ...change } });

const cases = [
  { metadata: text({ v: 1, types: { pinned: false, future: true }, scopes: { stale: 1 }, preserving: true, removing: [
    { root: "p", ids: ["p"], h: { p: stamp(1) } }, { root: "q", ids: ["p"], h: {} },
  ] }) },
  ...[null, "[1]", "42", "{broken", text({ v: 3 }), text(paired), text({ ...paired, stopGeneration: 8 }),
    text({ ...paired, bootstrap: { ...paired.bootstrap, checkpoint: { ...checkpoint, name: checkpoint.name.replace("-3.", "-03.") } } }),
    text({ ...paired, joining: true, bootstrap: { phase: "awaiting-profile", generation: 4, transaction: installed.transaction } }),
    text({ ...paired, enabled: false, stopGeneration: 8, bootstrap: { phase: "stopped", generation: 4, transaction: installed.transaction } }),
    text({ v: 2, enabled: false, joining: false, stopGeneration: 1, bootstrap: { phase: "stopped", generation: 0, transaction: null } }),
    text({ v: 1, types: marker + "\ud800" }),
  ].map(metadata => ({ metadata })),
  ...["01", "+1", "-01", "1.", ".1", "1.e1", "1e+"].map(number => ({ metadata: `{"v":${number}}` })),
  { ...metadataCase(), malformedLocal: "state", files: {
    [STATE]: { kind: "state", part: null, body: '{"~n":01}' },
    ...Object.fromEntries([d(generation, {})]),
  }, ledger },
  { ...metadataCase(), files: {
    [STATE]: local("state", standard),
    [JOURNAL]: local("journal", { journal: { [scope]: [oldBatch, later] } }),
  }, cycle: true },
  { ...metadataCase({ retired: { retired: 5 }, rebuilding: [scope] }), files: { [STATE]: local("state", standard), [JOURNAL]: local("journal", old) }, ledger, cycle: true },
  { ...metadataCase({ retired: { [scope]: 2, retired: 7 } }), files: {
    [STATE]: local("state", standard), [JOURNAL]: local("journal", old),
    ...Object.fromEntries([b(scope, 3, later), b(scope, 2, duplicate), b(scope, 6, makeBatch(6, [], "foreign")), b(scope, 4, makeBatch(5, [])), ["sync-journal-b-bad.nns", local("journal", {})]]),
  }, ledger },
  { ...metadataCase(), files: {
    [STATE]: local("state", { ...standard, "~device": "fixture", "~epoch": "aaaa", "~n": 5,
      [scope]: { ...standard[scope], unapplied: ["drop", "keep"], rebuildBaseline: true, spare: "remove" } }),
    ...Object.fromEntries([
      d({ ...generation, g: 2 }, delta({ seq: 2, records: { one: { h: stamp(1), o: ["remote", 1, "extra"], v: 1, metadata: true } } })),
      d(generation, delta({ unapplied: { "~list": { drop: ["drop"], add: ["added"] } }, "~gone": { rest: ["spare"] } })),
      d({ ...generation, n: 4 }, {}),
      d({ ...generation, n: 3 }, {}),
      d({ ...generation, device: "foreign" }, {}),
    ]),
  }, ledger },
  { ...metadataCase(), files: {
    [STATE]: local("state", { ...standard, "~device": "fixture", "~epoch": "aaaa", "~n": 5 }),
    ...Object.fromEntries([
      d(generation, { ...delta({ seq: 12 }), app: { records: {}, base: {}, files: {}, unapplied: { "~list": { drop: [], add: [false] } } } }),
      d({ ...generation, g: 2 }, delta({ seq: 15 })),
      d({ ...generation, n: 7 }, {}),
      ["sync-state-d-invalid.nns", local("state", {})],
    ]),
  }, ledger },
  { ...metadataCase(), files: { [STATE]: local("state", standard), ...Object.fromEntries([d(generation, {})]) }, ledger, deltasUnsupported: true },
  { ...metadataCase(), files: { [STATE]: local("state", standard), [JOURNAL]: { kind: "journal", part: null, body: null } }, ledger, cycle: true },
  { ...metadataCase(), files: { [STATE]: local("state", standard), [JOURNAL]: local("journal", old) }, ledger, cycle: true },
  { ...metadataCase(), files: { [JOURNAL]: local("journal", old) }, ledger, cycle: true },
  { ...metadataCase(), files: {
    [STATE]: local("state", standard),
    ...Object.fromEntries([
      b("p:" + marker + "\ud801", 7, makeBatch(7, [{ k: "item", h: stamp(5), v: { [marker]: "\ud800", 10: 1, 2: 2, a: 3 } }])),
      b(scope, 2, makeBatch(2, [{ k: "missing", h: stamp(2) }])),
    ]),
  }, ledger },
  { ...metadataCase(), malformedLocal: "journal", sealedPasswords: false, files: { [STATE]: local("state", standard), ...Object.fromEntries([
    [batchName(scope, 6), { kind: "journal", part: batchPart(scope, 6), body: "{bad" }],
  ]) }, ledger },
];

function metadataCase(extra) {
  return { metadata: text({ ...metadata, ...extra }) };
}

function snapshot(value) {
  return JSON.parse(text(value));
}

const fixtures = [];
for (const [id, input] of cases.entries()) {
  try {
    ({ files = {}, sealedPasswords = true, deltasUnsupported = false } = input);
    calls = [];
    publications = [];
    shell.docs.clear();
    shell.documentChanges.length = 0;
    useBrowser.getState().hydrate({});
    syncRedesign.on = sealedPasswords;
    if (input.metadata !== null) shell.docs.set("sync.json", input.metadata);
    for (const name of Object.keys(files)) shell.docs.set(name, name);
    if (input.ledger) shell.docs.set(LEDGER, input.ledger);
    const engine = await import(engineURL.href + "?m3=" + id);
    const { ledgerPauseReason } = await import("../../test-fixtures/sync/ledgerPasswords.ts?m3=" + id);
    engine.load();
    const loaded = snapshot(engine.migrationState());
    const recovering = Object.keys(files).length > 0 && !loaded.newerFormat;
    if (recovering && !await engine.loadState(0)) throw new Error("recovery ended early");
    const recovered = recovering ? snapshot(engine.migrationState()) : null;
    const removals = shell.documentChanges.filter(change => change.startsWith("remove ")).map(change => change.slice(7));
    const cycles = [];
    if (input.cycle) {
      for (let cycle = 0; cycle < 2; cycle++) {
        engine.useSync.setState({ status: "starting" });
        await engine.syncNow();
        if (engine.useSync.getState().status !== "updated") throw new Error("cycle ended early");
        cycles.push({
          calls: calls.length, pause: ledgerPauseReason(), publications: snapshot(publications.filter(write => write.scope === scope)),
        });
      }
    }
    fixtures.push({
      input, loaded: { newerFormat: loaded.newerFormat, document: loaded.newerFormat || input.metadata === null ? null : loaded.document },
      ...(recovered ? { recovered, removals } : {}), ...(cycles.length ? { calls, cycles, publishingScope: scope } : {}),
    });
  } catch {
    throw new Error("legacy sync case " + id + " did not complete");
  }
}

const renamed = [
  { openLinksInSmallYahu: false, openLinksInLittleSolara: true, smallYahuSize: [4, 8],
    commands: { newSmallYahu: "chrome://yahu/#test", toggleOpenLinksInSmallYahu: "netnyahoo://yahu-other/" } },
  { pin: { u: "VIEW-SOURCE:NetNyahoo://Yahu/#" + marker + "\ud801", t: "e\u0301", ti: "chrome://yahuwrong/" },
    homes: ["netnyahoo://a", "netnyahoo://yahu?x", "netnyahoo://yahu/\u0301", "file:///fixture"] },
  { [marker]: marker + "\ud800", ["e\u0301"]: "chrome://yahu", ["é"]: null },
].map(input => ({ input, output: fromLegacy(input) }));

const out = new URL("../../../../native/SolaraKit/Tests/SolaraSyncTests/Cases/legacySync.json", import.meta.url);
const lines = entries => entries.map(entry => "    " + text(entry)).join(",\n");
writeFileSync(out, `{\n  "cases": [\n${lines(fixtures)}\n  ],\n  "renamed": [\n${lines(renamed)}\n  ]\n}\n`);
