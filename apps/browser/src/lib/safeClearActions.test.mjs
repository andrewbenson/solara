import assert from "node:assert/strict";
import { createRequire } from "node:module";
import { test } from "node:test";
import { declaration, runNative, source } from "../test-native/safe-host/run.mjs";

const ts = createRequire(import.meta.url)("typescript");

function compile(path, modules) {
  const exports = {};
  const { outputText } = ts.transpileModule(source(path), {
    fileName: path,
    compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022, jsx: ts.JsxEmit.ReactJSX },
  });
  new Function("require", "exports", outputText)((name) => modules[name] ?? {}, exports);
  return exports;
}

function fixture(mode) {
  const effects = [];
  const state = {
    windows: { w: { profileId: "work" } },
    tabs: { tab: { id: "tab", windowId: "w", profileId: "work", url: "https://example.test" } },
  };
  const nativeStore = { nativeSafeMode: () => mode !== null, nativeSafeModeAfterFailedLaunches: () => mode === "failedLaunches" };
  const modules = {
    "@solara/solaracore": {
      clearSiteData: async (...args) => { effects.push(["site", ...args]); return { cookies: 2, storage: true }; },
    },
    zustand: { create: () => () => ({}) },
    react: { memo: (value) => value },
    "react-native": { StyleSheet: { hairlineWidth: 1 } },
    "react/jsx-runtime": {},
    "../../store/browser": { useBrowser: { getState: () => state } },
    "../../../store/browser": { useBrowser: { getState: () => state } },
    "../../store/nativeStore": nativeStore,
    "../../../store/nativeStore": nativeStore,
  };
  return { effects, state, modules, nativeStore };
}

for (const mode of ["option", "failedLaunches", null]) {
  test(`settings privacy clear handler reaches site data in mode ${mode}`, async () => {
    const f = fixture(mode);
    const { privacyHandlers } = compile("apps/browser/src/components/settings/native/privacy.ts", f.modules);
    const result = await privacyHandlers["privacy.clearSiteData"]("work", "https://example.test");
    assert.deepEqual(result, { cookies: 2, storage: true });
    assert.deepEqual(f.effects, [["site", "work", "https://example.test"]]);
  });

  test(`developer Clear Cookies and Refresh reaches site data effect in mode ${mode}`, async () => {
    const f = fixture(mode);
    const page = { clearSiteData: async () => { f.effects.push("clear"); }, reload: () => f.effects.push("reload") };
    f.modules["../../lib/webviews"] = { webviews: new Map([["tab", page]]) };
    f.modules["../../lib/livePage"] = { withLivePage: async (id, run) => run(page) };
    const { runDeveloperReloadChoice } = compile("apps/browser/src/components/site/DeveloperButtons.tsx", f.modules);
    await runDeveloperReloadChoice("tab", "clearCookies");
    assert.deepEqual(f.effects, ["clear", "reload"]);
  });

  test(`native site panel bridge reaches its selected page clear and reload effects in mode ${mode}`, async () => {
    const f = fixture(mode);
    const effects = [];
    const page = { clearSiteData: async () => { effects.push("clear"); return { cookies: 2, storage: true }; }, reload: () => effects.push("reload") };
    let handlers;
    const mount = {};
    const source = { url: "https://example.test", windowId: "w", profileId: "work", navigationSeq: null, mount: 1 };
    f.modules["../../lib/webviews"] = { webviewMount: () => mount, webviews: new Map([["tab", page]]) };
    f.modules["../settings/nativeSettings"] = { addNativeSettingsHandlers: (value) => { handlers = value; } };
    f.modules["../../store/nativeStore"] = { nativeOwnsWorkspace: () => false };
    compile("apps/browser/src/components/site/SitePanelHost.tsx", f.modules);
    assert.deepEqual(await handlers["site.page"]("tab", "clearSiteData", [], source), { cookies: 2, storage: true });
    handlers["site.page"]("tab", "reload", [], source);
    assert.deepEqual(effects, ["clear", "reload"]);
    assert.equal(handlers["site.page"]("gone", "clearSiteData", [], source), undefined);
    assert.equal(handlers["site.page"]("tab", "clearSiteData", [], { ...source, mount: 2 }), undefined);
    assert.deepEqual(effects, ["clear", "reload"]);
  });
}


