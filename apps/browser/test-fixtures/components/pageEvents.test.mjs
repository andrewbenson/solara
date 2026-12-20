import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
const read = (path) => readFileSync(new URL(path, import.meta.url), "utf8");

test("unowned native store cannot enable the native pool", () => {
  const contents = read("../../../../packages/settings/ios/TabPool/TabPoolHost.swift");
  assert.match(contents, /nonisolated static var available: Bool[^}]+NativeStoreHandle\.opened[^}]+NativeStoreHandle\.ownedWorkspaceAtLaunch/);
});

test("native page hosts no longer attach React Native context props", () => {
  for (const name of ["CefModule", "WebKitModule"]) {
    assert.doesNotMatch(read(`../../../../packages/solaracore/ios/${name}.swift`), /RNPageEventTap|Prop\("pageContext"\)/);
  }
});
