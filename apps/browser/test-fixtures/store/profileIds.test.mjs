import assert from "node:assert/strict";
import { nativeTest, declaration, runNative, source } from "../test-native/safe-host/run.mjs";

const accepted = ["default", "p-mgg8w000-1", "p-mgg8w000abcd-z", "p-01234567-89ab-cdef-0123-456789abcdef-1"];
const refused = ["P-mgg8w000-1", "p-mgg8W000-1", "p-01234567-89AB-cdef-0123-456789abcdef-1", "off-shape", "p-launch-01", "p-launch-1\n", "default\n", "p-a-0"];

nativeTest("all historical generated shapes are accepted exactly in native syntax", () => {
  const native = declaration(source("native/SolaraKit/Sources/SolaraStore/ProfileDataCleanup.swift"), "nonisolated static func validProfileId(");
  assert.deepEqual(runNative("ProfileIds.swift", native, [...accepted, ...refused], true), [...accepted.map(() => true), ...refused.map(() => false)]);
});
