import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";

const source = (path) => readFileSync(new URL(path, import.meta.url), "utf8");
const adapter = (name) => source(`../../../../packages/settings/ios/Adapters/${name}Adapter.swift`);

for (const pane of ["Privacy", "Autofill", "Passwords"]) {
  test(`${pane} Settings actions can run without the Settings JS bridge`, () => {
    assert.equal(/SettingsJS|SettingsAdapters\.js/.test(adapter(pane)), false);
  });
}

test("native launch attaches Swift Sync after the store opens", () => {
  const sync = source("../../../../packages/sync/ios/SyncModule.swift");
  const launch = source("../../../../packages/settings/ios/WindowShell/NativeLaunchWork.swift");
  const delegate = source("../../macos/Solara-macOS/AppDelegate.swift");
  assert.match(sync, /public final class SyncDriver \{/);
  assert.doesNotMatch(sync, /\b(?:Promise|Exception|ModuleDefinition|sendEvent)\b/);
  assert.doesNotMatch(sync, /AppContext\(/);
  assert.equal(sync.match(/\bSyncDriver\(\)/g)?.length, 1);
  assert.match(sync, /guard driverOwner == nil, !SolaraCoreHost\.safeMode else \{ return \}/);
  assert.match(sync, /let owner = SyncDriver\(\)\s+driverOwner = owner[\s\S]*?presentationOwner = owner\s+prepareAtLaunch\(\)/);
  assert.match(sync, /guard syncStoreAvailable\(\) else \{[\s\S]*?attachNativeSync\(\)/);
  assert.doesNotMatch(sync, /repairWithJavaScript|declineNativeSync|recoverNativeLifecycleForLegacy/);
  assert.match(sync, /public static func installAtLaunch\(\) \{[\s\S]*?startNativeSync\(\)\n  \}/);
  assert.doesNotMatch(sync, /ReactNativeLaunch\.startsThisLaunch, (headless|driver)Owner == nil/);
  assert.match(launch, /\("sync", SyncDriver\.installAtLaunch\)/);
  assert.doesNotMatch(delegate, /startWithoutReactNative|startNativeSync|NativeSettingsWindow\.install/);
  assert.match(adapter("Sync"), /SyncDriver\.addFromSettings\(syncId\)/);
});

test("the native app admits the store before starting Chrome", () => {
  const main = source("../../macos/Solara-macOS/main.swift");
  assert.doesNotMatch(main, /ReactNativeLaunch/);
  assert.match(main, /SafeStorageRekeyRun\.runAtLaunch[\s\S]*NativeStore\.launchAtStartup[\s\S]*SolaraCoreHost\.run/);
});

test("the delegate installs the native launch scheduler once after store admission", () => {
  const delegate = source("../../macos/Solara-macOS/AppDelegate.swift");
  const entries = delegate.split("final class AppDelegate: ").slice(1);
  assert.equal(entries.length, 1);
  for (const entry of entries) {
    const launch = entry.split("func applicationDidFinishLaunching")[1].split("\n  }")[0];
    assert.match(launch, /guard AppLifecycle\.prepareLaunch\(\) else \{ return \}[\s\S]*AppLifecycle\.installWindows\(\)[\s\S]*AppLifecycle\.startServices\(\)/);
  }
  assert.equal(delegate.match(/NativeLaunchScheduler\.install\(\)/g)?.length, 1);
  assert.match(delegate, /NativeLaunchScheduler\.install\(\)\s+NativeSidebarPositionSupport\.install\(\)\s+NativeHooks\.start\(\)/);
  assert.match(delegate, /NativeHooks\.start\(\)\s+NativeLaunchScheduler\.prepareApplicationURLs\(\)\s+OpenURLInbox\.receiveFromOutside/);
});

test("memory trimming can run without the Settings JS bridge", () => {
  assert.equal(/SettingsJS/.test(source("../../../../packages/settings/ios/Services/NativeMemoryTrim.swift")), false);
});

test("Settings and history load site icons copied by the native resource phase", () => {
  const project = source("../../macos/Solara.xcodeproj/project.pbxproj");
  const phase = project.split("\n").find(line => line.includes("isa = PBXResourcesBuildPhase;"));
  const folder = project.match(/(\w+) = \{ isa = PBXFileReference; path = "\.\.\/assets\/site-icons";/)?.[1];
  assert.ok(folder, "site icons have a native folder reference");
  const copy = project.match(new RegExp(`(\\w+) = [{] isa = PBXBuildFile; fileRef = ${folder};`))?.[1];
  assert.ok(copy && phase.includes(copy), "the native Resources phase copies the folder");
  for (const file of ["NativeHistoryCatalog", "NativeSettingsWindow"]) {
    const swift = source(`../../../../packages/settings/ios/${file}.swift`);
    assert.match(swift, /subdirectory: "site-icons"/);
  }
});
