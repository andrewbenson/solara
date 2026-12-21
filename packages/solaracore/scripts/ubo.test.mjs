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
  const run = new Function('thisVersionInt', 'redirectEngine', 'io', 'µb', await readFile(path, 'utf8') + 'return onVersionReady;');
  for (const previous of [0, 1, 2]) {
    let redirects = 0;
    let destroyed = 0;
    const ublock = { compiledFormatChanged: false, selfieManager: { destroy() { destroyed++; } } };
    run(2, { invalidateResourcesSelfie() { redirects++; } }, {}, ublock)(previous);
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
