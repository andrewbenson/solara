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

test("a React Native off launch admits Swift Sync only after engine selection", () => {
  const sync = source("../../../../packages/sync/ios/SyncModule.swift");
  const launch = source("../../../../packages/settings/ios/WindowShell/NativeLaunchWork.swift");
  const delegate = source("../../macos/Solara-macOS/AppDelegate.swift");
  assert.match(sync, /return NativeSyncSelection\.latch\.decided == \.swift/);
  assert.match(sync, /await decideSyncEngine\(\)[\s\S]*?guard engine == NativeSyncEngine\.swift\.rawValue[\s\S]*?attachHeadlessSync\(\)/);
  assert.match(launch, /\("sync", SyncModule\.installAtLaunch\)/);
  assert.match(sync, /func installAtLaunch\(\)[^}]*return startWithoutReactNative\(\)/);
  assert.doesNotMatch(delegate, /startWithoutReactNative|NativeSettingsWindow\.install/);
  assert.match(adapter("Sync"), /SyncModule\.addFromSettings\(syncId\)/);
});

test("memory trimming can run without the Settings JS bridge", () => {
  assert.equal(/SettingsJS/.test(source("../../../../packages/settings/ios/Services/NativeMemoryTrim.swift")), false);
});
