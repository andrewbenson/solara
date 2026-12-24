import { existsSync, readFileSync, writeFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { resolve } from 'node:path';
import { gzipSync } from 'node:zlib';
import { createHash } from 'node:crypto';
import { packSnapshot, unpackSnapshot } from './ubo-snapshot.mjs';

const root = pathToFileURL(resolve(process.argv[2]) + '/');
const read = name => readFileSync(new URL(name, root), 'utf8');
const digest = data => createHash('sha256').update(data).digest('base64');
const env = ['ublock', 'webext', 'ipaddress', 'native_css_has', 'chromium'];
globalThis.self = globalThis;
globalThis.Element = class {};
globalThis.fetch = async path => new Response(read('.' + path));
globalThis.chrome = globalThis.browser = {
  privacy: { network: { networkPredictionEnabled: {}, webRTCIPHandlingPolicy: {} }, websites: { hyperlinkAuditingEnabled: {} } },
  alarms: {}, browserAction: {}, contextMenus: {}, storage: { local: {} }, tabs: {}, webNavigation: {},
  windows: {}, webRequest: {}, runtime: { getURL: path => path }, i18n: { getMessage: key => key },
};
globalThis.vAPI = {
  webextFlavor: { env, soup: new Set(env) }, defer: { create: () => ({ off() {}, on() {}, ongoing: () => true }) },
  Net: { canSuspend: () => false }, storage: {}, getURL: path => new URL(path, root).href,
};

const moduleAt = name => import(new URL('js/' + name + '.js', root));
globalThis.document = { title: 'uBlock Origin Background Page' };
await moduleAt('storage');
delete globalThis.document;
const { default: u } = await moduleAt('background');
const { default: io } = await moduleAt('assets');
const { StaticNetFilteringEngine } = await moduleAt('static-net-filtering');
const { default: extended } = await moduleAt('static-ext-filtering');
const { serialize, deserialize } = await moduleAt('s14e-serializer');
const { redirectEngine } = await moduleAt('redirect-engine');
const { builtinScriptlets } = await moduleAt('resources/scriptlets');
for (const { name, aliases } of builtinScriptlets) {
  for (const alias of aliases ?? []) redirectEngine.aliases.set(alias, name);
}
const { default: redirects } = await moduleAt('redirect-resources');
for (const [name, { alias }] of redirects) {
  if (typeof alias === 'string') redirectEngine.aliases.set(alias, name);
  else for (const token of alias ?? []) redirectEngine.aliases.set(token, name);
}
const { default: psl } = await moduleAt('publicsuffix');
const { default: punycode } = await import(new URL('lib/punycode.js', root));
const assets = JSON.parse(read('assets/assets.json'));
const local = key => assets[key].contentURL.find(path => path.startsWith('assets/') && existsSync(new URL(path, root)));
psl.parse(read(local(u.pslAssetKey)), punycode.toASCII);
io.fetchText = async url => ({ url, content: read(url) });
const net = new StaticNetFilteringEngine();
await net.init();
extended.reset();
const lists = {};
for (const [assetKey, asset] of Object.entries(assets)) {
  if (asset.content !== 'filters' || asset.off) continue;
  const { content } = await io.fetchFilterList(local(assetKey));
  if (!content) throw Error('Missing filter list ' + assetKey);
  const accepted = net.acceptedCount + extended.acceptedCount;
  const discarded = net.discardedCount + extended.discardedCount;
  const compiled = u.compileFilters(content, { assetKey, trustedSource: u.isTrustedList(assetKey) });
  u.applyCompiledFilters(net, compiled, false);
  const entryCount = net.acceptedCount + extended.acceptedCount - accepted;
  lists[assetKey] = { digest: digest(content), entryCount, entryUsedCount: entryCount - (net.discardedCount + extended.discardedCount - discarded) };
}
net.freeze();
extended.freeze();
const snapshot = [await net.toSelfie(), await extended.toSelfie()];
const payload = serialize(snapshot);
const chromiumDigest = 'e71e4e900b01414bbc4a627e9e3775dc054ca6be6e7b6106085bbb093d898c35';
if (createHash('sha256').update(payload).digest('hex') !== chromiumDigest) {
  throw Error('Bundled filters differ from the pinned Chromium compilation in asset order');
}
const binary = packSnapshot(snapshot, serialize);
if (serialize(unpackSnapshot(binary, deserialize)) !== payload) throw Error('Filter archive round trip failed');
const packed = gzipSync(binary);
const metadata = { version: JSON.parse(read('manifest.json')).version, ...u.systemSettings, env, lists, digest: digest(packed) };
writeFileSync(new URL('filters.gz', root), packed);
writeFileSync(new URL('js/filter-seed.js', root), 'export default ' + JSON.stringify(metadata) + ';\n');
console.log('Bundled', net.getFilterCount(), 'network filters in', packed.length, 'bytes');
process.exit(0);
