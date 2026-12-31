import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, mkdir, readFile, writeFile, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { execFileSync, spawnSync } from 'node:child_process';

const installer = await readFile(new URL('./ubo.sh', import.meta.url), 'utf8');
const script = installer.match(/<<'PY'\n([\s\S]*?)\nPY/)[1];
const python = script.split('\ndef patch(')[0];
const patch = installer.match(/^UBO_PATCH="(\d+)"$/m)[1];

async function fixture(run) {
  const directory = await mkdtemp(join(tmpdir(), 'ubo-manifest-'));
  const manifest = {
    name: '__MSG_extName__',
    description: '__MSG_extShortDesc__',
    default_locale: 'fr',
    version: '1.78.0',
    permissions: ['storage', '<all_urls>'],
    content_scripts: [
      { js: ['/js/scriptlets/subscriber.js'] },
      { js: ['/js/scriptlets/updater.js'] },
      { js: ['/js/contentscript.js'], matches: ['<all_urls>'] },
    ],
    storage: { managed_schema: 'managed_storage.json' },
  };
  const messages = {
    extName: { message: 'Bloqueur « sûr » \\ "privé"' },
    extShortDesc: { message: 'Élimine les pubs.\n日本語 aussi.' },
    popupPowerSwitchInfo: { message: 'Message pour le popup' },
  };
  try {
    for (const [locale, entries] of Object.entries({ fr: messages, en: { extName: { message: 'Wrong locale' } } })) {
      await mkdir(join(directory, '_locales', locale), { recursive: true });
      await writeFile(join(directory, '_locales', locale, 'messages.json'), JSON.stringify(entries));
    }
    await writeFile(join(directory, 'manifest.json'), JSON.stringify(manifest));
    await run({ directory, manifest, messages });
  } finally {
    await rm(directory, { recursive: true, force: true });
  }
}

function transform(directory) {
  return execFileSync('python3', ['-I', '-', directory, 'fixture-key', patch], { input: python, encoding: 'utf8' });
}

test('installer resolves both manifest strings from default_locale and preserves runtime messages', () => fixture(async ({ directory, messages }) => {
  transform(directory);
  const manifest = JSON.parse(await readFile(join(directory, 'manifest.json'), 'utf8'));
  assert.equal(manifest.name, 'Bloqueur « sûr » \\ "privé"');
  assert.equal(manifest.description, 'Élimine les pubs.\n日本語 aussi.');
  assert.equal(manifest.default_locale, 'fr');
  assert.deepEqual(JSON.parse(await readFile(join(directory, '_locales/fr/messages.json'), 'utf8')), messages);
  assert.deepEqual(JSON.parse(await readFile(join(directory, '_locales/en/messages.json'), 'utf8')), { extName: { message: 'Wrong locale' } });
  assert.equal(manifest.version_name, '1.78.0');
  assert.equal(manifest.version, `1.78.0.${patch}`);
  assert.equal(manifest.key, 'fixture-key');
}));

for (const missing of ['locale', 'extName', 'extShortDesc']) {
  test(`installer fails before writing the manifest when ${missing} is missing`, () => fixture(async ({ directory, manifest, messages }) => {
    if (missing === 'locale') {
      await rm(join(directory, '_locales/fr/messages.json'));
    } else {
      delete messages[missing];
      await writeFile(join(directory, '_locales/fr/messages.json'), JSON.stringify(messages));
    }
    const result = spawnSync('python3', ['-I', '-', directory, 'fixture-key', patch], { input: python, encoding: 'utf8' });
    assert.notEqual(result.status, 0);
    assert.match(result.stderr, missing === 'locale' ? /FileNotFoundError/ : new RegExp(`KeyError: '${missing}'`));
    assert.deepEqual(JSON.parse(await readFile(join(directory, 'manifest.json'), 'utf8')), manifest);
  }));
}

