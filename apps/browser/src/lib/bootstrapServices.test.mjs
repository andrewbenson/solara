import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

const read = (path) => readFileSync(new URL(path, import.meta.url), "utf8");

test("Dock reopen uses the native window command after checking retained windows", () => {
  const windows = read("../../../../packages/shell/ios/Windows.swift");
  const reopen = windows.slice(windows.indexOf("  func reopen()")).split("\n  }\n", 1)[0];
  assert.match(reopen, /restoreRetainedWindow\(\)[\s\S]*shouldCreateWindow[\s\S]*WindowHost\.createOnReopen/);
  assert.doesNotMatch(read("./native.ts"), /e\.type === "reopen"/);
});

test("startup owns CLI binding and the default browser offer without the JS completion signal", () => {
  const launch = read("../../../../packages/settings/ios/WindowShell/NativeLaunchWork.swift");
  assert.match(launch, /startup\.install[\s\S]*NativeCliControl\.shared\.bind\(store: store, isCurrent: isCurrent\)/);
  assert.match(launch, /startup\.install[\s\S]*NativeAppStartup\.shared\.scheduleFirstWindow\(isCurrent: isCurrent\)/);
  assert.match(launch, /NativeCliControl\.shared\.unbind\(\)/);
  assert.doesNotMatch(read("./appIntegration.ts"), /completeNativeAppStartup\(useOnboarding/);
});
