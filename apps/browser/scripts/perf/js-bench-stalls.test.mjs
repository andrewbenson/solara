import assert from 'node:assert/strict';
import { evalWithArgs } from "../../../../scripts/lib/evalArgs.mjs";
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import test from 'node:test';
import vm from 'node:vm';
import { measureStalls } from './stall-watchdog.mjs';

const source = readFileSync(new URL('./js-bench.mjs', import.meta.url), 'utf8');
const runSource = source.slice(source.indexOf('async function run() {'), source.indexOf('\nconst HOST ='));

test("bench settlement reads readiness only for the legacy history replica", () => {
  const text = readFileSync(new URL("./bench-app.js", import.meta.url), "utf8");
  const predicate = text.slice(text.indexOf("const historyLoaded"), text.indexOf("async function settled"));
  const profileOrder = ["default", "work", "incognito:private"];
  const ready = (state) => vm.runInNewContext(`${predicate}\nhistoryLoaded()`, { S: () => ({ profileOrder, ...state }) });

  assert.equal(ready({}), true);
  assert.equal(ready({ historyReady: { default: true } }), false);
  assert.equal(ready({ historyReady: { default: true, work: true } }), true);
});

test("synthetic persistence serializes seeded history without a workspace history cache", async () => {
  const text = readFileSync(new URL("./bench-app.js", import.meta.url), "utf8");
  const persistence = text.slice(text.indexOf("  async persistence()"), text.indexOf("\n};", text.indexOf("  async persistence()")));
  const fixture = { version: 2, history: { default: [{ url: "https://example.test" }] } };
  const result = await vm.runInNewContext(`({${persistence}}).persistence()`, {
    S: () => ({ tabs: {}, windows: {}, groups: {}, bookmarks: { nodes: {} } }),
    P: { now: () => 0 },
    ac: { shell: { readDocument(name) {
      assert.equal(name, "bench-persistence-history.json");
      return JSON.stringify(fixture);
    } } },
  });

  assert.equal(result.counts.history, 1);
  assert.equal(result.history.bytes, JSON.stringify(fixture).length);
});

test('JS benchmark launches an archived bundle without Metro', async () => {
  let args;
  const start = source.indexOf('export async function launch(');
  const end = source.indexOf('\nconst UBO_ID', start);
  const context = vm.createContext({
    join, existsSync: () => true, binaryOf: () => '/bench/Solara.app/Contents/MacOS/Solara', realpathSync: (path) => path,
    writeSwitches() {}, pidsOf: () => args ? [42] : [],
    process: { env: { METRO_PORT: '8189' } },
    uiGateLaunching: async () => {}, uiGateWatch() {},
    execFileSync: (_command, argv) => { args = argv; }, sleep: async () => {},
  });
  await vm.runInContext(`${source.slice(start, end).replaceAll('export ', '')}\nlaunch('/bench/Solara.app', '/scratch/data', 9222)`, context);
  assert.ok(args.includes('SOLARA_REACT_NATIVE=1'));
  assert.ok(!args.some(arg => arg.startsWith('SOLARA_JS_LOCATION=')));
});

