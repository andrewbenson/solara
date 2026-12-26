import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';

const installer = readFileSync(new URL('./ubo.sh', import.meta.url), 'utf8');
const version = installer.match(/UBO_VERSION="([^"]+)"/)[1];
const zip = process.argv[2] ?? fileURLToPath(new URL(`../vendor/ubo/uBlock0_${version}.chromium.zip`, import.meta.url));
assert.equal(createHash('sha256').update(readFileSync(zip)).digest('hex'), installer.match(/UBO_SHA256="([^"]+)"/)[1]);
const dir = mkdtempSync(join(tmpdir(), 'ubo-launch-'));
const ext = join(dir, 'uBlock0.chromium');
const source = name => readFileSync(join(ext, 'js', name + '.js'), 'utf8');
let start, storage, assets, messaging, delay;
try {
  execFileSync('unzip', ['-q', zip, '-d', dir]);
  const original = source('storage');
  execFileSync('python3', ['-I', '-', ext, 'fixture', installer.match(/UBO_PATCH="(\d+)"/)[1]], {
    input: installer.match(/<<'PY'\n([\s\S]*?)\nPY/)[1],
  });
  const compiler = readFileSync(new URL('./ubo-compile.mjs', import.meta.url), 'utf8');
  const setup = section(compiler, 'const root =', 'const payload =')
    .replace('off() {}, on() {}', 'off() {}, on() {}, offon() {}');
  const run = spawnSync(process.execPath, ['--input-type=module', '-', ext], {
    encoding: 'utf8', timeout: 30000,
    input: `import { existsSync, readFileSync } from 'node:fs';
      import { pathToFileURL } from 'node:url';
      import { resolve } from 'node:path';
      import { createHash } from 'node:crypto';
      import { serialize as measure } from 'node:v8';
      ${setup}
      vAPI.alarms = { clear() {}, create() {} };
      u.loadRedirectResources = async () => true;
      u.staticNetFilteringEngine = net;
      u.availableFilterLists = lists;
      u.selectedFilterLists = Object.keys(lists);
      u.readyToFilter = true;
      let data;
      io.toCache = async (k, v) => data = v;
      io.fromCache = async () => structuredClone(data);
      io.remove = () => {};
      const load = () => u.selfieManager.load(Promise.resolve(async () => undefined));
      await u.selfieManager.create();
      const bytes = measure(data).length;
      const valid = await load();
      const count = net.getFilterCount();
      u.selectedFilterLists.pop();
      const mismatch = await load();
      u.selectedFilterLists = Object.keys(lists);
      data.extended.html.VERSION++;
      const rejected = await load();
      vAPI.storage.set = async () => {};
      u.getAvailableLists = async () => ({ test: {} });
      u.getCompiledFilterList = async assetKey => ({
        assetKey, content: u.compileFilters('||fallback.example^', { assetKey }),
      });
      await u.loadFilterLists();
      const fallback = u.staticNetFilteringEngine.getFilterCount();
      u.staticNetFilteringEngine = net;
      data.extended.html.VERSION--;
      u.selfieIsInvalid = false;
      delete data.extended.cosmetic.lowlyGeneric;
      const missing = await load();
      let reset = true;
      try { extended.reset(); } catch { reset = false; }
      console.log(JSON.stringify({ bytes, valid, count, mismatch, rejected, fallback, missing, reset }));
      process.exit(0);`,
  });
  assert.equal(run.status, 0, run.stderr);
  const results = JSON.parse(run.stdout.trim().split('\n').at(-1));
  test('real default engines round trip and reject mismatched or incomplete records safely', () => {
    console.log(results);
    assert.deepEqual(results, { bytes: results.bytes, valid: true, count: 143457, mismatch: false, rejected: false, fallback: 1, missing: false, reset: true });
  });
  const launches = [];
  for (const phase of ['build', 'offline', 'dead', 'recover', 'restored']) {
    const run = spawnSync(process.execPath, ['--input-type=module', '-', ext, phase], {
      encoding: 'utf8', timeout: 20000,
      input: `import assert from 'node:assert/strict';
        import { existsSync, readFileSync, writeFileSync } from 'node:fs';
        import { pathToFileURL } from 'node:url';
        import { resolve } from 'node:path';
        import { createHash } from 'node:crypto';
        const timers = new Set();
        ${setup.split('const net =')[0].replace("await moduleAt('storage');", `
          vAPI.defer.create = fn => ({
            off() { timers.delete(fn); }, on() { timers.add(fn); }, offon() { timers.add(fn); }, ongoing() { return timers.has(fn); },
          });
          await moduleAt('storage');`)}
        const phase = process.argv[3];
        const file = new URL('disk', root);
        const url = 'https://lists.example/import';
        const disk = phase === 'build' ? {
          assetSourceRegistry: { disabled: { content: 'filters', contentURL: ['https://lists.example/off'], hasRemoteURL: true } },
          selectedFilterLists: [u.userFiltersPath, url],
          [u.userFiltersPath]: '||custom.example^',
        } : deserialize(readFileSync(file, 'utf8'));
        const { default: cache } = await moduleAt('cachestorage');
        cache.get = vAPI.storage.get = async key => ({ [key]: structuredClone(disk[key]) });
        cache.set = vAPI.storage.set = async bin => Object.assign(disk, structuredClone(bin));
        cache.remove = async keys => [keys].flat().forEach(key => delete disk[key]);
        vAPI.alarms = { clear() {}, create() {} };
        vAPI.localStorage = { removeItem() {}, getItem() {}, setItem() {} };
        u.userSettings.importedLists = [url];
        u.userSettings.autoUpdate = phase === 'recover' || phase === 'dead';
        u.loadRedirectResources = async () => true;
        u.badLists.set('unused', false);
        await u.loadSelectedFilterLists();
        u.staticNetFilteringEngine = new StaticNetFilteringEngine();
        await u.staticNetFilteringEngine.init();
        const requests = [];
        io.fetchFilterList = async key => {
          requests.push(key);
          return phase === 'recover' ? { content: '||returned.example^' } : { content: '', error: 'ENOTFOUND', statusCode: 0 };
        };
        if (phase === 'build') {
          await u.loadFilterLists();
          assert.deepEqual(requests, [url]);
        } else {
          assert.equal(await u.selfieManager.load(Promise.resolve(async () => undefined)), true, phase);
          assert.deepEqual(requests, []);
        }
        const { FilteringContext } = await moduleAt('filtering-context');
        const match = host => {
          const context = new FilteringContext();
          context.setURL('https://' + host + '/');
          context.setType('script');
          context.setDocOriginFromURL('https://page.example/');
          return u.staticNetFilteringEngine.matchRequest(context);
        };
        assert.equal(match('custom.example'), 1);
        assert.equal(match('returned.example'), phase === 'restored' ? 1 : 0);
        assert.equal(u.availableFilterLists.disabled.off, true);
        assert.equal(u.availableFilterLists[url].off, false);
        assert.equal(u.availableFilterLists[u.userFiltersPath].entryCount, 1);
        assert.equal(u.staticNetFilteringEngine.getFilterCount(), phase === 'restored' ? 2 : 1);
        u.readyToFilter = true;
        if (u.userSettings.autoUpdate) {
          io.addObserver(u.assetObserver.bind(u));
          io.updateStart({ auto: true, fetchDelay: 1000 });
          await new Promise(resolve => setImmediate(resolve));
          assert.deepEqual(requests, [url]);
          await [...timers].find(fn => fn.name === 'updateNext')();
          await u.loadFilterLists.pendingPromise;
          assert.equal(u.staticNetFilteringEngine.getFilterCount(), phase === 'recover' ? 2 : 1);
          assert.equal(match('returned.example'), phase === 'recover' ? 1 : 0);
          assert.equal(u.availableFilterLists[url].entryCount, phase === 'recover' ? 1 : 0);
        }
        if (phase === 'build' || phase === 'recover') await u.selfieManager.create();
        for (const fn of timers) if (fn.name === 'save') await fn();
        assert.ok(disk['cache/selfie/staticSnapshot'], phase);
        writeFileSync(file, serialize(disk));
        process.exit(0);`,
    });
    launches.push({ phase, run });
    if (run.status !== 0) break;
  }
  test('a dead import survives restart and the automatic updater installs its returning rule', () => {
    for (const { phase, run } of launches) {
      assert.equal(run.status, 0, phase + ' ' + run.stderr);
    }
  });
  messaging = source('messaging');
  start = source('start');
  storage = source('storage');
  assets = source('assets');
  delay = Number(source('background').match(/autoUpdateDelayAfterLaunch: (\d+)/)[1]);
  const drift = [];
  for (const target of ["io.toCache('selfie/staticMain'", 'loadMain(),']) {
    execFileSync('unzip', ['-oq', zip, '-d', dir]);
    writeFileSync(join(ext, 'js/storage.js'), original.replace(target, 'changed(); ' + target));
    const run = spawnSync('python3', ['-I', '-', ext, 'fixture', '26'], {
      input: installer.match(/<<'PY'\n([\s\S]*?)\nPY/)[1], encoding: 'utf8',
    });
    drift.push(run);
  }
  test('installer rejects changes inside replaced sections', () => {
    for (const run of drift) {
      assert.notEqual(run.status, 0);
      assert.match(run.stderr, /storage.js/);
    }
  });
} finally {
  rmSync(dir, { recursive: true, force: true });
}

