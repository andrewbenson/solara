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
  assert.match(sync, /#if SOLARA_NATIVE_ONLY\s+public typealias SyncModule = SyncDriver\s+#endif/);
  const guest = sync.slice(sync.lastIndexOf("#if !SOLARA_NATIVE_ONLY"));
  assert.match(guest, /public class SyncModule: Module/);
  assert.match(guest, /SyncDriver\.events\.attach\(self\)/);
  assert.doesNotMatch(sync.slice(sync.indexOf("public final class SyncDriver"), -guest.length), /\b(?:Promise|Exception|ModuleDefinition|sendEvent)\b/);
  assert.doesNotMatch(sync, /AppContext\(/);
  assert.equal(sync.match(/\bSyncDriver\(\)/g)?.length, 1);
  assert.match(sync, /guard driverOwner == nil, !SolaraCoreHost\.safeMode else \{ return \}/);
  assert.match(sync, /let owner = SyncDriver\(\)\s+driverOwner = owner[\s\S]*?presentationOwner = owner\s+prepareAtLaunch\(\)/);
  assert.match(sync, /guard syncStoreAvailable\(\) else \{[\s\S]*?attachNativeSync\(\)/);
  assert.doesNotMatch(sync, /repairWithJavaScript|declineNativeSync|recoverNativeLifecycleForLegacy/);
  assert.match(sync, /public static func installAtLaunch\(\) \{[\s\S]*?startNativeSync\(\)\n  \}/);
  assert.doesNotMatch(sync, /ReactNativeLaunch\.startsThisLaunch, (headless|driver)Owner == nil/);
  assert.match(launch, /\("sync", SyncModule\.installAtLaunch\)/);
  assert.doesNotMatch(delegate, /startWithoutReactNative|startNativeSync|NativeSettingsWindow\.install/);
  assert.match(adapter("Sync"), /SyncModule\.addFromSettings\(syncId\)/);
});

test("the native app disables the Kit guest before opening any store", () => {
  const main = source("../../macos/Solara-macOS/main.swift");
  assert.match(main, /#if SOLARA_NATIVE_ONLY\s+ReactNativeLaunch\.disableForNativeApp\(\)\s+#endif/);
  for (const call of ["SafeStorageRekeyRun.runAtLaunch", "NativeStore.launchAtStartup"]) {
    assert.ok(main.indexOf("ReactNativeLaunch.disableForNativeApp()") < main.indexOf(call));
  }
});

test("both delegates install the native launch scheduler once after store admission", () => {
  const delegate = source("../../macos/Solara-macOS/AppDelegate.swift");
  const entries = delegate.split("final class AppDelegate: ").slice(1);
  assert.equal(entries.length, 2);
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
  const phase = project.split("/* Begin PBXResourcesBuildPhase section */")[1].split("/* End PBXResourcesBuildPhase section */")[0];
  const folder = project.match(/(\w+)(?: \/\*[^\n]*?\*\/)? = \{isa = PBXFileReference;[^\n]*path = (?:")?\.\.\/assets\/site-icons(?:")?;/)?.[1];
  assert.ok(folder, "site icons have a native folder reference");
  const copy = project.match(new RegExp(`(\\w+)(?: /\\*[^\\n]*?\\*/)? = \\{isa = PBXBuildFile; fileRef = ${folder}(?: /\\*[^\\n]*?\\*/)?;`))?.[1];
  assert.ok(copy && phase.includes(copy), "the native Resources phase copies the folder");
  for (const file of ["NativeHistoryCatalog", "NativeSettingsWindow"]) {
    const swift = source(`../../../../packages/settings/ios/${file}.swift`);
    assert.match(swift, /subdirectory: "site-icons"/);
  }
});