test('version changes invalidate redirect resources and only upgrades rebuild filters', () => fixture(async ({ directory }) => {
  const helper = script.slice(script.indexOf('def patch('), script.indexOf('patch("js/'));
  const startup = script.match(/^patch\("js\/start\.js",[\s\S]*?\)$/m)[0];
  const input = ['import os, sys', 'ext = sys.argv[1]', helper, startup].join('\n');
  const path = join(directory, 'js/start.js');
  await mkdir(join(directory, 'js'));
  const source = `function onVersionReady(lastVersionInt) {
    if ( thisVersionInt === lastVersionInt ) { return; }
    redirectEngine.invalidateResourcesSelfie(io);
}
`;
  for (const count of [0, 2, 1]) {
    await writeFile(path, source.repeat(count));
    const result = spawnSync('python3', ['-I', '-', directory], { input, encoding: 'utf8' });
    if (count !== 1) {
      assert.notEqual(result.status, 0);
      assert.match(result.stderr, /js\/start\.js no longer has exactly one/);
      continue;
    }
    assert.equal(result.status, 0, result.stderr);
  }
  const run = new Function('thisVersionInt', 'redirectEngine', 'io', 'µb', 'cacheStorage', await readFile(path, 'utf8') + 'return onVersionReady;');
  for (const previous of [0, 1, 2]) {
    let redirects = 0;
    let destroyed = 0;
    const ublock = { compiledFormatChanged: false, selfieManager: { destroy() { destroyed++; } } };
    run(2, { invalidateResourcesSelfie() { redirects++; } }, {}, ublock, { remove() {} })(previous);
    assert.equal(redirects, previous === 2 ? 0 : 1);
    assert.equal(ublock.compiledFormatChanged, previous === 1);
    assert.equal(destroyed, previous === 1 ? 1 : 0);
  }
}));

test('the blocker waits for filtering in the current background page across a first-install restart', async () => {
  const source = await readFile(new URL('../ios/SolaraCoreContentBlocker.mm', import.meta.url), 'utf8');
  const lines = source.slice(source.indexOf('"const ready ='), source.indexOf('"const loadScript ='));
  const ready = lines.trim().split('\n').map(line => JSON.parse(line.trim())).join('');
  let current;
  const check = new Function('chrome', ready + 'return ready();');
  const run = () => check({ extension: { getBackgroundPage: () => ({ µBlock: current }) } });
  current = { isReadyPromise: Promise.resolve(), readyToFilter: false };
  await assert.rejects(run(), /context invalidated/);
  current = { isReadyPromise: Promise.resolve(), readyToFilter: true };
  const stale = run();
  current = { ...current };
  await assert.rejects(stale, /context invalidated/);
  await run();
});

