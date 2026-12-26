#!/usr/bin/env bash
set -euo pipefail

vendor="$(cd "$(dirname "$0")/.." && pwd)/vendor"

UBO_VERSION="1.78.2"
UBO_SHA256="2473a5c2dea1258df5e509a0ae952d605c970ceaa22170e9e6e3e01fd97a8863"
UBO_KEY="MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEAv1MPdIgJjIsN4Y0N/20GDNPfN4J//aknk5dsH8Y1LBxSnz3Jp/BT187Gub5cv6lee5CUVDmVBa3Yiqow8GMna5KwX+ZP+yc1pt/ewzyNxm2BzoQPgWz+1DgZaahz56/szi1EEtWVYxd3wNxFN4wPDqwV6aqlnV4R3RnxlF1ocw1kDgJ+8BxR1EY+MB+H8bymdef+xB3TNifBZIVmZt81cC3UMOG6KWRTU1wtIXsW+ZqSv5zaeFHLkjG4MPB7EfcMGrvO80ElJBZZLdrTmYOL4uUPsz2Wy6GiPWzpDmzzI9RfsZm11sLiJo63blcPF0Cz3sM0wQfxJPPcQuqkZDReswIDAQAB"
UBO_PATCH="26"
ubo="$vendor/ubo"
here="$(cd "$(dirname "$0")" && pwd)"
stamp="$UBO_VERSION-$UBO_PATCH-$(cat "$0" "$here"/ubo-{compile,snapshot,worker}.mjs | shasum -a 256 | cut -c1-16)"
installed() { [ -f "$ubo/ext/filters.gz" ] && [ -f "$ubo/.version" ] && [ "$(cat "$ubo/.version")" = "$stamp" ]; }
if ! installed && [ -z "${UBO_LOCKED:-}" ]; then
  mkdir -p "$ubo"
  UBO_LOCKED=1 exec lockf -k -t 600 "$ubo/.lock" "$0"
fi
if ! installed; then
  zip="$ubo/uBlock0_$UBO_VERSION.chromium.zip"
  if [ ! -f "$zip" ]; then
    url="https://github.com/gorhill/uBlock/releases/download/$UBO_VERSION/uBlock0_$UBO_VERSION.chromium.zip"
    echo "Downloading $url"
    curl -fL --retry 3 -o "$zip.part" "$url"
    mv "$zip.part" "$zip"
  fi
  echo "$UBO_SHA256  $zip" | shasum -a 256 -c -
  rm -rf "$ubo/unzip" "$ubo/ext.new" "$ubo/ext.old"
  unzip -q "$zip" -d "$ubo/unzip"
  mv "$ubo/unzip/uBlock0.chromium" "$ubo/ext.new"
  rm -rf "$ubo/unzip"
  python3 -I - "$ubo/ext.new" "$UBO_KEY" "$UBO_PATCH" <<'PY'
import json, os, sys
ext, key, level = sys.argv[1], sys.argv[2], sys.argv[3]
path = os.path.join(ext, "manifest.json")
manifest = json.load(open(path))
messages = json.load(open(os.path.join(ext, "_locales", manifest["default_locale"], "messages.json")))
for field, message in (("name", "extName"), ("description", "extShortDesc")):
    manifest[field] = messages[message]["message"]
manifest["key"] = key
manifest["version_name"] = manifest["version"]
manifest["version"] = f"{manifest['version']}.{level}"
manifest["incognito"] = "spanning"
web = ["http://*/*", "https://*/*", "ws://*/*", "wss://*/*"]
if manifest["permissions"].count("<all_urls>") != 1:
    sys.exit("ubo.sh: manifest.json no longer asks for <all_urls>")
manifest["permissions"] = [p for p in manifest["permissions"] if p != "<all_urls>"] + web
scripts = manifest["content_scripts"]
kept = [entry for entry in scripts if entry["js"] not in (["/js/scriptlets/subscriber.js"], ["/js/scriptlets/updater.js"])]
if len(kept) != len(scripts) - 2:
    sys.exit("ubo.sh: manifest.json no longer has the subscriber and updater content scripts")
manifest["content_scripts"] = kept
storage = manifest.get("storage")
if not isinstance(storage, dict) or "managed_schema" not in storage:
    sys.exit("ubo.sh: manifest.json no longer declares storage.managed_schema")