test("native privacy settings reach the selected site in safe and normal mode", () => {
  const privacy = source("native/SolaraKit/Sources/SolaraUI/Settings/Panes/PrivacySheets.swift");
  const production = [
    declaration(source("native/SolaraKit/Sources/SolaraUI/Settings/Panes/PrivacyPane.swift"), "public struct ClearSiteDataResult:"),
    'final class Privacy { let services: Services; let profile = "work"; let origin = "https://example.test"; var status = ""; init(services: Services) { self.services = services }',
    declaration(privacy, "static func clearedText("),
    declaration(privacy, "func clearData() async"),
    "}",
  ].join("\n");
  const results = runNative("ClearActions.swift", production, [], true);
  assert.equal(results.length, 2);
  for (const result of results) {
    assert.deepEqual(result.calls, [["site", "work", "https://example.test"]]);
    assert.equal(result.status, "Cleared 2 cookies and site data.");
  }
  assert.deepEqual(results.map((result) => result.safe), [true, false]);
});

test("history mutations use bounded engine requests", () => {
  const catalog = source("packages/settings/ios/NativeHistoryCatalog.swift");
  const importer = source("packages/settings/ios/Adapters/ImportAdapter.swift");
  assert.match(declaration(catalog, "func historyBackendBarrier("), /queryHistoryPage/);
  assert.doesNotMatch(declaration(importer, "func importHistory("), /queryHistory\(/);
});

test("history clear keeps the backend outcome if the request expires after dispatch", () => {
  const catalog = source("packages/settings/ios/NativeHistoryCatalog.swift");
  const clear = declaration(catalog, "func clear(kinds:");
  const profiles = source("native/SolaraKit/Sources/SolaraUI/Settings/Panes/ProfilesPane.swift");
  const production = [
    declaration(profiles, "public enum BrowsingDataKind:"),
    declaration(profiles, "public enum BrowsingDataResult:"),
    "final class ClearTarget {",
    'let engine = "work"; let current = true; let store = (state: State(), unused: false)',
    "func refusesLegacyHistory(urls: Set<String>?, since: Date?) -> Bool { false }",
    clear,
    "}",
  ].join("\n");
  assert.deepEqual(runNative("HistoryClear.swift", production, [], true), { before: true, during: true, dispatched: 1 });
});

test("profile deletion retires both history receipt families", () => {
  const cleanup = source("packages/store/ios/NativeProfileDataCleanup.swift");
  const receipts = source("native/SolaraKit/Sources/SolaraEngine/LibraryCommands.swift");
  const production = [
    "enum HistoryImportReceipts {",
    declaration(receipts, "static func identity("),
    "}",
    "enum ReceiptCleanup {",
    declaration(cleanup, "static func removeHistoryReceipts("),
    "}",
  ].join("\n");
  assert.deepEqual(runNative("HistoryReceiptCleanup.swift", production, [], true), [true, true]);
});

test("library history clear purges hook logs and profile launch pictures", () => {
  const catalog = source("packages/settings/ios/NativeHistoryCatalog.swift");
  const clear = declaration(catalog, "func clear(kinds:");
  assert.match(clear, /SolaraHistoryCleared/);
  assert.match(clear, /forgetHistoryPictures\(profile: engine/);
});

test("legacy launch layouts retain the engine that owned the recorded picture", () => {
  const early = source("packages/solaracore/ios/SolaraCoreEarlyWindow.mm");
  const production = [
    declaration(early, "NSString *EngineOf("),
    declaration(early, "NSString *PictureEngine("),
    declaration(early, "void LoadLayouts("),
  ].join("\n");
  assert.deepEqual(runNative("LaunchPictureOwnership.mm", production), {
    legacyDefault: "",
    legacyAlias: "work",
    stale: null,
    owned: "previous",
  });
});