test('the bundled snapshot only replaces a matching, unmodified default configuration', async t => {
  const { loadBundledFilters } = await import('./ubo-snapshot.mjs');
  const { createHash } = await import('node:crypto');
  const env = ['chromium'];
  const seed = {
    version: '1.2.3.4', compiledMagic: 1, selfieMagic: 2, env,
    lists: { easylist: { digest: createHash('sha256').update('filters').digest('base64'), entryCount: 2, entryUsedCount: 1 } },
  };
  const engine = { fromSelfie: t.mock.fn(async value => value === 'valid') };
  const config = () => ({
    selectedFilterLists: ['user', 'easylist'], userFiltersPath: 'user', inMemoryFilters: [],
    userSettings: { importedLists: [], parseAllABPHideFilters: true },
    hiddenSettings: { trustedListPrefixes: 'ublock-', userResourcesLocation: 'unset' },
    systemSettings: { compiledMagic: 1, selfieMagic: 2 }, badLists: new Map(),
    getAvailableLists: async () => ({ easylist: {} }), loadUserFilters: async () => ({ content: '' }),
    loadRedirectResources: async () => true, staticNetFilteringEngine: engine,
  });
  let stopped = 0;
  let payload = ['valid', 'valid'];
  globalThis.vAPI = { webextFlavor: { env } };
  globalThis.chrome = { runtime: { getManifest: () => ({ version: '1.2.3.4' }) } };
  globalThis.Worker = class {
    postMessage() { this.onmessage({ data: payload }); }
    terminate() { stopped++; }
  };
  t.after(() => { delete globalThis.Worker; delete globalThis.chrome; delete globalThis.vAPI; });
  const remove = t.mock.fn();
  const load = (u, content = 'filters') => loadBundledFilters(seed, u, { remove, get: async () => ({ content }) }, engine);
  for (const change of [
    u => u.selectedFilterLists.pop(),
    u => u.getAvailableLists = async () => ({ easylist: {}, regional: {} }),
    u => u.selectedFilterLists.push('regional'),
    u => u.inMemoryFilters.push('custom'),
    u => u.userSettings.importedLists.push('extra'),
    u => u.userSettings.parseAllABPHideFilters = false,
    u => u.userSettings.ignoreGenericCosmeticFilters = true,
    u => u.hiddenSettings.trustedListPrefixes = '',
    u => u.badLists.set('easylist', true),
    u => u.getAvailableLists = async () => ({ easylist: { cached: true } }),
    u => u.loadUserFilters = async () => ({ content: 'custom' }),
  ]) {
    const u = config();
    change(u);
    assert.equal(await load(u), undefined);
  }
  for (const field of ['version', 'compiledMagic', 'selfieMagic']) {
    const old = seed[field];
    seed[field] = 'stale';
    assert.equal(await load(config()), false);
    seed[field] = old;
  }
  assert.equal(await load(config(), 'changed'), false);
  assert.equal(stopped, 0);
  payload = null;
  assert.equal(await load(config()), false);
  assert.equal(engine.fromSelfie.mock.callCount(), 0);
  payload = ['valid', 'valid'];
  const u = config();
  assert.equal(await load(u), true);
  assert.deepEqual(u.availableFilterLists.easylist, { entryCount: 2, entryUsedCount: 1 });
  assert.equal(engine.fromSelfie.mock.callCount(), 2);
  assert.equal(stopped, 2);
  assert.equal(remove.mock.callCount(), 0);
  u.compiledFormatChanged = true;
  assert.equal(await load(u), true);
  assert.equal(remove.mock.callCount(), 1);
  const [pattern] = remove.mock.calls[0].arguments;
  assert.match('compiled/easylist', pattern);
  assert.doesNotMatch('easylist', pattern);
  const { prepareBundledFilters } = await import('./ubo-snapshot.mjs');
  assert.equal(typeof prepareBundledFilters, 'function');
  const pending = [];
  globalThis.Worker = class {
    postMessage(digest) { pending.push({ digest, send: value => this.onmessage({ data: value }) }); }
    terminate() { stopped++; }
  };
  seed.digest = 'archive';
  const prepared = prepareBundledFilters(seed);
  assert.equal(pending.length, 1);
  assert.equal(pending[0].digest, 'archive');
  const installs = engine.fromSelfie.mock.callCount();
  const io = { get: async () => ({ content: 'filters' }) };
  const defaults = config();
  pending.shift().send(payload);
  assert.equal(engine.fromSelfie.mock.callCount(), installs);
  assert.equal(await prepared(defaults, io, engine, () => true), true);
  assert.equal(engine.fromSelfie.mock.callCount(), installs + 2);
  assert.equal(await prepared(config(), io, engine, () => true), false);
  for (const change of [
    u => u.selectedFilterLists.pop(),
    u => u.userSettings.importedLists.push('extra'),
    u => u.loadUserFilters = async () => ({ content: 'custom' }),
    u => u.getAvailableLists = async () => ({ easylist: { cached: true } }),
  ]) {
    const original = stopped;
    const run = prepareBundledFilters(seed);
    const profile = config();
    change(profile);
    assert.equal(await run(profile, io, engine, () => true), undefined);
    assert.equal(stopped, original + 1);
    pending.shift();
  }
  const stale = prepareBundledFilters(seed);
  let current = true;
  const profile = config();
  profile.loadRedirectResources = async () => {
    current = false;
    pending.shift().send(payload);
    return true;
  };
  assert.equal(await stale(profile, io, engine, () => current), false);
  assert.equal(profile.availableFilterLists, undefined);
  assert.equal(engine.fromSelfie.mock.callCount(), installs + 2);
  globalThis.Worker = class { constructor() { throw Error('unavailable'); } };
  const failed = prepareBundledFilters(seed);
  assert.equal(await failed(config(), io, engine, () => true), false);
  assert.equal(engine.fromSelfie.mock.callCount(), installs + 2);
});