del storage["managed_schema"]
if not storage:
    del manifest["storage"]
json.dump(manifest, open(path, "w"), indent=2)
def patch(rel, old, new):
    path = os.path.join(ext, rel)
    source = open(path).read()
    if source.count(old) != 1:
        sys.exit(f"ubo.sh: {rel} no longer has exactly one {old.strip().splitlines()[0]!r}")
    open(path, "w").write(source.replace(old, new))
patch("js/background.js", "prefetchingDisabled: true,", "prefetchingDisabled: false,")
patch("js/background.js", "    noDashboard: false,", "    noDashboard: true,")
patch("js/background.js", "    autoUpdateDelayAfterLaunch: 37,", "    autoUpdateDelayAfterLaunch: 600,")
patch("js/background.js", "    showIconBadge: true,", "    showIconBadge: false,")
patch("js/background.js", "    contextMenuEnabled: true,", "    contextMenuEnabled: false,")
patch("js/contextmenu.js", "    newBits |= SUBSCRIBE_TO_LIST_BIT;\n", "")
patch("js/vapi-background.js",
      "        let version = manifest.version_name || manifest.version;\n",
      "        let version = manifest.version;\n")
patch("js/start.js",
      "    redirectEngine.invalidateResourcesSelfie(io);\n}\n",
      "    redirectEngine.invalidateResourcesSelfie(io);\n"
      "    if ( lastVersionInt !== 0 ) {\n"
      "        µb.compiledFormatChanged = true;\n"
      "        cacheStorage.remove('cache/selfie/staticIndexedDB');\n"
      "        µb.selfieManager.destroy();\n"
      "    }\n"
      "}\n")
patch("js/vapi-background.js",
      "    if ( webext.storage.managed instanceof Object === false ) {\n        return {",
      "    if ( true ) {\n        return {")
patch("js/assets.js",
      "    } else {\n        ubolog(`Full updater: successfully updated ${assetKey}`);",
      "    } else if ( result.content !== '' ) {\n        ubolog(`Full updater: successfully updated ${assetKey}`);")
patch("js/diff-updater.js",
      "const resolveURL = (path, url) => {\n",
      "const solaraPatchAllowed = (patchPath, base, patchURL) => {\n"
      "    if ( typeof patchPath !== 'string' || /^(?:[a-z][a-z0-9+.-]*:|[\\\\/])/i.test(patchPath) ) { return false; }\n"
      "    let baseURL;\n"
      "    try { baseURL = new URL(base); } catch { return false; }\n"
      "    if ( patchURL.origin !== baseURL.origin ) { return false; }\n"
      "    const directory = baseURL.pathname.slice(0, baseURL.pathname.lastIndexOf('/') + 1);\n"
      "    const parent = directory.slice(0, directory.slice(0, -1).lastIndexOf('/') + 1) || '/';\n"
      "    return patchURL.pathname.startsWith(parent);\n"
      "};\n"
      "\n"
      "const solaraPatchCacheKey = assetDetails =>\n"
      "    [ assetDetails.assetKey, assetDetails.patchPath, ...(assetDetails.patchURLs || assetDetails.cdnURLs || []) ].join('\\n');\n"
      "\n"
      "const resolveURL = (path, url) => {\n")
patch("js/diff-updater.js",
      "    return canonicalPatchURL && patches.has(canonicalPatchURL);\n",
      "    return canonicalPatchURL && patches.has(solaraPatchCacheKey(assetDetails));\n")
patch("js/diff-updater.js",
      "    if ( patches.has(canonicalPatchURL) ) {\n"
      "        return patches.get(canonicalPatchURL);\n"
      "    }\n"
      "    const patchDetailsPromise = fetchPatchDetailsFromCDNs(assetDetails);\n"
      "    patches.set(canonicalPatchURL, patchDetailsPromise);\n",
      "    const patchCacheKey = solaraPatchCacheKey(assetDetails);\n"
      "    if ( patches.has(patchCacheKey) ) {\n"
      "        return patches.get(patchCacheKey);\n"
      "    }\n"
      "    const patchDetailsPromise = fetchPatchDetailsFromCDNs(assetDetails);\n"
      "    patches.set(patchCacheKey, patchDetailsPromise);\n")
