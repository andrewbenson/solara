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
    if (name === "../../store/browser") return { useBrowser: { getState: () => ({ windows: {}, windowOrder: [], ui: {} }) } };
    if (name === "zustand") return { create: () => ({}) };
    return {};
  }, exports);

  assert.equal(await exports.requestCreateProfile("native-window", { name: "Work", shareWith: "default" }), "created");
  assert.deepEqual(calls, [["native-window", "Work", "default"]]);
});

test("profile dots follow the native window's ordered profiles without a mirror", () => {
  const dots = [{ id: "work", name: "Work" }, { id: "default", name: "Personal" }];
  const exports = {};
  const { outputText } = transpileModule(readFileSync(new URL("./ProfileDots.tsx", import.meta.url), "utf8"), {
    compilerOptions: { module: ModuleKind.CommonJS, jsx: JsxEmit.ReactJSX },
  });
  new Function("require", "exports", outputText)((name) => {
    if (name === "../layout/windowLayout") {
      return { useNativeWindowPreferences: (id, select) => select(id === "w" ? { profileId: "work", profileChrome: { dots } } : null) };
    }
    if (name === "react/jsx-runtime") return createRequire(import.meta.url)(name);
    if (name === "react-native") return { View: "View" };
    return {};
  }, exports);

  assert.equal(exports.useProfileDotsShown("w"), true);
  assert.equal(exports.useProfileDotsShown("closed"), false);
  const cells = exports.ProfileDots({ windowId: "w" }).props.children.props.children;
  assert.deepEqual(cells.map((cell) => [cell.key, cell.props.name, cell.props.selected]), [
    ["work", "Work", true], ["default", "Personal", false],
  ]);
});