test('the decoder rejects damaged data before deserialization and relinquishes its network buffers', async () => {
  const { createHash } = await import('node:crypto');
  const { gzipSync } = await import('node:zlib');
  const source = await readFile(new URL('./ubo-worker.mjs', import.meta.url), 'utf8');
  const worker = {};
  const { packSnapshot, unpackSnapshot } = await import('./ubo-snapshot.mjs');
  let decoded = 0;
  let result;
  let net = { filterData: new Int32Array([3]), urlTokenizer: new Uint8Array(2) };
  for (const name of ['bidiTrie', 'destHNTrieContainer', 'origHNTrieContainer']) net[name] = { buf32: new Uint32Array(4) };
  const extended = { cosmetic: { specificFilters: {} }, scriptlets: {}, httpHeaders: {}, html: {} };
  let metadata;
  const bytes = gzipSync(packSnapshot([net, extended], ([fields]) => {
    metadata = fields;
    return 'fixture';
  }));
  const digest = createHash('sha256').update(bytes).digest('base64');
  const install = new Function('self', 'fetch', 'deserialize', 'postMessage', 'unpackSnapshot', source.slice(source.indexOf('self.onmessage')));
  install(worker, () => new Response(bytes), text => {
    decoded++;
    assert.equal(text, 'fixture');
    return [metadata, extended];
  }, (value, transfer) => { result = structuredClone(value, { transfer }); }, (bytes, decode) => {
    const snapshot = unpackSnapshot(bytes, decode);
    net = snapshot[0];
    return snapshot;
  });
  await worker.onmessage({ data: 'wrong' });
  assert.equal(result, null);
  assert.equal(decoded, 0);
  for (const key of Object.keys(extended)) {
    const entry = extended[key];
    delete extended[key];
    await worker.onmessage({ data: digest });
    assert.equal(result, null);
    assert.equal(net.filterData.byteLength, 4);
    extended[key] = entry;
  }
  await worker.onmessage({ data: digest });
  assert.equal(result[0].filterData[0], 3);
  assert.equal(net.filterData.byteLength, 0);
  assert.equal(net.bidiTrie.buf32.byteLength, 0);
  bytes[8] ^= 1;
  await worker.onmessage({ data: digest });
  assert.equal(result, null);
  assert.equal(decoded, 5);
});

test('the updater only reports lists with replacement content for reloading', () => fixture(async ({ directory }) => {
  const helper = script.slice(script.indexOf('def patch('), script.indexOf('patch("js/'));
  const update = script.match(/^patch\("js\/assets\.js",[\s\S]*?\)$/m)?.[0];
  const path = join(directory, 'js/assets.js');
  await mkdir(join(directory, 'js'));
  const source = [
    '    if ( result.error ) {',
    '        return;',
    '    } else {',
    '        ubolog(`Full updater: successfully updated ${assetKey}`);',
    '        updaterUpdated.push(result.assetKey);',
    '    }',
  ].join('\n');
  await writeFile(path, source);
  const input = ['import os, sys', 'ext = sys.argv[1]', helper, update].join('\n');
  execFileSync('python3', ['-I', '-', directory], { input });
  const run = new Function('result', 'assetKey', 'ubolog', 'updaterUpdated', await readFile(path, 'utf8'));
  const updated = [];
  for (const result of [{ content: '', error: 'ENOTFOUND' }, { content: '' }, { content: 'new' }]) {
    run({ ...result, assetKey: 'easylist' }, 'easylist', () => {}, updated);
  }
  assert.deepEqual(updated, ['easylist']);
}));

test('the IndexedDB filter cache writes one record and rejects saves invalidated in flight', () => fixture(async ({ directory }) => {
  const helper = script.slice(script.indexOf('def patch('), script.indexOf('patch("js/'));
  const patches = script.slice(script.indexOf('patch("js/cachestorage.js"'), script.indexOf('patch("js/storage.js", "    const load'));
  await mkdir(join(directory, 'js'));
  const storage = join(directory, 'js/storage.js');
  const cache = join(directory, 'js/cachestorage.js');
  await writeFile(cache, `async function set(rawbin) {
            const keys = Object.keys(rawbin);
            ubolog('cacheStorage.set:', keys.join());
            serialized.push(rawbin);
  }`);
  await writeFile(storage, `
    const create = async function() {
        vAPI.alarms.clear('createSelfie');
        if ( Object.keys(µb.availableFilterLists).length === 0 ) { return; }
        fallback();
    };
    const load = async function() {
            const current = generation;
            let r;
            r = await Promise.all([
                loadMain(),
            ]);
            return r.every(v => v);
    };
    const destroy = function(options = {}) {};
    const createTimer = { off() {} };
    return { create, destroy, load };
  `);
  execFileSync('python3', ['-I', '-', directory], {
    input: ['import os, sys', 'ext = sys.argv[1]', helper, patches].join('\n'),
  });
  const writes = [], serialized = [];
  const set = new Function('fastCache', 'idbStorage', 'serialized', 'ubolog', await readFile(cache, 'utf8') + 'return set;');
  const store = backend => set(backend, { set: bin => writes.push(structuredClone(bin)) }, serialized, () => {});
  const io = {
    isUpdating: () => false,
    toCache: (key, value) => store('indexedDB')({ ['cache/' + key]: value }),
    fromCache: key => writes.at(-1)?.['cache/' + key],
    remove: key => { delete writes.at(-1)['cache/' + key]; },
  };
  const u = {
    readyToFilter: true, loadFilterLists() {}, inMemoryFilters: [],
    selectedFilterLists: ['a'], availableFilterLists: { a: {} }, systemSettings: { selfieMagic: 72 }, supportStats: { cacheBackend: 'indexedDB' },
    staticNetFilteringEngine: { toSelfie: async () => ({ rules: 2 }), fromSelfie: data => data?.rules === 2 },
  };
  const ext = {
    toSelfie: async () => ({ cosmetic: { specificFilters: {} }, scriptlets: {}, html: {}, httpHeaders: {} }),
    fromSelfie: () => true,
  };
  const run = new Function('µb', 'vAPI', 'io', 'staticExtFilteringEngine', 'fallback', await readFile(storage, 'utf8'));
  const manager = run(u, { alarms: { clear() {} } }, io, ext, assert.fail);
  await manager.create();
  assert.equal(writes.length, 1);
  assert.equal(serialized.length, 0);
  assert.equal(await manager.load(), true);
  const key = 'cache/selfie/staticSnapshot';
  const value = writes[0][key];
  for (const invalid of [{}, { ...value, magic: 71 }, { ...value, net: null }, { ...value, extended: {} }]) {
    writes[0][key] = invalid;
    assert.equal(await manager.load(), false);
  }
  const original = io.toCache;
  io.toCache = async (...args) => { await original(...args); manager.destroy(); };
  u.selfieIsInvalid = true;
  await manager.create();
  assert.equal(writes.at(-1)[key], undefined);
  assert.equal(u.selfieIsInvalid, true);
  u.staticNetFilteringEngine.toSelfie = async () => { manager.destroy(); return {}; };
  await manager.create();
  assert.equal(writes.length, 2);
  await store('indexedDB')({ 'cache/easylist': 'raw' });
  await store('cacheAPI')({ [key]: value });
  assert.equal(serialized.length, 2);
}));