function section(source, first, last) {
  const a = source.indexOf(first);
  const b = source.indexOf(last, a + first.length);
  assert.ok(a >= 0 && b > a, first);
  return source.slice(a, b);
}

const scheduler = section(storage, 'let next = 0;', '\n}');
const startup = section(start, 'io.addObserver(', '\n})();');
const ages = section(assets, 'assets.getUpdateAges =', '\n/*****');
async function launch({ now = 1e9, saved = new Map(), cached = true, queued = false, autoUpdate = true, age = 3 } = {}) {
  const calls = [];
  let timer;
  const io = {
    addObserver() {}, updateStart: details => calls.push(details),
    metadata: async () => ({ list: { hasRemoteURL: true, content: 'filters', cached, writeTime: cached ? now - age * 10000 : 0 } }),
  };
  const u = {
    userSettings: { autoUpdate }, hiddenSettings: { autoUpdateDelayAfterLaunch: delay },
    availableFilterLists: { list: { cached } }, selectedFilterLists: ['list'],
    alarmQueue: queued ? ['assetUpdater'] : [], assetObserver() {},
  };
  const api = {
    alarms: { clear() {}, create() {} },
    localStorage: { getItem: key => saved.get(key), setItem: (key, value) => saved.set(key, value), removeItem: key => saved.delete(key) },
    defer: { create: run => ({ off() { timer = undefined; }, on(ms, arg) { timer = { ms, fire: () => run(arg) }; } }) },
  };
  await new Function('µb', 'io', 'assets', 'getUpdateAfterTime', 'Date', 'vAPI', 'ubolog',
    ages + scheduler + '\nreturn (async () => {' + startup + '})();')(u, io, io, () => 10000, { now: () => now }, api, () => {});
  return { get timer() { return timer; }, calls, u, api };
}

