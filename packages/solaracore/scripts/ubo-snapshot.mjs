async function readSnapshot(digest) {
  const worker = new Worker('/js/filter-worker.js', { type: 'module' });
  let timer;
  try {
    return await new Promise(resolve => {
      timer = setTimeout(() => resolve(), 3000);
      worker.onmessage = event => resolve(event.data);
      worker.onerror = worker.onmessageerror = () => resolve();
      worker.postMessage(digest);
    });
  } finally {
    clearTimeout(timer);
    worker.terminate();
  }
}

export async function loadBundledFilters(seed, u, io, extended) {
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
  const result = await readSnapshot(seed.digest);
  if (!result || !await u.staticNetFilteringEngine.fromSelfie(result[0]) ||
      !await extended.fromSelfie(result[1])) return false;
  for (const key of keys) {
    const { entryCount, entryUsedCount } = seed.lists[key];
    Object.assign(lists[key], { entryCount, entryUsedCount });
  }
  if (u.compiledFormatChanged) await io.remove(/^compiled\//);
  u.availableFilterLists = lists;
  return true;
}
