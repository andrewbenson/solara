#!/usr/bin/env node
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import { createHash } from "node:crypto";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { compare, canonical, facts } from "./sidebar-oracle.mjs";
import { launch, session, sleep, wipeRefusal } from "../../../scripts/lib/instance.mjs";
import { profileFixture, profileStats, workspace } from "../../../scripts/lib/workspace-probe.mjs";

const [appArg, scratchArg] = process.argv.slice(2);
if (!appArg || !scratchArg) throw new Error("usage: sidebar-parity.mjs <Debug.app> <fresh scratch>");
const app = path.resolve(appArg), scratch = path.resolve(scratchArg);
if (app.startsWith("/Applications/") || fs.existsSync(scratch)) throw new Error("use an owned Debug app and a new scratch directory");
const refusal = wipeRefusal(scratch);
if (refusal) throw new Error(refusal);
fs.mkdirSync(scratch, { recursive: true });
const manifest = JSON.parse(fs.readFileSync(new URL("./sidebar-parity-cases.json", import.meta.url), "utf8"));
const chosen = process.argv.slice(4).find((argument) => argument.startsWith("--case="))?.slice(7);
const cases = chosen ? manifest.cases.filter((entry) => entry.name === chosen) : manifest.cases;
if (!cases.length) throw new Error("unknown acceptance case");
const started = Date.now();

function sourceHash(root) {
  const hash = createHash("sha256");
  function visit(directory) {
    for (const name of fs.readdirSync(directory).sort()) {
      const file = path.join(directory, name);
      if (fs.statSync(file).isDirectory()) visit(file);
      else { hash.update(path.relative(root, file)); hash.update(fs.readFileSync(file)); }
    }
  }
  visit(root);
  return hash.digest("hex");
}

async function bounded(inst, work, predicate, label, milliseconds = 45000) {
  const end = Date.now() + milliseconds;
  let value;
  while (Date.now() < end) {
    if (Date.now() - started > 30 * 60 * 1000) throw new Error("acceptance driver exceeded thirty minutes");
    try { process.kill(inst.pid, 0); } catch { throw new Error(`instance exited while waiting for ${label}`); }
    value = await work();
    if (predicate(value)) return value;
    await sleep(100);
  }
  throw new Error(`${label} timed out: ${JSON.stringify(value)}`);
}

async function snapshot(inst) {
  const { profileOrder, profiles, windowOrder, windows, tabs, groups, splits, parkedPins } = await workspace(inst);
  const bookmarks = {}, history = {}, nativeIcons = {}, cache = {};
  for (const id of profileOrder) {
    const evidence = await profileFixture(inst, "importEvidence", id);
    assert.ok(evidence.icons && !evidence.icons.error && evidence.history && !evidence.history.error);
    nativeIcons[id] = evidence.icons.pages;
    history[id] = evidence.history.entries.filter(r => /^https?:/.test(r.u)).map(r => r.u).sort();
    const book = await bounded(inst, () => profileFixture(inst, "library", id), b => b.ready && b.hasView, "bookmark owner", 2000);
    bookmarks[id] = Object.values(JSON.parse(book.document).nodes).filter(n => n.kind === "url")
      .map(({ title, url }) => ({ title, url })).sort((a, b) => a.url.localeCompare(b.url));
    cache[id] = evidence.cache;
  }
  const adoption = (await profileFixture(inst, "adoption")).adopting;
  const raw = { profileOrder, profiles, windowOrder, windows, tabs, groups, splits, parkedPins, bookmarks, history, nativeIcons, cache, adoption };

  for (const id of raw.profileOrder) {
    const expected = { historyPages: raw.history[id].length, bookmarks: raw.bookmarks[id].length };
    await bounded(
      inst,
      () => profileStats(inst, id),
      (stats) => stats.historyPages === expected.historyPages && stats.bookmarks === expected.bookmarks,
      `Profile Details counts for ${id} (${JSON.stringify(expected)})`,
      10000,
    );
  }
  const { folders } = await inst.probe("live.snapshot");
  raw.live = folders.map(({ profileId, kind, sources }) => ({ profile: profileId, kind, sources })).sort((a, b) => a.profile.localeCompare(b.profile));
  return canonical(raw);
}