test('overdue cached lists wait ten minutes and Update now cancels the timer', async () => {
  const session = await launch();
  assert.equal(session.timer.ms, 600000);
  assert.deepEqual(session.calls, []);
  const manual = section(messaging, "case 'updateNow':", 'break;');
  new Function('µb', "switch ('updateNow') {" + manual + "}")(session.u);
  assert.equal(session.timer, undefined);
  assert.equal(session.calls.length, 1);
  assert.equal(session.calls[0].fetchDelay, 100);
});

test('queued alarms respect startup and disabled automatic updates', async () => {
  assert.equal((await launch({ queued: true, age: 1 })).timer.ms, 600000);
  assert.equal((await launch({ queued: true, autoUpdate: false })).timer, undefined);
  assert.equal((await launch({ cached: false })).timer.ms, 2000);
});

test('short sessions share a deadline until the updater finishes', async () => {
  const saved = new Map();
  await launch({ saved });
  assert.equal((await launch({ saved, now: 1e9 + 240000 })).timer.ms, 360000);
  const { timer, calls, api } = await launch({ saved, now: 1e9 + 650000 });
  assert.ok(timer.ms > 0 && timer.ms <= 2000);
  timer.fire();
  assert.equal(calls[0].auto, true);
  assert.ok((await launch({ saved, now: 1e9 + 660000 })).timer.ms <= 2000);
  const next = section(assets, 'async function updateNext()', 'const updaterTimer =');
  await new Function('vAPI', 'getUpdateCandidates', 'updateDone', next + 'return updateNext()')(api, async () => [], () => {});
  assert.equal((await launch({ saved, now: 1e9 + 670000 })).timer.ms, 600000);
});

