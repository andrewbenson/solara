import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { runInThisContext } from "node:vm";

const ts = createRequire(import.meta.url)("typescript");

export async function startProfileConfirmation() {
  const { useBrowser } = await import("../../test-fixtures/workspace/legacyWorkspace.ts");
  const imports = {
    "@solara/shell": await import("@solara/shell"),
    "./bookmarks": await import("../../test-fixtures/workspace/bookmarks.ts"),
    "./bookmarkProjection": await import("../../test-fixtures/workspace/bookmarkProjection.ts"),
    "./model": await import("../../test-fixtures/workspace/model.ts"),
    "../../test-fixtures/test-native/workspaceFixture": await import("./workspaceFixture.ts"),
    "./settings": await import("../../test-fixtures/workspace/settings.ts"),
    "../../test-fixtures/store/nativeStore": { ...await import("../store/nativeStore.ts"), confirmNativeProfileDeletion: () => {} },
    "./tabs": await import("../../test-fixtures/workspace/tabs.ts"),
  };
  const path = new URL("../../test-fixtures/workspace/profiles.ts", import.meta.url);
  const source = ts.transpileModule(readFileSync(path, "utf8"), { compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022 } }).outputText;
  const module = { exports: {} };
  runInThisContext(`(function(exports, require) {${source}\n})`, { filename: path.pathname })(module.exports, (name) => {
    if (name in imports) return imports[name];
    throw new Error(`Unexpected profile deletion import ${name}`);
  });
  const slice = module.exports.createProfilesSlice(useBrowser.setState, useBrowser.getState, { subscribe: () => {} });
  useBrowser.setState({ deleteProfile: slice.deleteProfile });
}