async function acceptance(testCase) {
  const route = "swift";
  const directory = path.join(scratch, testCase.name, route);
  fs.mkdirSync(directory, { recursive: true });
  const sourceFile = path.join(directory, "source.json");
  fs.writeFileSync(sourceFile, JSON.stringify(testCase.source));
  const support = path.join(directory, "source");
  execFileSync("python3", [fileURLToPath(new URL("./sidebar-fixture.py", import.meta.url)), sourceFile, support], { timeout: 10000 });
  const initialSourceHash = sourceHash(support);
  const data = path.join(directory, "data");
  const env = { SOLARA_IMPORT_SOURCE_DIR: support, SOLARA_IMPORT_TEST_SECRET: "fixture-secret", ...testCase.event };
  let inst = await launch(app, { data, probe: true, onboarded: true, env, session: session({ profiles: testCase.initial.profiles, tabs: [{ id: "seed", url: "about:blank", title: "", unloaded: false }, ...(testCase.initial.tabs ?? [])], ...(testCase.initial.session ?? {}), settings: { newTabPosition: "bottom", searchSuggestions: false } }), files: testCase.initial.files });
  let before, outcome, after, repeatOutcome;
  try {
    const drive = (action, argument) => inst.probe("settings.import", { action, ...(argument == null ? {} : { argument }) });
    const capability = await drive("state");
    assert.equal(typeof capability.pendingWrites, "number", "Debug app required before source discovery");
    await inst.probe("settings.write", { action: "openImport", arguments: {} });
    let state = await bounded(inst, () => drive("state"), (s) => s.step === "choose", "import window");
    assert.equal(typeof state.pendingWrites, "number", "Debug app required");
    assert.ok(state.browsers.includes(testCase.source.browser));
    state = await drive("select", testCase.source.browser);
    assert.deepEqual(state.profileIds, testCase.discovered.profiles);
    assert.deepEqual(state.profileSpaces, testCase.discovered.spaces);
    await drive("kinds", testCase.request.kinds.join(","));
    await drive("profiles", testCase.request.profiles.join(","));
    await drive("spaces", testCase.request.spaces.join(","));
    await drive("target", testCase.request.target);
    const seededIcons = {};
    for (const icon of testCase.initial.cache ?? []) {
      const { uri } = await profileFixture(inst, "seedIcon", "default", { icon });
      assert.ok(uri, "seeded favicon did not resolve");
      seededIcons[icon.page] = uri;
    }
    const run = async () => assert.equal((await profileFixture(inst, "importStart")).started, true);
    const finishRun = () => bounded(inst, () => profileFixture(inst, "importPending"), result => !result.pending, "import run");

    if (testCase.initial.session?.parkedPins) {
      assert.equal((await workspace(inst)).parkedPins.default?.tabs.length, 1, "parked duplicate exists before import");
    }
    if (testCase.initial.files?.["sync.json"]?.profiles?.default?.themeAdopting) {
      assert.equal((await profileFixture(inst, "adoption")).adopting, true, "adoption metadata is actually persisted before import");
    }
    await run();
    if (testCase.event.SOLARA_IMPORT_TEST_ACK === "holdAdoption") {
      await bounded(inst, () => drive("state"), (s) => s.ackHeld, "handled adoption acknowledgement");
      await drive("cancelRun");
      await drive("ackRelease");
    }
    await finishRun();
    state = await bounded(inst, () => drive("state"), (s) => Object.keys(s.outcome ?? {}).length > 0 && s.pendingWrites === 0, "outcome and writes");
    assert.equal(state.route, "swift");
    outcome = state.outcome;
    fs.writeFileSync(path.join(directory, "outcome.json"), JSON.stringify(state, null, 2));
    before = await snapshot(inst);
    fs.writeFileSync(path.join(directory, "before.json"), JSON.stringify({ outcome, state: before, facts: facts(before) }, null, 2));
    for (const [page, uri] of Object.entries(seededIcons)) assert.equal(before.cache[0][page], uri, "preexisting cache takes precedence");
    compare(outcome, testCase.expected[route].outcome, `${testCase.name}.${route}.outcome`);
    compare(facts(before), testCase.expected[route].state, `${testCase.name}.${route}.state`);
    if (testCase.repeat) {
      await drive("select", testCase.source.browser);
      await drive("kinds", testCase.request.kinds.join(","));
      await drive("profiles", testCase.request.profiles.join(","));
      await drive("spaces", testCase.request.spaces.join(","));
      await drive("target", testCase.request.target);
      await run();
      await finishRun();
      const repeated = await bounded(inst, () => drive("state"), (s) => Object.keys(s.outcome ?? {}).length > 0 && s.pendingWrites === 0, "repeat");
      repeatOutcome = repeated.outcome;
      compare(repeatOutcome, testCase.expected[route].repeat, "dedupe outcome");
      compare(await snapshot(inst), before, "dedupe state");
    }
    await inst.quit();
    inst = await launch(app, { data, probe: true, onboarded: true, env });
    after = await snapshot(inst);
    fs.writeFileSync(path.join(directory, "after.json"), JSON.stringify({ state: after, facts: facts(after) }, null, 2));
    for (const [page, uri] of Object.entries(seededIcons)) assert.equal(after.cache[0][page], uri, "cache precedence survives relaunch");
    compare(facts(after), testCase.expected[route].relaunch ?? testCase.expected[route].state, "persisted oracle");
    compare(after.profiles, before.profiles, "persisted profiles and themes");
    compare(after.groups, before.groups, "persisted folder hierarchy");
    compare(after.tabs.filter((t) => !t.url.startsWith("about:blank")), before.tabs.filter((t) => !t.url.startsWith("about:blank")), "persisted tab roles");
    assert.equal(sourceHash(support), initialSourceHash, "source fixtures are unchanged");
    fs.writeFileSync(path.join(directory, "snapshot.json"), JSON.stringify({ outcome, before, after, repeatOutcome, sourceHash: initialSourceHash }, null, 2));
    return { outcome, before, after, ...(repeatOutcome ? { repeatOutcome } : {}) };
  } finally { await inst.quit().catch(() => {}); }
}

let failures = 0;
for (const testCase of cases) {
  const evidence = path.join(scratch, testCase.name);
  fs.mkdirSync(evidence, { recursive: true });
  if (Date.now() - started > 30 * 60 * 1000) {
    failures++;
    fs.writeFileSync(path.join(evidence, "diff.json"), JSON.stringify({ error: "total runtime deadline" }));
    break;
  }
  try {
    await acceptance(testCase);
    fs.writeFileSync(path.join(evidence, "diff.json"), JSON.stringify({ accepted: true }));
    console.log(`ok ${testCase.name}`);
  } catch (error) {
    failures++;
    fs.writeFileSync(path.join(evidence, "diff.json"), JSON.stringify({ message: error.message, actual: error.actual ?? null, expected: error.expected ?? null, stack: error.stack }, null, 2));
    console.error(`FAIL ${testCase.name}: ${error.message}`);
  }
}
process.exitCode = failures ? 1 : 0;