const manager = storage.slice(storage.lastIndexOf('\n{', storage.indexOf('    const create = async function()')) + 2,
  storage.indexOf('\n}', storage.indexOf('µb.selfieManager = { load, create, destroy }')));
const reload = section(storage, 'µb.loadFilterLists =', '\n/*****');
function filters(backend = 'indexedDB') {
  const writes = new Map();
  const gate = Promise.withResolvers();
  const io = {
    isUpdating: () => false,
    toCache: (key, value) => writes.set(key, structuredClone(value)),
    fromCache: key => writes.get(key), remove: () => writes.clear(),
  };
  const timers = {};
  const api = { alarms: { clear() {}, create() {} }, storage: { set() {} }, defer: { create: run => ({
    off() { delete timers.fire; }, offon() { timers.fire = run; }, on() { timers.fire = run; },
  }) } };
  class Engine {
    init() { return gate.promise; }
    reset() {}
    freeze() {}
    async toSelfie() { return { cosmetic: { specificFilters: {} }, scriptlets: {}, html: {}, httpHeaders: {} }; }
    fromSelfie(data) { return !!data; }
  }
  const u = {
    readyToFilter: true, hiddenSettings: {}, userSettings: {}, supportStats: { cacheBackend: backend },
    selectedFilterLists: ['old'], inMemoryFilters: [], systemSettings: { selfieMagic: 1 }, availableFilterLists: { old: {} },
    staticNetFilteringEngine: new Engine(), loadRedirectResources: async () => true,
    getAvailableLists: async () => ({ replacement: {} }), getCompiledFilterList: async assetKey => ({ assetKey, content: '' }),
    applyCompiledFilters() {},
  };
  const noop = () => {};
  new Function('µb', 'io', 'vAPI', 'StaticNetFilteringEngine', 'staticExtFilteringEngine', 'redirectEngine',
    'logger', 'staticFilteringReverseLookup', 'filteringBehaviorChanged', 'broadcast', 'ubolog', manager + reload)(
    u, io, api, Engine, new Engine(), new Engine(), { writeOne: noop }, { resetLists: noop }, noop, noop, noop);
  return { u, gate, writes, io, timers, manager: u.selfieManager };
}

test('neither startup nor a queued replacement can save mixed engines and list metadata', async () => {
  const { u, gate, writes, manager } = filters();
  const first = u.loadFilterLists();
  const second = u.loadFilterLists();
  await new Promise(resolve => setImmediate(resolve));
  assert.ok(u.availableFilterLists.replacement);
  await manager.create();
  assert.equal(writes.size, 0);
  gate.resolve();
  await Promise.all([first, second]);
  await manager.create();
  assert.equal(writes.size, 1);
  writes.clear();
  u.readyToFilter = false;
  await manager.create();
  assert.equal(writes.size, 0);
});

test('all backends publish one complete record and fall back on missing data', async () => {
  for (const backend of ['indexedDB', 'cacheAPI']) {
    const { manager, writes } = filters(backend);
    await manager.create();
    assert.equal(writes.size, 1);
    assert.equal(await manager.load(Promise.resolve(async () => undefined)), true);
    const [record] = writes.values();
    delete record.extended;
    assert.equal(await manager.load(Promise.resolve(async () => undefined)), false);
  }
});

test('an updater between list writes cannot republish the old engines', async () => {
  const { manager, io, writes } = filters();
  const updating = section(assets, 'assets.isUpdating =', '\n/*****');
  new Function('assets', 'updaterStatus', 'updaterAssetDelay', 'µb', updating)(
    io, 'updating', 5000, { hiddenSettings: { manualUpdateAssetFetchPeriod: 500 } });
  assert.equal(io.isUpdating(), false);
  await manager.create();
  assert.equal(writes.size, 0);
});

test('reset after handing off a save cannot empty the pending record', async () => {
  const { u, io, manager } = filters();
  const rules = new Map([['block', 1]]);
  u.staticNetFilteringEngine.toSelfie = async () => ({ rules });
  let pending;
  io.toCache = async (key, data) => {
    rules.clear();
    pending = structuredClone(data);
  };
  await manager.create();
  assert.equal(pending.net.rules.size, 1);
});