test('the bundled filter archive preserves views, capacity, and the rest of the graph', async () => {
  const { packSnapshot, unpackSnapshot } = await import('./ubo-snapshot.mjs');
  const net = { filterData: new Int32Array([-5, 9]), urlTokenizer: new Uint8Array([42]) };
  for (const name of ['bidiTrie', 'destHNTrieContainer', 'origHNTrieContainer']) {
    net[name] = { buf32: new Uint32Array(new ArrayBuffer(24), 4, 2), count: 7 };
    net[name].buf32[0] = 0xffffffff;
    new Uint8Array(net[name].buf32.buffer)[23] = 87;
  }
  const snapshot = [net, { text: '日本語' }];
  const expected = structuredClone(snapshot);
  const bytes = packSnapshot(snapshot, JSON.stringify);
  const restored = unpackSnapshot(bytes, JSON.parse);
  assert.deepEqual(restored, expected);
  assert.deepEqual(snapshot, expected);
  assert.equal(restored[0].bidiTrie.buf32.byteOffset, 4);
  assert.deepEqual(restored[0].bidiTrie.buf32.buffer, expected[0].bidiTrie.buf32.buffer);
  for (const damaged of [bytes.slice(0, 3), bytes.slice(0, -1), new Uint8Array([...bytes, 1])]) {
    assert.throws(() => unpackSnapshot(damaged, JSON.parse));
  }
});

test('differential updates reject redirects at fetch time', async () => {
  const call = script.match(/await fetch\(patchURL, (\{[^}]+\})\)/)[1];
  const controller = new AbortController();
  const options = new Function('controller', 'return ' + call)(controller);
  assert.equal(options.redirect, 'error');
  assert.equal(options.signal, controller.signal);
  assert.ok(Number(patch) >= 26);
});

test('a batch validates all ids before replacing the selection and reloads once', async () => {
  const source = await readFile(new URL('../ios/SolaraCoreContentBlocker.mm', import.meta.url), 'utf8');
  const method = source.split('+ (void)setLists:')[1];
  const body = method.split('NSString *script = @')[1].split('";')[0] + '"';
  const script = body.split('\n').map(line => JSON.parse(line.trim())).join('').replace('%@', 'edits');
  const selected = JSON.parse(source.split('\n').find(line => line.includes('const selected = (l)')).trim());
  const run = new Function('lists', 'applyLists', 'edits', selected + 'return ' + script);
  const lists = async () => ({ available: { manual: {}, regional: {}, a: {}, b: { off: true } } });
  const writes = [];
  await assert.rejects(run(lists, ids => writes.push(ids), { a: false, missing: true }), /no list missing/);
  assert.deepEqual(writes, []);
  await run(lists, ids => writes.push(ids), { a: false, b: true });
  assert.deepEqual(writes, [['manual', 'regional', 'b']]);
});
