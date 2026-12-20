import assert from "node:assert/strict";
import { cpSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";
import { checkNative } from "./native-sources.mjs";

const mac = fileURLToPath(new URL("../../apps/browser/macos/", import.meta.url));
const project = "Solara.xcodeproj";

test("native graph matches the shipping manifest", () => {
  assert.match(checkNative(), /Verified/);
});

for (const [file, pattern, replacement] of [
  ["project.pbxproj", /isa = PBXSourcesBuildPhase; ([^\n]+?)files = \([0-9A-F]+, /, "isa = PBXSourcesBuildPhase; $1files = ("],
  ["Solara.xcworkspace/xcshareddata/swiftpm/Package.resolved", "2.9.6", "2.9.5"],
  ["project.pbxproj", "CODE_SIGN_ENTITLEMENTS", "IGNORED_ENTITLEMENTS"],
  ["project.pbxproj", "page_script.js", "missing.js"],
]) {
  test(`rejects drift in ${file} at ${pattern}`, t => {
    const scratch = mkdtempSync(join(mac, "build-native-test-"));
    t.after(() => rmSync(scratch, { recursive: true }));
    for (const entry of [project, "Native", "Solara.xcworkspace/xcshareddata/swiftpm", "Native.xcconfig"]) {
      cpSync(join(mac, entry), join(scratch, entry), { recursive: true });
    }
    const path = join(scratch, ...(file.startsWith("Solara.xcworkspace") ? [] : [project]), file);
    const original = readFileSync(path, "utf8");
    const changed = original.replace(pattern, replacement);
    assert.notEqual(changed, original);
    writeFileSync(path, changed);
    assert.throws(() => checkNative(scratch), /native drift/);
  });
}