test('JS startup and launch retain complete stalls when a checkpoint spans more than three seconds', async () => {
  let report;
  let probeMarker;
  let injected;
  let quitCount = 0;
  let checkpoint = 0;
  const snapshots = [
    { count: 1, totalMs: 20 }, { count: 2, totalMs: 3700 },
    { count: 2, totalMs: 3700 }, { count: 3, totalMs: 3720 },
    { count: 3, totalMs: 3720 }, { count: 4, totalMs: 3740 },
  ];
  const context = vm.createContext({
    flags: { app: '/candidate/Solara.app', bundle: '/candidate/main.jsbundle', label: 'candidate', runs: '1', scenarios: 'startup,launch,idle' },
    defaultOut: '/scratch', dirname, join, ALL: [], BENCH_REVISION: 8,
    rmSync() {}, mkdirSync() {}, execFileSync: () => '0.3.3', cpSync() {},
    resignForBench: (_app, _clone, options) => assert.ok(options.extra.includes('com.apple.security.cs.allow-dyld-environment-variables')),
    stallLibrary: () => '/scratch/tools/main-thread-stalls.dylib',
    startServer: async () => ({ close() {} }),
    readFileSync: path => path.endsWith('.jsbundle') ? Buffer.from('archive') : 'return 1;', here: '/scripts', writeSeed() {}, smallSession() {},
    writeFileSync: (path, text, options) => {
      if (path.endsWith('/.solara-probe-scratch')) probeMarker = { path, text, options };
      else report = JSON.parse(text);
    },
    launch: async (_app, data, _port, env) => {
      assert.deepEqual({ ...probeMarker?.options }, { flag: 'wx', mode: 0o600 });
      assert.equal(probeMarker?.path, join(data, '.solara-probe-scratch'));
      assert.equal(probeMarker?.text, '');
      injected = env;
      return { pid: 42, launchedAt: 50 };
    },
    evalWithArgs,
    evaluate: async (_data, _pid, body) => body.includes('acBench.run') ? vm.runInNewContext(`(() => { ${body} })()`, {
      acBench: { run: (scenario, config) => {
        assert.equal(scenario, config.scenario);
        return { stats: { commits: 2 } };
      } },
    }) : 3,
    screenLocked: () => false, alive: () => true,
    stallCheckpoint: async (_data, _pid, { timeoutMs = 3000 }) => {
      const snapshot = { schema: 1, ready: true, ioError: false, session: 'one', pid: 42, dropped: 0, startedMs: 60, updatedMs: 100 + checkpoint, completedThroughMs: 100 + checkpoint, ...snapshots[checkpoint++] };
      if ((checkpoint === 2 || checkpoint === 4) && timeoutMs < 3634) throw Error('watchdog checkpoint missing');
      if (checkpoint > 4) assert.equal(timeoutMs, 3000);
      return snapshot;
    },
    measureStalls, blockerState: async () => null,
    quit: async () => { quitCount++; },
    statSync: () => ({ size: 1 }), existsSync: () => false,
    runRevision: () => 3, summarize: () => ({}), printSummary() {},
    process: { stderr: { write() {} } }, console: { log() {} }, Date, JSON,
  });
  await vm.runInContext(`${runSource}\nrun()`, context);
  assert.equal(injected.DYLD_INSERT_LIBRARIES, '/scratch/tools/main-thread-stalls.dylib');
  assert.equal(report.results[0].startup.stats.commits, 2);
  assert.equal(report.results[0].stalls.startup.count, 2);
  assert.equal(report.results[0].stalls.startup.fromMs, 60);
  assert.equal(report.results[0].stalls.startup.status, 'ok');
  assert.equal(report.results[0].stalls.startup.totalMs, 3700);
  assert.equal(report.results[0].stalls.launch.status, 'ok');
  assert.equal(report.results[0].stalls.launch.count, 3);
  assert.equal(report.results[0].stalls.launch.fromMs, 60);
  assert.equal(report.results[0].stalls.idle.count, 1);
  assert.equal(report.results[0].stalls.idle.totalMs, 20);
  assert.equal(report.stallRevision, 1);
  assert.equal(quitCount, 1);
});

function storeUpdate(bridgeDelay, nativeProbe, applyReport = true) {
  const text = readFileSync(new URL("./bench-app.js", import.meta.url), "utf8");
  const check = text.slice(text.indexOf("  async storeUpdate("), text.indexOf("  async idleLate("));
  let clock = 0;
  let readCount = 0;
  let reportCount = 0;
  const state = {
    windows: { w: { tabIds: ["a", "b"], profileId: "p" } },
    tabs: { a: { url: "http://127.0.0.1/a", profileId: "p" }, b: { url: "http://127.0.0.1/b", profileId: "p" } },
    live: { a: { isLoading: false }, b: { isLoading: false } },
  };
  const adapter = {
    devBenchTabProbe(_window, tab) {
      clock += bridgeDelay;
      if (!tab) return JSON.stringify({ windowId: "w", active: "a", tabs: ["a", "b"] });
      readCount++;
      return JSON.stringify({ ...state.tabs[tab], live: state.live[tab] });
    },
  };
  const scope = {
    expo: { modules: { SolaraStoreAdapter: nativeProbe ? adapter : {} } },
    ac: { nativePages: {
      ownsLive: () => true,
      facts: () => ({ ready: true, generation: "1" }),
      report(id, update) { clock += 6; reportCount++; if (applyReport) state.live[id].isLoading = update.isLoading; return {}; },
    } },
    S: () => state, windowId: () => "w", activeId: () => "a", P: { reset() {}, read: () => ({ readCount, reportCount }) },
    until: async (condition) => condition(), sleep: async () => {}, quiet: async () => {},
    timed(fn) { const start = clock; fn(); return clock - start; },
  };
  return vm.runInNewContext('({' + check + '}).storeUpdate({count: 4})', scope);
}
test("storeUpdate times the report without charging native fixture reads", async () => {
  const control = await storeUpdate(0, false);
  const probed = await storeUpdate(0.4, true);
  assert.deepEqual(Array.from(control.steps), [6, 6, 6, 6]);
  assert.ok(probed.steps.every((step) => Math.abs(step - 6) < 0.001), JSON.stringify(probed.steps));
  assert.equal(probed.stats.reportCount, control.stats.reportCount);
  assert.equal(probed.stats.readCount, 13);
  await assert.rejects(storeUpdate(0.4, true, false), /loading report for b was not applied/);
});