patch("js/diff-updater.js",
      "        const patchURL = resolveURL(patchPath, cdnURL);\n"
      "        if ( patchURL === undefined ) { continue; }\n",
      "        const patchURL = resolveURL(patchPath, cdnURL);\n"
      "        if ( patchURL === undefined ) { continue; }\n"
      "        if ( solaraPatchAllowed(patchPath, cdnURL, patchURL) === false ) { continue; }\n")
patch("js/diff-updater.js",
      "        const response = await fetch(patchURL).catch(reason => {\n"
      "            console.error(reason, patchURL);\n"
      "        });\n"
      "        if ( response === undefined ) { continue; }\n"
      "        if ( response.status === 404 ) { break; }\n"
      "        if ( response.ok !== true ) { continue; }\n"
      "        const patchText = await response.text();\n",
      "        const controller = new AbortController();\n"
      "        const deadline = setTimeout(( ) => { controller.abort(); }, 30000);\n"
      "        const stop = ( ) => { clearTimeout(deadline); controller.abort(); };\n"
      "        const response = await fetch(patchURL, { signal: controller.signal, redirect: 'error' }).catch(reason => {\n"
      "            console.error(reason, patchURL);\n"
      "        });\n"
      "        const sameOrigin = response !== undefined && typeof response.url === 'string' &&\n"
      "            response.url.startsWith(patchURL.origin + '/');\n"
      "        if ( response === undefined || sameOrigin === false ) { stop(); continue; }\n"
      "        if ( response.status === 404 ) { stop(); break; }\n"
      "        if ( response.ok !== true ) { stop(); continue; }\n"
      "        const patchText = await response.text().catch(( ) => undefined);\n"
      "        clearTimeout(deadline);\n"
      "        if ( patchText === undefined ) { continue; }\n")
import hashlib
if hashlib.sha256(open(os.path.join(ext, "js/storage.js"), "rb").read()).hexdigest() != "e56c90814e8262905bdd09def9c871fe2a6e315afc7f5d2499c6684c0aa7f834":
    sys.exit("ubo.sh: js/storage.js changed, review replaced sections")
patch("js/storage.js",
      "            const match = /^[a-z]+/.exec(i18n.getUILanguage());\n"
      "            if ( match !== null ) {\n"
      "                re = new RegExp('\\\\b' + match[0] + '\\\\b');",
      "            const langs = new Set([ i18n.getUILanguage(), ...(self.navigator.languages || []) ]\n"
      "                .map(lang => (/^[a-z]+/.exec(lang) || [])[0]).filter(Boolean));\n"
      "            if ( langs.size !== 0 ) {\n"
      "                re = new RegExp('\\\\b(?:' + Array.from(langs).join('|') + ')\\\\b');")
patch("js/cachestorage.js", "            ubolog('cacheStorage.set:', keys.join());", """            if ( fastCache === 'indexedDB' && keys.length === 1 && keys[0] === 'cache/selfie/staticSnapshot' ) {
                return idbStorage.set(rawbin);
            }
            ubolog('cacheStorage.set:', keys.join());""")
def replace_section(rel, first, last, new):
    source = open(os.path.join(ext, rel)).read()
    if source.count(first) != 1 or source.count(last) != 1:
        sys.exit(f"ubo.sh: {rel} no longer has unique section boundaries for {first!r}")
    patch(rel, source[source.index(first):source.index(last, source.index(first)) + len(last)], new)
replace_section("js/storage.js", "    const create = async function() {", "    const load = async function() {", """    let generation = 0;
    let deferred = false;
    const create = async function() {
        vAPI.alarms.clear('createSelfie');
        createTimer.off();
        if ( µb.loadFilterLists.pendingPromise || µb.loadFilterLists.incomplete ) { return; }
        if ( !µb.readyToFilter || (!deferred && io.isUpdating(true)) ) {
            deferred = true;
            createTimer.on({ sec: µb.hiddenSettings.selfieDelayInSeconds });
            return;
        }
        if ( µb.loadFilterLists.dirty ) { return µb.loadFilterLists(); }
        deferred = false;
        if ( µb.inMemoryFilters.length !== 0 ) { return; }
        if ( Object.keys(µb.availableFilterLists).length === 0 ) { return; }
        const current = generation;
        const [ net, extended ] = await Promise.all([
            µb.staticNetFilteringEngine.toSelfie(),
            staticExtFilteringEngine.toSelfie(),
        ]);
        if ( current !== generation || !µb.readyToFilter ) { return; }
        await io.toCache('selfie/staticSnapshot', structuredClone({
            magic: µb.systemSettings.selfieMagic,
            availableFilterLists: µb.availableFilterLists, net, extended,
        }));
        if ( current !== generation ) {
            await io.remove('selfie/staticSnapshot');
            return;
        }
        µb.selfieIsInvalid = false;
    };

    const load = async function() {""")
