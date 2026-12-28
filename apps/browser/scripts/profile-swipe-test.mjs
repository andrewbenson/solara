import { workspace, command, closeDriver, pager, gesture as sendGesture, registrations } from "../../../scripts/lib/workspace-probe.mjs";
import assert from "node:assert/strict";
import { sidebarSession, assertSidebarPosition, sidebarEdgeX } from "./sidebar-position-test.mjs";
import { spawnSync } from "node:child_process";
import { copyFileSync, appendFileSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { inflateSync } from "node:zlib";
import { launch, listenerPids, parsePort, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { historyPage } from "../../../scripts/lib/fixture-html.mjs";

const args = process.argv.slice(2);
if (args.includes("--self-test")) {
  const module = fileURLToPath(new URL("../../../scripts/lib/instance.mjs", import.meta.url));
  process.exit(spawnSync(process.execPath, [module, "--self-test"], { stdio: "inherit" }).status ?? 1);
}
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error("usage: node profile-swipe-test.mjs <Debug Solara.app> [--port=<DevTools port>] [--keep-data] [--stale-window] [--only=<case name substring>] | --self-test");
  process.exit(2);
}
const app = resolve(appArg);

const portArg = args.find((a) => a.startsWith("--port="))?.slice("--port=".length);
let port;
try { port = portArg && parsePort(portArg); } catch (error) {
  console.error(`--port: ${error.message}`);
  process.exit(2);
}
const keep = args.includes("--keep-data");
const stale = args.includes("--stale-window");
const only = args.find((a) => a.startsWith("--only="))?.slice("--only=".length).toLowerCase();
let matched = 0;
const scratch = mkdtempSync(join(tmpdir(), "ac-profile-swipe-"));
const data = join(scratch, "data");
const rep = reporter(join(scratch, "profile-swipe.log"), { name: "profile-swipe-test" });
const evidence = { app, data, stale, cases: [] };
let owned;
function ownedDeath() {
  if (!owned || !owned.exited) return null;
  evidence.death ??= { pid: owned.pid, detectedAt: new Date().toISOString(), alive: false,
    portListeners: (() => { try { return listenerPids(owned.port); } catch (e) { return String(e); } })() };
  return Object.assign(new Error(`owned app pid ${owned.pid} died`), { appDied: true });
}
function assertOwnedAlive() {
  const death = ownedDeath();
  if (death) throw death;
}
const server = createServer((req, res) => {
  res.writeHead(200, { "content-type": "text/html" });
  if (req.url.startsWith("/history")) return res.end(historyPage(req.url));
  res.end('<!doctype html><title>Swipe scroll fixture</title><body style="margin:0"><div style="width:2600px;height:4000px;background:linear-gradient(120deg,#ffd9dd,#addbff)">Native scroll fixture</div>');
});

const tab = (id, profileId) => ({ id, profileId, url: "solara://newtab", title: "New Tab" });
const fixture = session(sidebarSession({ profiles: ["Personal", "Work"], tabs: [tab("t1", "default"), tab("t2", "work")] }));

const model = () => workspace(owned);
const drive = (method, ...args) => command(owned, method, ...args);
const inspect = (action = "read") => pager(owned, "w1", action);
const pagerState = async () => (await inspect()).state;
let sidebarX = 120;
const surfaceSwipe = (steps, x = sidebarX, y = 400, interrupt) => sendGesture(owned, "w1", x, y, steps, interrupt);
const fixtureSelection = async () => {
  const window = (await model()).windows.w1;
  return { profileId: window.profileId, activeTabId: window.activeTabIds.default };
};

const snapshotFields = ["windows.profileId", "windows.pager", "windows.profilePager", "windows.selectedTabId",
  "root.chromeWindows", "root.profileOrder", "tabs.url", "root.haptics"];
const untilSnapshot = async (what, accept, ms = 2500, options = {}) => {
  const end = Date.now() + Math.min(ms, 2500);
  let last;
  const remaining = () => {
    const timeout = end - Date.now();
    assert.ok(timeout > 0, `${what}: cross-check deadline`);
    return timeout;
  };
  const requestBudget = () => {
    const timeout = remaining();
    assert.ok(timeout >= 1000, `${what}: minimum request budget`);
    return timeout;
  };
  while (Date.now() < end) {
    assertOwnedAlive();
    last = await owned.snapshot({ fields: snapshotFields, ...options }, { timeout: requestBudget() });
    if (Date.now() >= end) break;
    if (last.consistent && await accept(last, requestBudget) && Date.now() < end) return last;
    if (Date.now() < end) await sleep(Math.min(25, remaining()));
  }
  throw new Error(`${what}: native snapshot did not match (${JSON.stringify(last)})`);
};
const same = (a, b) => { try { assert.deepEqual(a, b); return true; } catch { return false; } };
const crossValue = async (what, read, value, options = {}, ms = 2500) => {
  const snapshot = await untilSnapshot(what, (snapshot) => same(read(snapshot), value), ms, options);
  assert.deepEqual(read(snapshot), value, what);
};
const crossRead = async (what, read, current, options = {}, ms = 2500) => {
  let js;
  await untilSnapshot(what, async (snapshot, remaining) => {
    js = await current(remaining());
    return same(read(snapshot), js);
  }, ms, options);
  return js;
};
const profile = async () => (await model()).windows.w1.profileId;
const crossProfile = () => crossRead("selected profile", (snapshot) => snapshot.windows.find((window) => window.id === "w1")?.profileId,
  profile);
const crossAck = () => crossRead("native selection acknowledgment", (snapshot) => snapshot.windows.find((window) => window.id === "w1")?.profilePager?.ack,
  async () => (await inspect()).description.ack);
const crossOrder = () => crossRead("native profile order", (snapshot) => snapshot.profileOrder,
  async () => (await model()).profileOrder);
const crossFixture = () => crossRead("native scroll fixture selection", (snapshot) => {
  const window = snapshot.windows.find((window) => window.id === "w1");
  return { profileId: window?.profileId, activeTabId: window?.selectedTabId };
}, fixtureSelection);
let pendingSimulations = [];
let parityChecked = false;
const saveSimulation = (result) => {
  pendingSimulations.push(result);
  assert.ok(pendingSimulations.length <= 8, "deferred swipe traces fit native history");
  return result;
};
const pagerFields = ["profileId", "count", "selected", "position", "phase", "selectionSequence", "areas", "propAck"];
const pagerValues = (value) => Object.fromEntries(pagerFields.filter((key) => value?.[key] !== undefined).map((key) => [key, value[key]]));
const crossPager = async () => {
  let js;
  const snapshot = await untilSnapshot("native pager state", async (snapshot, remaining) => {
    js = await pagerState();
    assert.ok(js, "second native pager state");
    const native = snapshot.windows.find((window) => window.id === "w1")?.pager;
    return !!native && pagerFields.every((key) => js[key] === undefined || (key === "position" ? Math.abs(native[key] - js[key]) <= 0.003 : native[key] === js[key]));
  });
  const native = snapshot.windows.find((window) => window.id === "w1").pager;
  for (const [key, value] of Object.entries(pagerValues(js))) {
    if (key === "position") assert.ok(Math.abs(native.position - value) <= 0.003, "native pager position");
    else assert.deepEqual(native[key], value, `native pager ${key}`);
  }
  return js;
};
const traceValues = (result) => ({ startNs: result.startNs ?? null, where: result.where,
  events: (result.events ?? []).slice(0, 128).map((event) => ({
    ...Object.fromEntries(["phase", "time", "atMs", "lateMs", "swallowed", "monitorSwallowed", "state"].filter((key) => event[key] !== undefined).map((key) => [key, event[key]])),
    ...(event.error !== undefined ? { error: String(event.error).slice(0, 512) } : {}),
  })),
  acks: (result.acks ?? []).filter((ack) => ["begin", "emit", "hitRouting", "reject"].includes(ack.diag)).slice(0, 256).map((ack) => ({
    ...Object.fromEntries(["diag", "phase", "velocity", "window", "fallback", "reason"].filter((key) => ack[key] !== undefined).map((key) => [key, ack[key]])),
    ...Object.fromEntries(["raw", "hit"].filter((key) => Array.isArray(ack[key])).map((key) => [key, ack[key].slice(0, 16).map((entry) => ({ class: entry.class ?? null }))])),
    ...(Array.isArray(ack.targets) ? { targets: ack.targets.slice(0, 16).map((entry) => ({ miss: typeof entry.miss === "string" ? entry.miss.slice(0, 512) : null })) } : {}),
  })) });
const crossSimulation = async (result) => {
  const end = Date.now() + 9000;
  const snapshot = async (options = {}) => {
    assertOwnedAlive();
    assert.ok(end - Date.now() >= 1000, "swipe event trace cross-check deadline");
    const value = await owned.snapshot({ fields: ["root.swipeSimulation"], ...options }, { timeout: 1000 });
    assert.ok(Date.now() < end, "swipe event trace cross-check deadline");
    assert.ok(value.consistent, "consistent swipe event trace snapshot");
    return value.swipeSimulation;
  };
  const expected = traceValues(result);
  assert.match(expected.startNs, /^[0-9]{1,32}$/, "saved swipe startNs");
  const completed = (await snapshot()).completedTraces;
  assert.ok(Array.isArray(completed) && completed.length <= 8, "bounded completed swipe metadata");
  const matches = completed.filter((trace) => trace.startNs === expected.startNs);
  assert.equal(matches.length, 1, "saved swipe trace must be retained and unambiguous");
  const identity = matches[0];
  assert.ok(Number.isSafeInteger(identity.sequence) && identity.sequence > 0, "completed swipe sequence");
  assert.match(identity.completedNs, /^[0-9]{1,32}$/, "completed swipe timestamp");
  const pageCount = Math.max(1, Math.ceil(Math.max(expected.events.length, expected.acks.length) / 8));
  for (let page = 0; page < pageCount; page++) {
    const simulation = await snapshot({ swipeTracePage: page,
      swipeTraceStartNs: identity.startNs, swipeTraceSequence: identity.sequence });
    assert.equal(simulation.traceAbsent, false, "pinned swipe trace is retained");
    const matches = simulation.completedTraces.filter((trace) => trace.startNs === identity.startNs);
    assert.equal(matches.length, 1, "pinned swipe trace remains unambiguous");
    assert.deepEqual(matches[0], identity, "pinned swipe metadata is immutable");
    const trace = simulation.trace;
    assert.ok(trace, "pinned swipe trace page exists");
    assert.equal(trace.startNs, identity.startNs, "pinned swipe startNs");
    assert.equal(trace.sequence, identity.sequence, "pinned swipe sequence");
    assert.equal(trace.completedNs, identity.completedNs, "pinned swipe completion");
    assert.deepEqual(trace, {
      ...expected, sequence: identity.sequence, completedNs: identity.completedNs,
      page, pageCount, eventCount: expected.events.length, ackCount: expected.acks.length,
      events: expected.events.slice(page * 8, page * 8 + 8), acks: expected.acks.slice(page * 8, page * 8 + 8),
    }, `native swipe event trace page ${page}`);
  }
  return result;
};
async function waitProfile(expected) {
  for (let start = Date.now(); Date.now() - start < 1800;) {
    if (await profile() === expected) return;
    await sleep(25);
  }
  assert.equal(await profile(), expected, "profile should switch within 1.8s");
}
async function reset() {
  await drive("switchProfile", "w1", "default");
  await waitProfile("default");
  await sleep(250);
}
const windows = async () => (await closeDriver(owned, "chrome")).windows;
const crossWindows = async () => {
  let js;
  await crossRead("native Chrome windows", (snapshot) => snapshot.chromeWindows, async (timeout) => {
    js = await windows();
    const fields = ["window", "hasRoot", "profile", "group", "visible"];
    return js.map((window) => Object.fromEntries(fields.filter((key) => window[key] !== undefined).map((key) => [key, window[key]])));
  });
  return js;
};
async function nativeWindow() {
  const all = await windows();
  return all.find((w) => w.hasRoot && w.profile === "" && w.group) ?? all.find((w) => w.hasRoot);
}
const action = async (number, event) => (await closeDriver(owned, "event", { number, event })).value;
const gesture = (sign, wobble = false, drift = false) => [
  { phase: "began", dx: wobble ? sign : 0, dy: wobble ? 5 : 0 },
  { phase: "changed", dx: 18 * sign, dy: 1 },
  ...(drift ? [{ phase: "changed", dx: 0, dy: 50 }] : []),
  { phase: "changed", dx: 22 * sign, dy: 0 },
  { phase: "changed", dx: 22 * sign, dy: 0 },
  { phase: "ended", dx: 0, dy: 0 },
].map((step, index) => ({ ...step, atMs: index * 16, timestampMs: index * 16 }));
function flick(sign) {
  const swipe = gesture(sign);
  const end = swipe.at(-1).atMs;
  const momentum = [["momentumBegan", 20], ["momentum", 14], ["momentum", 8], ["momentum", 3], ["momentumEnded", 0]]
    .map(([phase, dx], i) => ({ phase, dx: dx * sign, dy: 0, atMs: end + 8 * (i + 1), timestampMs: end + 8 * (i + 1) }));
  return [...swipe, ...momentum].map((step) => ({ ...step, dispatch: "app" }));
}
function fixtureFidelity(steps, result) {
  const start = Number(result?.startNs) / 1e9;
  const events = (result?.events ?? []).filter((e) => !e.error);
  const decodedMs = events.map((e) => (e.time - start) * 1000);
  const intendedMs = steps.map((s) => s.timestampMs);
  const ended = (result?.acks ?? []).find((a) => a.diag === "emit" && a.phase === "ended");
  const errors = [];
  if (events.length !== steps.length) errors.push(`events ${events.length}, steps ${steps.length}`);
  intendedMs.forEach((ms, i) => {
    if (!(Math.abs((decodedMs[i] ?? NaN) - ms) <= 0.1)) errors.push(`step ${i} timestamp ${decodedMs[i]}ms, requested ${ms}ms`);
  });
  if (!ended) errors.push("no ended emit");
  else if (!(Math.abs(ended.velocity) >= 5)) errors.push(`ended velocity ${ended.velocity}`);
  return { intendedMs, decodedMs, endedVelocity: ended?.velocity ?? null,
    maxLateMs: Math.max(0, ...events.map((e) => e.lateMs ?? 0)), errors };
}
const simulate = async (steps, source) => {
  if (source) assert.equal((await owned.snapshot()).windows.find(w => w.id === "w1").chromeWindowNumber, source);
  return saveSimulation(await surfaceSwipe(steps));
};

function alternatingGestures(count, gapMs = 112) {
  return Array.from({ length: count }, (_, n) => gesture(n % 2 ? 1 : -1).map((step) => ({
    ...step, atMs: step.atMs + n * gapMs, timestampMs: step.timestampMs + n * gapMs,
  }))).flat();
}
async function nativeBatch(steps, deferredMs = 0, interrupt) {
  const start = Date.now();
  const result = await surfaceSwipe(steps, sidebarX, 400, interrupt);
  await sleep(Math.max(650, deferredMs - (Date.now() - start)));
  const { state, description } = await inspect();
  saveSimulation(result);
  return { result, state, profile: await profile(), pager: description };
}

async function crossCase() {
  for (const simulation of pendingSimulations.splice(0)) await crossSimulation(simulation);
  await crossPager();
  await crossProfile();
  await crossWindows();
  await crossAck();
  await crossOrder();
  parityChecked = true;
}
async function test(name, fn) {
  if (only && !name.toLowerCase().includes(only)) return;
  matched++;
  pendingSimulations = [];
  parityChecked = false;
  let fatal = null;
  await rep.check(name, async () => {
    const result = await fn();
    if (!parityChecked) await crossCase();
    evidence.cases.push({ name, passed: true, result });
  }, {
    async onFail(error) {
      const death = error.appDied ? error : ownedDeath();
      const failed = { name, passed: false, error: String(error), ...(error.evidence ? { evidence: error.evidence } : {}) };
      evidence.cases.push(failed);
      if (!death) failed.windows = await windows().catch((e) => ({ error: String(e) }));
      if (error.evidence) rep.log("evidence:", JSON.stringify(error.evidence));
      fatal = death ?? ownedDeath();
      if (fatal) failed.appDeath = evidence.death;
    },
  });
  if (fatal) throw Object.assign(fatal, { reported: true });
}

function readPng(path) {
  const input = readFileSync(path);
  assert.deepEqual(input.subarray(0, 8), Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]));
  let width = 0, height = 0, channels = 0;
  const chunks = [];
  for (let offset = 8; offset + 12 <= input.length;) {
    const length = input.readUInt32BE(offset);
    assert.ok(length <= input.length - offset - 12);
    const type = input.toString("ascii", offset + 4, offset + 8);
    if (type === "IHDR") {
      assert.equal(length, 13);
      width = input.readUInt32BE(offset + 8);
      height = input.readUInt32BE(offset + 12);
      channels = { 2: 3, 6: 4 }[input[offset + 17]];
      assert.equal(input[offset + 16], 8);
      assert.ok(channels);
      assert.deepEqual([...input.subarray(offset + 18, offset + 21)], [0, 0, 0]);
      assert.ok(width > 0 && height > 0 && width * height <= 16_777_216);
    } else if (type === "IDAT") chunks.push(input.subarray(offset + 8, offset + 8 + length));
    offset += 12 + length;
  }
  assert.ok(channels);
  const stride = width * channels;
  const raw = inflateSync(Buffer.concat(chunks), { maxOutputLength: (stride + 1) * height });
  assert.equal(raw.length, (stride + 1) * height);
  const pixels = Buffer.alloc(stride * height);
  for (let y = 0; y < height; y++) {
    const filter = raw[y * (stride + 1)];
    assert.ok(filter <= 4);
    for (let x = 0; x < stride; x++) {
      const a = x >= channels ? pixels[y * stride + x - channels] : 0;
      const b = y ? pixels[(y - 1) * stride + x] : 0;
      const c = x >= channels && y ? pixels[(y - 1) * stride + x - channels] : 0;
      const predictor = a + b - c;
      const pa = Math.abs(predictor - a), pb = Math.abs(predictor - b), pc = Math.abs(predictor - c);
      const predicted = [0, a, b, (a + b) >> 1, pa <= pb && pa <= pc ? a : pb <= pc ? b : c][filter];
      pixels[y * stride + x] = (raw[y * (stride + 1) + x + 1] + predicted) & 255;
    }
  }
  const rgba = Buffer.alloc(width * height * 4, 255);
  for (let pixel = 0; pixel < width * height; pixel++) {
    for (let channel = 0; channel < channels; channel++) rgba[pixel * 4 + channel] = pixels[pixel * channels + channel];
  }
  return { width, height, rgba };
}

