import assert from "node:assert/strict";
import { test } from "node:test";
import { declaration, runNative, source } from "../test-native/safe-host/run.mjs";

const saved = Array.from({ length: 100 }, (_, i) => ({
  id: `saved-${i}`, url: `https://download.example/${i}`, filename: `${i}.txt`, path: `/fixture/${i}.txt`,
  state: "finished", received: 1, total: 1, speed: 0, mimeType: "text/plain", profile: "",
}));
test("native download replay preserves saved list entries while safe user removal still works", () => {
  const text = source("native/SolaraKit/Sources/SolaraStore/ProfileActions.swift");
  const reconcile = source("native/SolaraKit/Sources/SolaraStore/DownloadReconciliation.swift");
  const production = ["public func upsertDownload(", "func trimDownloads(", "func insertDownload(", "public func removeDownload("]
    .map((signature) => declaration(text, signature)).join("\n");
  const [safe, normal] = runNative("DownloadRetention.swift", production + "\n" + declaration(reconcile, "func downloadWasRemoved("), [], true);
  const ids = saved.map((d) => d.id);
  assert.deepEqual(safe, { safe: true, replayed: ["engine-42", ...ids], removed: ["engine-42", ...ids.slice(1)] });
  assert.deepEqual(normal, { safe: false, replayed: ["engine-42", ...ids.slice(0, 99)], removed: ["engine-42", ...ids.slice(1, 99)] });
});
