import assert from "node:assert/strict";
import { test } from "node:test";
import { declaration, runNative, source } from "../test-native/safe-host/run.mjs";

test("native CLI installation keeps explicit effects and refuses both automatic upgrade entries", () => {
  const text = source("packages/settings/ios/Services/NativeCliControl.swift");
  const production = ["func install(reason:", "private func upgradeIfBehind(", "private func installed(", "private static func readSaved(", "private static func save("].map((name) => declaration(text, name)).join("\n");
  const results = runNative("UserPreferences.swift", production, [], true);
  for (const result of results) {
    const refused = result.safe && result.reason !== "settings";
    assert.equal(result.installs, refused ? 0 : 1);
    assert.equal(result.writes, refused ? 0 : 1);
    if (!refused) {
      assert.equal(result.saved.binPath, "/fixture/bin/solara");
      assert.equal(result.saved.version, "1.0");
    }
    if (refused && result.reason === "upgrade") {
      assert.equal(result.reply.ok, false);
      assert.match(result.reply.error, /safe mode/i);
    }
  }
});