async function pageEval(expression) {
  const page = await owned.page("/scroll-fixture", { timeout: 0 }).catch(() => null);
  assert.ok(page, "scroll fixture should have a CDP target");
  try {
    return await page.eval(expression, { timeout: 3000 });
  } finally { page.close(); }
}

let stage = "launch";
try {
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  owned = await launch(app, {
    data, port, session: fixture,
    switches: "--disable-backgrounding-occluded-windows",
    probe: true,

  });

  evidence.owner = { pid: owned.pid, port: owned.port, binary: owned.binary, started: owned.started, js: owned.js };
  appendFileSync(rep.logFile, `instance pid ${owned.pid}, DevTools port ${owned.port}, data ${data}\n`);
  const placement = await assertSidebarPosition(owned);
  if (placement) sidebarX = sidebarEdgeX(placement.bounds[2], 120);

  stage = "the cases";

  await sleep(1000);

  await test("rapid forward/reverse profile swipes", async () => {
    await reset();
    const results = [];
    const fidelity = [];
    for (let i = 0; i < 6; i++) {
      const expected = i % 2 ? "default" : "work";
      try {
        const steps = gesture(i % 2 ? 1 : -1);
        const result = await simulate(steps);
        results.push(result);
        fidelity.push(fixtureFidelity(steps, result));
        if (fidelity.at(-1).errors.length) throw new Error(`fixture fidelity: ${fidelity.at(-1).errors.join("; ")}`);
        await waitProfile(expected);
      } catch (error) {
        error.evidence = { iteration: i, expected, results, fidelity,
          profile: await profile().catch(() => null),
          pager: await pagerState().catch(() => null) };
        throw error;
      }
    }
    return { results, fidelity };
  });
  await test("small vertical start wobble keeps horizontal intent", async () => {
    await reset();
    const result = await simulate(gesture(-1, true));
    await waitProfile("work");
    return result;
  });
  await test("vertical drift after horizontal lock keeps profile swipe", async () => {
    await reset();
    const result = await simulate(gesture(-1, false, true));
    await waitProfile("work");
    return result;
  });
  await test("vertical sidebar scrolling stays native", async () => {
    await reset();
    const result = await simulate([{ phase: "began", dy: 5 }, { phase: "changed", dy: 16 },
      { phase: "changed", dy: 20 }, { phase: "ended" }]);
    assert.equal(await profile(), "default");
    assert.ok(result.events.every((e) => !e.swallowed), "vertical events must reach the scroll view");
    return result;
  });
  await test("cancelled swipe and momentum do not switch profiles", async () => {
    await reset();
    const steps = gesture(-1);
    steps[steps.length - 1].phase = "cancelled";
    steps.push({ phase: "momentumBegan", dx: -25 }, { phase: "momentum", dx: -30 }, { phase: "momentumEnded" });
    const result = await simulate(steps);
    await sleep(350);
    assert.equal(await profile(), "default");
    const next = await simulate(gesture(-1));
    await waitProfile("work");
    return { result, next };
  });
  await test("a new native drag interrupts the current settle synchronously", async () => {
    await reset();
    const result = await nativeBatch(alternatingGestures(2));
    assert.equal(result.profile, "default");
    assert.equal(result.state.selected, 0);
    assert.equal(result.state.phase, "idle");
    assert.ok(result.pager.ack >= result.state.selectionSequence, "latest selection must be acknowledged");
    return result;
  });
  await test("twelve native reversals keep the latest profile and stable coordinates", async () => {
    await reset();
    const result = await nativeBatch(alternatingGestures(12));
    assert.equal(result.profile, "default");
    assert.equal(result.state.selected, 0);
    assert.ok(Math.abs(result.state.position) < 0.003);
    assert.equal(result.state.phase, "idle");
    return result;
  });
  await test("queued selection events cannot rewind a native reversal before the driver reads the result", async () => {
    await reset();
    const result = await nativeBatch(alternatingGestures(3), 700);
    assert.equal(result.profile, "work");
    assert.equal(result.state.selected, 1);
    assert.equal(result.state.phase, "idle");
    assert.ok(result.pager.ack >= result.state.selectionSequence, "latest selection must be acknowledged");
    return result;
  });
  await test("rapid profile shortcuts count every queued press", async () => {
    await reset();
    await inspect("threeShortcuts");
    await waitProfile("work");
    await sleep(450);
    const result = await pagerState();
    assert.equal(result.profileId, "work");
    assert.equal(result.selected, 1);
    assert.equal(result.phase, "idle");
    return result;
  });
  await test("external profile selection interrupts a native drag without a late rewind", async () => {
    await reset();
    const steps=gesture(-1).map((s)=>({...s, atMs:s.atMs*3, timestampMs:s.timestampMs*3}));
    const result = await nativeBatch(steps, 0, "switch");

    assert.equal(result.profile,"default");
    assert.equal(result.state.profileId,"default");
    assert.equal(result.state.phase,"idle");
    return result;
  });
  await test("latest profile dot cancels an in-flight native selection", async () => {
    await reset();
    await simulate(gesture(-1));
    await inspect("default");
    await inspect("work");
    await waitProfile("work");
    await sleep(650);
    const result = await pagerState();
    assert.equal(result.selected, 1);
    assert.equal(result.phase, "idle");
    assert.ok(Math.abs(result.position - 1) < 0.003);
    return result;
  });
  await test("new gesture recovers after a missing end", async () => {
    await reset();
    const incomplete = await simulate(gesture(-1).slice(0, -1));
    const next = await simulate(gesture(-1));
    await waitProfile("work");
    return { incomplete, next };
  });
  for (const surface of ["sidebar", "strip"]) {
    await test(`a ${surface} swipe's momentum stays with it, so a third swipe at the same point switches`, async () => {
      await reset();
      if (surface === "strip") await drive("updateSettings", { tabLayout: "top" });
      try {
        await untilSnapshot("native swipe target", s => s.windows.some(w => w.id === "w1" && w.pager?.areas > 0));
        await sleep(250);
        const results = [];
        for (const [sign, expected] of [[-1, "work"], [1, "default"], [-1, "work"]]) {
          const result = await surfaceSwipe(flick(sign), ...(surface === "strip" ? [700, 22] : [sidebarX, 400]));
          saveSimulation(result);
          results.push(result);
          const leaked = (result.events ?? []).filter((e) => e.phase.startsWith("momentum") && e.monitorSwallowed !== true);
          try {
            assert.ok(result.events?.length, "the flick should be delivered");
            assert.equal(leaked.length, 0, "a profile swipe's momentum must not reach AppKit's scroll views");
            await waitProfile(expected);
          } catch (error) {
            error.evidence = { swipe: results.length, results };
            throw error;
          }
        }
        await crossCase();
        return results.map((r) => r.events.map((e) => [e.phase, e.monitorSwallowed]));
      } finally {
        if (surface === "strip") await drive("updateSettings", { tabLayout: "sidebar" });
        for (let start = Date.now(); Date.now() - start < 3000 && !(await inspect()).sidebar;) await sleep(50);
      }
    });
  }

  if (stale) {
    await test("stale ordinary window cannot redirect into an overlapping logical window", async () => {
      await reset();
      const source = (await nativeWindow()).window;
      const first = await simulate(gesture(-1), source);
      await waitProfile("work");
      const otherId = await drive("createWindow", { profileId: "default", frame: [80, 80, 1280, 800] });
      try {
        await sleep(500);
        const all = await windows();
        assert.equal(all.find((w) => w.window === source)?.profile, "work", "the source window should show the swiped-to profile");
        const other = all.find((w) => w.hasRoot && w.window !== source);
        assert.ok(other, "second logical window should exist");
        assert.equal(other.profile, "", "the second logical window should show the default profile");
        assert.equal(await action(other.window, "ns:front"), "visible=1", "overlapping logical window should be ordered front");
        const reverse = await simulate(gesture(1), source);
        assert.equal(reverse.acks.find((a) => a.diag === "begin")?.window, source, "recognition should run in the source window");
        await waitProfile("default");
        assert.equal((await model()).windows[otherId].profileId, "default");
        await crossRead("other logical window profile", (snapshot) => snapshot.windows.find((window) => window.id === otherId)?.profileId,
          async () => (await model()).windows[otherId].profileId);
        await crossCase();
        return { source, first, reverse, other: other.window };
      } finally {
        await drive("closeWindow", otherId);
      }
    });
    await test("visible full-screen host accepts an immediate reverse through its moved root", async () => {
      await reset();
      const source = (await nativeWindow()).window;
      await action(source, "fakeFullScreen:1");
      try {
        const first = await simulate(gesture(-1), source);
        await waitProfile("work");
        const during = (await windows()).find((w) => w.window === source);
        assert.equal(during.visible, true, "old full-screen host must remain visible for this regression");
        const reverse = await simulate(gesture(1), source);
        await waitProfile("default");
        await crossCase();
        return { source, during, first, reverse };
      } finally {
        await action(source, "fakeFullScreen:0");
      }
    });
  }
  await test("web page horizontal and vertical scrolling retain renderer ownership", async () => {
    await reset();
    const url = `http://127.0.0.1:${server.address().port}/scroll-fixture`;
    await drive("activate", "t1");
    await drive("navigate", "t1", url);
    const fixtureState = await fixtureSelection();

    try {
      assert.equal(fixtureState.profileId, "default", "the fixture's profile must be active");
      assert.equal(fixtureState.activeTabId, "t1", "the fixture tab must own the visible pane");
    } catch (error) { error.evidence = { fixtureState }; throw error; }
    let loaded = false;
    for (let i = 0; i < 30 && !loaded; i++) {
      try { loaded = await pageEval('document.readyState === "complete"'); } catch { assertOwnedAlive(); }
      if (!loaded) await sleep(100);
    }
    assert.ok(loaded, "local scroll fixture must load");
    await pageEval("window.scrollTo(400,400); true");
    await sleep(100);
    const before = await pageEval("({x:scrollX,y:scrollY,url:location.href})");
    const webState = { window: (await model()).windows.w1, pager: await pagerState(), pane: (await registrations(owned)).some(p => p.tabId === "t1" && p.ready) };

    if (!webState.pane) {
      const error = new Error("loaded web fixture has no visible t1 swipe pane");
      error.evidence = { fixtureState, webState, windows: await windows(), before };
      throw error;
    }
    const horizontal = await surfaceSwipe(gesture(-1), 700, 400);
    await sleep(250);
    const afterHorizontal = await pageEval("({x:scrollX,y:scrollY,url:location.href})");
    assert.ok(afterHorizontal.x > before.x, "horizontal page scroll must still move web content");
    assert.equal(afterHorizontal.url, before.url, "horizontal scrolling must not navigate history");
    const vertical = await surfaceSwipe([{phase:"began"},{phase:"changed",dy:-18},{phase:"changed",dy:-24},{phase:"ended"}], 700, 400);
    await sleep(250);
    const afterVertical = await pageEval("({x:scrollX,y:scrollY,url:location.href})");
    assert.ok(afterVertical.y > afterHorizontal.y, "vertical page scroll must still move web content");
    assert.equal(await profile(), "default");
    saveSimulation(horizontal);
    saveSimulation(vertical);
    await crossFixture();
    return { before, afterHorizontal, afterVertical, horizontal, vertical };
  });
  const routing = (result) => result.acks.find((a) => a.diag === "hitRouting");
  const flagged = (steps, flags) => steps.map((s) => ({ ...s, ...flags }));
  await test("a renderer hit outside its own frame falls back to the sidebar pager", async () => {
    await reset();
    assert.ok(await pageEval("!!document.body"), "the web fixture renderer must exist");
    const legacy = await simulate(flagged(gesture(-1), { wrongRendererHit: true, legacyHitRouting: true }));
    await sleep(600);
    const legacyProfile = await profile();
    const legacyBegin = legacy.acks.find((a) => a.diag === "begin");
    evidence.baselineRendererHit = { profile: legacyProfile, raw: routing(legacy)?.raw?.[0]?.class,
      misses: legacyBegin?.targets?.map((t) => t.miss), reject: legacy.acks.find((a) => a.diag === "reject")?.reason };
    assert.equal(routing(legacy)?.raw?.[0]?.class, "RenderWidgetHostViewCocoa", "injection should hit the real renderer");
    assert.equal(legacyProfile, "default", "legacy hit routing should reject the misrouted renderer hit");
    const fixed = await simulate(flagged(gesture(-1), { wrongRendererHit: true }));
    await waitProfile("work");
    assert.equal(routing(fixed)?.fallback, true, "the pager should take the gesture through the fallback");
    const begin = fixed.acks.find((a) => a.diag === "begin");
    assert.ok(begin.hit.every((h) => h.class !== "RenderWidgetHostViewCocoa"), "the effective hit must not be the renderer");
    return { legacy, fixed };
  });
  await test("a real web hit inside the renderer keeps page ownership", async () => {
    await reset();
    const source = (await nativeWindow()).window;
    const result = await surfaceSwipe(gesture(-1), 700, 400);
    await sleep(600);
    saveSimulation(result);
    assert.equal(routing(result)?.raw?.[0]?.class, "RenderWidgetHostViewCocoa", "the point should hit the page renderer");
    assert.equal(routing(result)?.fallback, false, "a hit inside the renderer must not fall back");
    assert.equal(await profile(), "default", "a web-page swipe must not switch profiles");
    return result;
  });
  await test("a native sidebar hit does not use the renderer fallback", async () => {
    await reset();
    const result = await simulate(gesture(-1));
    await waitProfile("work");
    assert.notEqual(routing(result)?.raw?.[0]?.class, "RenderWidgetHostViewCocoa");
    assert.equal(routing(result)?.fallback, false, "an ordinary sidebar hit should match directly");
    return result;
  });
  await test("a tracked swipe right after a discrete swipe goes back too", async () => {
    await reset();
    const base = `http://127.0.0.1:${server.address().port}/history`;
    const url = async () => (await model()).tabs.t1.url;
    const crossUrl = () => crossRead("native fixture navigation", (snapshot) => snapshot.tabs.find((tab) => tab.id === "t1")?.url,
      url);
    async function waitUrl(expected, ms) {
      for (let start = Date.now(); Date.now() - start < ms && (await url()) !== expected;) await sleep(50);
      return url();
    }
    await drive("activate", "t1");
    for (const n of [1, 2, 3]) {
      await drive("navigate", "t1", base + n);
      assert.equal(await waitUrl(base + n, 5000), base + n);
      await crossValue("native fixture navigation", (snapshot) => snapshot.tabs.find((tab) => tab.id === "t1")?.url, base + n);
      await crossUrl();
    }
    await sleep(500);
    const steps = [{ phase: "swipe", dx: 3, atMs: 0 }, { phase: "began", dx: 0, dy: 0, atMs: 50, timestampMs: 50 }];
    for (let at = 66; at <= 258; at += 16) steps.push({ phase: "changed", dx: 10, dy: 0, atMs: at, timestampMs: at });
    steps.push({ phase: "ended", dx: 0, dy: 0, atMs: 274, timestampMs: 274 });
    const result = await surfaceSwipe(steps, 700, 400);
    assert.equal(await waitUrl(base + 1, 3000), base + 1, "both swipes should go back");
    saveSimulation(result);
    await crossValue("native back-navigation URL", (snapshot) => snapshot.tabs.find((tab) => tab.id === "t1")?.url, base + 1);
    await crossUrl();
    return { events: result.events?.map((e) => [e.phase, e.swallowed ?? e.state]) };
  });
  await test("reordering profiles preserves a native selection before the driver reads the result", async () => {
    await reset();
    try {
      const result = await nativeBatch(gesture(-1), 200, "reorder");
      result.order = (await model()).profileOrder;

      assert.equal(result.profile, "work");
      assert.equal(result.state.profileId, "work");
      assert.equal(result.state.selected, 0);
      assert.ok(Math.abs(result.state.position) < 0.003);
      await crossCase();
      return result;
    } finally {
      await drive("reorderProfiles", ["default", "work"]);
    }
  });
  await test("removing the other profile keeps the remaining sidebar at its origin", async () => {
    await drive("switchProfile", "w1", "work");
    await waitProfile("work");
    await sleep(350);
    await drive("deleteProfile", "default");
    await sleep(350);
    const result = await pagerState();
    assert.equal(await profile(), "work");
    assert.equal(result.count, 1);
    assert.equal(result.selected, 0);
    assert.ok(Math.abs(result.position) < 0.003);
    assert.equal(result.phase, "idle");
    assert.ok(result.areas >= 1);
    return result;
  });
  await rep.check("hidden profile gestures perform no haptics", async () => {
    const snapshot = await owned.snapshot({ fields: ["root.haptics"] }, { timeout: 2500 });
    assert.equal(snapshot.consistent, true);
    evidence.haptics = snapshot.haptics;
    assert.equal(snapshot.haptics.performed, 0);
    return snapshot.haptics;
  });
  stage = "the snapshot";
  const captureEnd = Date.now() + 2500;
  const captureRemaining = () => {
    const remaining = captureEnd - Date.now();
    assert.ok(remaining > 0, "window capture cross-check deadline");
    return remaining;
  };
  const captureBudget = () => {
    const timeout = captureRemaining();
    assert.ok(timeout >= 1000, "window capture minimum request budget");
    return timeout;
  };
  let nativeImage, jsImage;
  do {
    assertOwnedAlive();
    if (evidence.nativeSnapshot) rmSync(join(data, evidence.nativeSnapshot.artifact), { force: true });
    const nativeCapture = await owned.probe("view.capture", { windowId: "w1" }, { timeout: captureBudget() });
    assert.equal(nativeCapture.consistent, true);
    assert.ok(nativeCapture.width > 0 && nativeCapture.height > 0 && nativeCapture.scale > 0);
    evidence.nativeSnapshot = nativeCapture;
    assert.match(nativeCapture.artifact, /^\.solara-probe-window-[0-9a-f-]{36}\.png$/);
    const path = join(data, "profile-swipe.png");
    rmSync(path, { force: true });
    const second = await owned.probe("view.capture", { windowId: "w1" }, { timeout: captureBudget() });
      copyFileSync(join(data, second.artifact), path);
    evidence.snapshot = { path, saved: !!second.artifact };
    assert.equal(evidence.snapshot.saved, true, "second native window capture saved");
    nativeImage = readPng(join(data, nativeCapture.artifact));
    jsImage = readPng(evidence.snapshot.path);
    assert.equal(nativeImage.width, nativeCapture.width);
    assert.equal(nativeImage.height, nativeCapture.height);
    if (same(nativeImage, jsImage) || Date.now() >= captureEnd) break;
    await sleep(Math.min(25, captureRemaining()));
  } while (Date.now() < captureEnd);
  assert.ok(Date.now() < captureEnd, "window capture cross-check deadline");
  assert.deepEqual(nativeImage, jsImage, "native and second native window capture dimensions and RGBA pixels");
} catch (error) {
  evidence.error = String(error);
  if (!error.reported) rep.record(`stopped at ${stage}`, { error });
} finally {
  if (only && !matched && !evidence.error) {
    evidence.error = `--only=${only} matched no test`;
    rep.record(`--only=${only}`, { error: "matched no test" });
  }
  if (owned) {
    try { evidence.cleanup = await owned.quit(); } catch (error) { evidence.cleanup = { error: String(error) }; }
  }
  writeFileSync(join(scratch, "profile-swipe-results.json"), JSON.stringify(evidence, null, 2));
  server.close();
  const failed = evidence.error || evidence.cases.some((c) => !c.passed) || rep.failed.length > 0;
  if (!keep && !failed) {
    rmSync(data, { recursive: true, force: true });
    rmSync(join(scratch, "profile-swipe-results.json"), { force: true });
  } else appendFileSync(rep.logFile, `evidence: ${join(scratch, "profile-swipe-results.json")}\n`);
  process.exitCode = rep.summary() && !failed ? 0 : 1;
}
