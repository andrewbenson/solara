import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { test } from "node:test";
import { runInNewContext } from "node:vm";

const { transpileModule } = createRequire(import.meta.url)("typescript");
const native = readFileSync(new URL("./native.ts", import.meta.url), "utf8");
const harness = readFileSync(new URL("./devHarness.ts", import.meta.url), "utf8");

test("JavaScript reads the native quit state and never drives termination", () => {
  assert.doesNotMatch(native, /willQuit|replyToTerminate|flushPersistence|flushBookmarkJournal/);
  const getter = native.slice(native.indexOf("export const isQuitting"), native.indexOf("export function startNativeSync")).replace("export ", "");
  let generation = 0;
  const isQuitting = runInNewContext(getter + "\nisQuitting;", { quitGeneration: () => generation });
  assert.equal(isQuitting(), false);
  generation = 1;
  assert.equal(isQuitting(), true);
  generation = -1;
  assert.equal(isQuitting(), false);
});

for (const dev of [false, true]) test(`persistence probes remain lazy with dev ${dev}`, () => {
  const required = [];
  const ac = {};
  const property = harness.slice(harness.indexOf('  if (__DEV__) Object.defineProperty(ac, "persistence"'), harness.indexOf("  (globalThis as"));
  runInNewContext(transpileModule(property, { compilerOptions: { target: 9 } }).outputText, {
    __DEV__: dev, ac, require: (name) => { required.push(name); return {}; },
  });
  assert.deepEqual(required, []);
  assert.equal(Object.hasOwn(ac, "persistence"), dev);
  if (dev) {
    void ac.persistence;
    assert.deepEqual(required, ["./persist", "./persistLatch", "./devRefusalChecks", "../store/nativeStore", "../components/onboarding/state", "../sync/engine"]);
  }
});
