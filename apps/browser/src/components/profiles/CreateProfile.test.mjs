import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { test } from "node:test";

const { transpileModule, ModuleKind, JsxEmit } = createRequire(import.meta.url)("typescript");
const source = readFileSync(new URL("./CreateProfile.tsx", import.meta.url), "utf8");

test("profile creation presents against the native window even without a mirror", async () => {
  const calls = [];
  const exports = {};
  const { outputText } = transpileModule(source, { compilerOptions: { module: ModuleKind.CommonJS, jsx: JsxEmit.ReactJSX } });
  new Function("require", "exports", outputText)((name) => {
    if (name === "@solara/settings") {
      return { requestNativeProfileCreation: async (...args) => { calls.push(args); return "created"; } };
    }
    if (name === "../../../test-fixtures/workspace/legacyWorkspace") return { useBrowser: { getState: () => ({ windows: {}, windowOrder: [], ui: {} }) } };
    if (name === "zustand") return { create: () => ({}) };
    return {};
  }, exports);

  assert.equal(await exports.requestCreateProfile("native-window", { name: "Work", shareWith: "default" }), "created");
  assert.deepEqual(calls, [["native-window", "Work", "default"]]);
});
