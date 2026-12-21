import assert from "node:assert/strict";
import { existsSync } from "node:fs";
import { test } from "node:test";
import { nativeTest, declaration, runNative, source } from "../test-native/safe-host/run.mjs";

test("the site panel has no JavaScript host for clear or reload", () => {
  assert.equal(existsSync(new URL("../components/site/SitePanelHost.tsx", import.meta.url)), false);
  const panel = source("packages/settings/ios/Services/NativeSiteControls.swift");
  assert.match(panel, /case \.clear: Task \{ await clearData\(\) \}/);
});

nativeTest("native privacy settings reach the selected site in safe and normal mode", () => {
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

nativeTest("history clear keeps the backend outcome if the request expires after dispatch", () => {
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
    declaration(catalog, "func performClear(kinds:"),
    "}",
  ].join("\n");
  assert.deepEqual(runNative("HistoryClear.swift", production, [], true), { before: true, during: true, dispatched: 1 });
});

nativeTest("profile deletion retires both history receipt families", () => {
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
  const clear = declaration(catalog, "func performClear(kinds:");
  assert.match(clear, /SolaraHistoryCleared/);
  assert.match(clear, /forgetHistoryPictures\(profile: engine/);
});

nativeTest("legacy launch layouts retain the engine that owned the recorded picture", () => {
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
