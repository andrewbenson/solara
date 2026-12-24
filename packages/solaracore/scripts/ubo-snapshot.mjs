async function readSnapshot(digest, signal) {
  const worker = new Worker('/js/filter-worker.js', { type: 'module' });
  let timer;
  try {
    return await new Promise(resolve => {
      timer = setTimeout(() => resolve(), 3000);
      worker.onmessage = event => resolve(event.data);
      worker.onerror = worker.onmessageerror = () => resolve();
      signal?.addEventListener('abort', () => resolve(), { once: true });
      worker.postMessage(digest);
    });
  } finally {
    clearTimeout(timer);
    worker.terminate();
  }
}

export function prepareBundledFilters(seed) {
  const controller = new AbortController();
  const snapshot = readSnapshot(seed.digest, controller.signal).catch(() => undefined);
  let used = false;
  return async (u, io, extended, current) => {
    if (used) return false;
    used = true;
    try {
      return await loadBundledFilters(seed, u, io, extended, snapshot, current);
    } finally {
      controller.abort();
    }
  };
}

export async function loadBundledFilters(seed, u, io, extended, snapshot, current = () => true) {
  const keys = Object.keys(seed.lists);
  const selected = new Set(u.selectedFilterLists);
  if (!selected.delete(u.userFiltersPath) || selected.size !== keys.length ||
      keys.some(key => !selected.has(key)) || u.inMemoryFilters.length ||
      u.userSettings.importedLists.length || !u.userSettings.parseAllABPHideFilters ||
      u.userSettings.ignoreGenericCosmeticFilters || u.hiddenSettings.allowGenericProceduralFilters ||
      u.hiddenSettings.trustedListPrefixes !== 'ublock-' || u.hiddenSettings.userResourcesLocation !== 'unset' ||
      u.canFilterResponseData || vAPI.webextFlavor.env.join() !== seed.env.join()) return;
  const lists = await u.getAvailableLists();
  if (Object.keys(lists).some(key => key !== u.userFiltersPath && !lists[key].off && !selected.has(key)) ||
      keys.some(key => !lists[key] || lists[key].off || lists[key].cached || u.badLists.has(key)) ||
      (await u.loadUserFilters()).content !== '') return;
  if (seed.version !== chrome.runtime.getManifest().version ||
      seed.compiledMagic !== u.systemSettings.compiledMagic ||
      seed.selfieMagic !== u.systemSettings.selfieMagic) return false;
  const valid = await Promise.all(keys.map(async key => {
    const { content } = await io.get(key, { favorLocal: true, silent: true });
    const hash = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(content));
    return btoa(String.fromCharCode(...new Uint8Array(hash))) === seed.lists[key].digest;
  }));
  if (!valid.every(Boolean)) return false;
  if (!await u.loadRedirectResources()) return false;
  const result = await (snapshot ?? readSnapshot(seed.digest));
  if (!result || !current() || !await u.staticNetFilteringEngine.fromSelfie(result[0]) ||
      !current() || !await extended.fromSelfie(result[1]) || !current()) return false;
  for (const key of keys) {
    const { entryCount, entryUsedCount } = seed.lists[key];
    Object.assign(lists[key], { entryCount, entryUsedCount });
  }
  if (u.compiledFormatChanged) await io.remove(/^compiled\//);
  if (!current()) return false;
  u.availableFilterLists = lists;
  return true;
}

function mapBuffers(net, transform) {
  const copy = { ...net };
  copy.filterData = transform(net.filterData, Int32Array);
  copy.urlTokenizer = transform(net.urlTokenizer, Uint8Array);
  for (const name of ['bidiTrie', 'destHNTrieContainer', 'origHNTrieContainer']) {
    copy[name] = { ...net[name], buf32: transform(net[name].buf32, Uint32Array) };
  }
  return copy;
}

export function packSnapshot([net, extended], serialize) {
  const buffers = [];
  const metadata = mapBuffers(net, (view, Type) => {
    if (!(view instanceof Type)) throw Error('Unexpected filter buffer type');
    buffers.push(new Uint8Array(view.buffer));
    return [view.buffer.byteLength, view.byteOffset, view.length];
  });
  const text = new TextEncoder().encode(serialize([metadata, extended]));
  const bytes = new Uint8Array(buffers.reduce((size, b) => size + b.length, 4 + text.length));
  new DataView(bytes.buffer).setUint32(0, text.length);
  bytes.set(text, 4);
  let offset = 4 + text.length;
  for (const buffer of buffers) {
    bytes.set(buffer, offset);
    offset += buffer.length;
  }
  return bytes;
}

export function unpackSnapshot(bytes, deserialize) {
  let offset = 4 + new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength).getUint32(0);
  const [metadata, extended] = deserialize(new TextDecoder().decode(bytes.subarray(4, offset)));
  const net = mapBuffers(metadata, ([size, start, length], Type) => {
    const buffer = bytes.slice(offset, offset + size).buffer;
    offset += size;
    return new Type(buffer, start, length);
  });
  if (offset !== bytes.length) throw Error('Unexpected filter archive length');
  return [net, extended];
}