test('invalidation during restore rejects the snapshot', async () => {
  const { u, manager } = filters();
  await manager.create();
  u.staticNetFilteringEngine.fromSelfie = async () => {
    manager.destroy();
    return true;
  };
  assert.equal(await manager.load(Promise.resolve(async () => undefined)), false);
});

test('upgrade deletes the old snapshot even without an asset registry entry', async () => {
  const legacy = 'cache/selfie/staticIndexedDB';
  const disk = new Map([[legacy, 'legacy']]);
  const cacheStorage = { remove: key => disk.delete(key) };
  const { u, io } = filters();
  u.selfieIsInvalid = false;
  const api = { app: { intFromVersion: x => Number(x.split('.').at(-1)), version: '1.78.2.26' }, storage: { set() {} } };
  new Function('µb', 'io', 'vAPI', 'redirectEngine', 'cacheStorage',
    'let lastVersionInt, thisVersionInt;' + section(start, 'function onVersionReady', '\n/*****') +
    "onVersionReady('1.78.2.25');")(u, io, api, { invalidateResourcesSelfie() {} }, cacheStorage);
  assert.equal(disk.has(legacy), false);
});

test('a rejected reload releases queued work without publishing a partial save', async () => {
  const { u, gate, manager, writes } = filters();
  gate.resolve();
  u.getAvailableLists = async () => { throw Error('failed read'); };
  await assert.rejects(u.loadFilterLists(), /failed read/);
  assert.equal(u.loadFilterLists.pendingPromise, undefined);
  await manager.create();
  assert.equal(writes.size, 0);
  u.getAvailableLists = async () => ({ recovered: {} });
  await u.loadFilterLists();
  await manager.create();
  assert.equal(writes.size, 1);
});

test('clock rollback, sleep and separate profiles bound the next update', async () => {
  const saved = new Map();
  await launch({ saved });
  assert.equal((await launch({ saved, now: 1e9 - 3600000 })).timer.ms, 600000);
  assert.equal((await launch({ saved, now: 1e9 + 86400000 })).timer.ms, 1);
  assert.equal((await launch()).timer.ms, 600000);
});

test('first custom edit invalidates saved filters even without a compiled user list', async () => {
  const { u, io, manager, writes } = filters();
  u.userFiltersPath = 'user-filters';
  io.put = async (key, content) => ({ assetKey: key, content });
  io.remove = pattern => {
    for (const key of writes.keys()) {
      if (pattern instanceof RegExp ? pattern.test(key) : pattern === key) writes.delete(key);
    }
  };
  new Function('µb', 'io', section(storage, 'µb.saveUserFilters =', 'µb.loadUserFilters =') +
    section(storage, 'µb.removeCompiledFilterList =', 'µb.removeFilterList ='))(u, io);
  await manager.create();
  assert.equal(writes.size, 1);
  await u.saveUserFilters('||custom.example^');
  assert.equal(writes.size, 0);
});

test('a failed fallback leaves the blocker running for a later reload', async () => {
  const u = {
    readyToFilter: false, selfieManager: { load: async () => false },
    loadFilterLists: async () => { throw Error('fallback failed'); },
  };
  const run = new Function('µb', 'prepared', 'scriptletFilteringEngine', 'console',
    'return (async () => {' + section(start, 'let selfieIsValid = false;', 'await frameManager.start()') + '})();');
  let traced;
  await run(u, null, { start() {} }, { trace(error) { traced = error; } });
  assert.match(traced.message, /fallback failed/);
  assert.equal(u.readyToFilter, true);
});

test('in-memory filters and shutdown cannot overwrite a persistent save', async () => {
  const { u, manager, writes } = filters();
  u.inMemoryFilters.push('||private.example^');
  await manager.create();
  assert.equal(writes.size, 0);
  u.inMemoryFilters.length = 0;
  const shutdown = section(start, 'vAPI.app.onShutdown =', 'vAPI.alarms.onAlarm');
  const noop = { reset() {}, shutdown() {}, updateStop() {} };
  const api = { app: {} };
  new Function('µb', 'vAPI', 'staticFilteringReverseLookup', 'io', 'staticExtFilteringEngine',
    'sessionFirewall', 'permanentFirewall', 'sessionURLFiltering', 'permanentURLFiltering', 'sessionSwitches',
    'permanentSwitches', shutdown)(u, api, ...Array(9).fill(noop));
  u.staticNetFilteringEngine.toSelfie = async () => { api.app.onShutdown(); return {}; };
  await manager.create();
  assert.equal(u.readyToFilter, false);
  assert.equal(writes.size, 0);
});

