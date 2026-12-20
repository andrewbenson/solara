import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

test("the browser has no runtime dependency on historical workspace state", () => {
  const project = readFileSync(new URL("../../macos/Solara.xcodeproj/project.pbxproj", import.meta.url), "utf8");
  assert.doesNotMatch(project, /test-fixtures|test-native|legacyWorkspace/);
});