patch("js/storage.js", "    const destroy = function(options = {}) {", """    const destroy = function(options = {}) {
        generation += 1;""")
replace_section("js/storage.js", "            r = await Promise.all([", "            return r.every(v => v);", """            const data = await io.fromCache('selfie/staticSnapshot');
            if ( data?.magic !== µb.systemSettings.selfieMagic ||
                 !data.availableFilterLists || !Object.keys(data.availableFilterLists).length ||
                 µb.selectedFilterLists.some(key => !data.availableFilterLists[key] || data.availableFilterLists[key].off) ||
                 Object.entries(data.availableFilterLists).some(([key, list]) => !list.off && !µb.selectedFilterLists.includes(key)) ||
                 !data.extended?.cosmetic?.specificFilters || !data.extended.scriptlets ||
                 !data.extended.httpHeaders || !data.extended.html ||
                 current !== generation ||
                 !await µb.staticNetFilteringEngine.fromSelfie(data.net) ||
                 current !== generation ||
                 !await staticExtFilteringEngine.fromSelfie(data.extended) ||
                 current !== generation ) { return false; }
            µb.availableFilterLists = data.availableFilterLists;
            return true;""")
patch("js/storage.js", "    const load = async function() {\n        if ( µb.selfieIsInvalid )", """    const load = async function(prepared) {
        const current = generation;
        let bundled;
        try {
            const apply = await prepared;
            bundled = apply
                ? await apply(µb, io, staticExtFilteringEngine, () => generation === current)
                : false;
            if ( generation !== current ) { bundled = false; }
        } catch {
            bundled = false;
        }
        if ( bundled === false ) {
            µb.compiledFormatChanged = true;
            return false;
        }
        if ( bundled === true ) {
            vAPI.alarms.clear('createSelfie');
            createTimer.off();
            µb.selfieIsInvalid = false;
            µb.compiledFormatChanged = false;
            µb.supportStats.bundledFilters = true;
            return true;
        }
        if ( µb.selfieIsInvalid )""")
patch("js/start.js", "    µb.staticNetFilteringEngine = new StaticNetFilteringEngine();", """    µb.staticNetFilteringEngine = new StaticNetFilteringEngine();
    const prepared = Promise.all([
        import('./ubo-snapshot.js'),
        import('./filter-seed.js'),
    ]).then(([snapshot, { default: seed }]) => snapshot.prepareBundledFilters(seed)).catch(() => null);""")
patch("js/start.js", "await µb.selfieManager.load();", "await µb.selfieManager.load(prepared);")
patch("js/start.js", "            µb.selfieManager.create();", "            if ( µb.selfieIsInvalid ) { µb.selfieManager.destroy(); }")
patch("js/storage.js", "    µb.selfieManager.destroy({ suspend: true });\n", "")
patch("js/storage.js", "    loadFilterLists.pendingPromise = promise;", """    loadFilterLists.pendingPromise = promise;
    let active = true;
    µb.selfieManager.destroy({ suspend: true });
    try {""")
patch("js/storage.js", "    await pendingPromise;", """    await pendingPromise;
    loadFilterLists.incomplete = true;
    loadFilterLists.dirty = false;""")
patch("js/storage.js", "                applyCompiledFilters(details.assetKey, details.content);", """                if ( !active ) { return; }
                applyCompiledFilters(details.assetKey, details.content);""")
patch("js/storage.js", "    resolve();", """    loadFilterLists.incomplete = false;
    } finally {
        active = false;
        if ( loadFilterLists.pendingPromise === promise ) {
            loadFilterLists.pendingPromise = undefined;
        }
        resolve();
    }""")
patch("js/start.js", "    io.updateStop();", """    µb.readyToFilter = false;
    io.updateStop();""")