test('a late list from a failed reload cannot mutate the replacement engines', async () => {
  const { u, gate } = filters();
  gate.resolve();
  const late = Promise.withResolvers();
  const applied = [];
  u.getAvailableLists = async () => ({ broken: {}, late: {} });
  u.getCompiledFilterList = async key => {
    if (key === 'broken') throw Error('read failed');
    return late.promise;
  };
  u.applyCompiledFilters = (engine, content) => applied.push(content);
  await assert.rejects(u.loadFilterLists(), /read failed/);
  assert.equal(u.loadFilterLists.pendingPromise, undefined);
  u.getAvailableLists = async () => ({ replacement: {} });
  u.getCompiledFilterList = async assetKey => ({ assetKey, content: 'current' });
  await u.loadFilterLists();
  late.resolve({ assetKey: 'late', content: 'obsolete' });
  await new Promise(resolve => setImmediate(resolve));
  assert.deepEqual(applied, ['current']);
});

test('an append during a rebuild is included in the engine that gets saved', async () => {
  const { u, io, gate, manager, writes } = filters();
  gate.resolve();
  const pending = Promise.withResolvers();
  const reading = Promise.withResolvers();
  let text = '';
  u.userFiltersPath = 'user-filters';
  u.selectedFilterLists = [u.userFiltersPath, 'slow'];
  u.getAvailableLists = async () => ({ 'user-filters': {}, slow: {} });
  u.getCompiledFilterList = async assetKey => {
    if (assetKey === 'slow') {
      reading.resolve();
      await pending.promise;
      return { assetKey, content: '' };
    }
    return { assetKey, content: text };
  };
  u.loadUserFilters = async () => ({ content: text });
  u.removeCompiledFilterList = () => {};
  io.put = async (key, content) => { text = content; };
  new Function('µb', 'io', section(storage, 'µb.saveUserFilters =', 'µb.loadUserFilters ='))(u, io);
  u.compileFilters = raw => raw;
  u.applyCompiledFilters = (engine, content) => {
    if (content) engine.rules = content;
  };
  u.staticNetFilteringEngine.constructor.prototype.toSelfie = function() { return this.rules; };
  const stub = { freeze() {}, resetLists() {}, set() {} };
  new Function('µb', 'vAPI', 'cosmeticFilteringEngine', 'redirectEngine', 'staticExtFilteringEngine',
    'filteringBehaviorChanged', 'broadcast', section(storage, 'µb.appendUserFilters =', 'µb.createUserFilters ='))(
    u, { storage: stub }, stub, stub, stub, () => {}, () => {});
  const rebuilding = u.loadFilterLists();
  await reading.promise;
  const added = u.appendUserFilters('||added.example^');
  await new Promise(resolve => setImmediate(resolve));
  pending.resolve();
  await Promise.all([rebuilding, added]);
  await manager.create();
  assert.equal(writes.get('selfie/staticSnapshot')?.net?.trim(), '||added.example^');
});

test('a stalled updater cannot hold a save indefinitely or publish outdated filters', async () => {
  for (const dirty of [false, true]) {
    const { u, io, writes, manager, timers, gate } = filters();
    gate.resolve();
    io.isUpdating = () => true;
    if (dirty) {
      u.badLists = new Map();
      u.extractFilterListMetadata = () => {};
      u.compileFilters = raw => raw;
      u.isTrustedList = () => false;
      new Function('µb', 'io', 'broadcast', storage.slice(storage.indexOf('µb.assetObserver =')))(u, io, () => {});
      u.assetObserver('after-asset-updated', { assetKey: 'old', content: 'updated' });
      writes.clear();
    }
    await manager.create();
    assert.equal(writes.size, 0);
    await timers.fire();
    if (dirty) {
      assert.equal(writes.size, 0);
      await timers.fire();
    }
    assert.equal(writes.size, 1);
    assert.ok(writes.get('selfie/staticSnapshot').availableFilterLists[dirty ? 'replacement' : 'old']);
    assert.equal(timers.fire, undefined);
  }
});