patch("js/start.js", """        const updateDelay = needEmergencyUpdate
            ? 2000
            : µb.hiddenSettings.autoUpdateDelayAfterLaunch * 1000;""", """        let updateDelay = µb.hiddenSettings.autoUpdateDelayAfterLaunch * 1000;
        if ( needEmergencyUpdate ) {
            if ( µb.selectedFilterLists.some(key => µb.availableFilterLists[key]?.cached) ) {
                const now = Date.now();
                const due = vAPI.localStorage.getItem('solaraUpdateDue');
                if ( Number.isFinite(due) && due <= now + updateDelay ) {
                    updateDelay = Math.max(1, due - now);
                } else {
                    vAPI.localStorage.setItem('solaraUpdateDue', now + updateDelay);
                }
            } else {
                updateDelay = 2000;
            }
        }""")
patch("js/start.js", """        case 'assetUpdater':
            µb.scheduleAssetUpdater({ auto: true, updateDelay: 2000, fetchDelay : 1000 });
            break;
""", "")
patch("js/assets.js", """assets.isUpdating = function() {
    return updaterStatus === 'updating' &&""", """assets.isUpdating = function(includeAutomatic = false) {
    if ( includeAutomatic ) { return updaterStatus === 'updating'; }
    return updaterStatus === 'updating' &&""")
patch("js/storage.js", r"""    await this.saveUserFilters(details.content.trim() + '\n' + filters);""", r"""    const rebuilding = this.loadFilterLists.pendingPromise;
    await this.saveUserFilters(details.content.trim() + '\n' + filters);
    if ( rebuilding || this.loadFilterLists.pendingPromise ) {
        await this.loadFilterLists();
        broadcast({ what: 'userFiltersUpdated' });
        return;
    }""")
patch("js/storage.js", "    this.removeCompiledFilterList(this.userFiltersPath);", """    this.selfieManager.destroy({ suspend: true });
    this.removeCompiledFilterList(this.userFiltersPath);""")
patch("js/assets.js", "        return updateDone();", """        vAPI.localStorage.removeItem('solaraUpdateDue');
        return updateDone();""")
patch("js/storage.js", "                    this.extractFilterListMetadata(", """                    this.loadFilterLists.dirty = true;
                    this.extractFilterListMetadata(""")
patch("js/static-net-filtering.js", "        if ( selfie.filterData instanceof Int32Array === false ) { return false; }", """        if ( !(selfie.bitsToBucket instanceof Map) || !(selfie.urlTokenizer instanceof Uint8Array) ||
             !Array.isArray(selfie.patterns) || !(selfie.requestHeaderHostnames instanceof Set) ) { return false; }
        if ( selfie.filterData instanceof Int32Array === false ) { return false; }""")
patch("js/cosmetic-filtering.js", "    if ( selfie.version !== this.selfieVersion ) {", """    if ( selfie.version !== this.selfieVersion ||
         !(selfie.lowlyGeneric instanceof Map) ||
         !(selfie.highSimpleGenericHideDict instanceof Set) ||
         !(selfie.highComplexGenericHideDict instanceof Set) ||
         typeof selfie.highSimpleGenericHideStr !== 'string' ||
         typeof selfie.highComplexGenericHideStr !== 'string' ) {""")
patch("js/static-ext-filtering-db.js", "        if ( selfie.VERSION !== StaticExtFilteringHostnameDB.VERSION ) {", """        if ( selfie.VERSION !== StaticExtFilteringHostnameDB.VERSION ||
             !(selfie.hostnameToStringListMap instanceof Map) ||
             !(selfie.matcherMap instanceof Map) ||
             !(selfie.hostnameToMatcherListMap instanceof Map) ||
             !Array.isArray(selfie.strSlots) || !Array.isArray(selfie.matcherSlots) ||
             !Array.isArray(selfie.linkedLists) ) {""")
PY
  cp "$here/ubo-snapshot.mjs" "$ubo/ext.new/js/ubo-snapshot.js"
  cp "$here/ubo-worker.mjs" "$ubo/ext.new/js/filter-worker.js"
  node "$here/ubo-compile.mjs" "$ubo/ext.new"
  [ -d "$ubo/ext" ] && mv "$ubo/ext" "$ubo/ext.old"
  mv "$ubo/ext.new" "$ubo/ext"
  rm -rf "$ubo/ext.old"
  echo "$stamp" > "$ubo/.version"
fi
