import { readFileSync } from "node:fs";
import { registerHooks, stripTypeScriptTypes } from "node:module";
import { fileURLToPath, pathToFileURL } from "node:url";

const root = process.env.SOLARA_REPO_ROOT ? pathToFileURL(`${process.env.SOLARA_REPO_ROOT}/`) : new URL("../../../", import.meta.url);
const modules = new Map([
  "apps/browser/test-fixtures/lib/bookmarks.ts",
  "apps/browser/test-fixtures/lib/bookmarkWriter.ts",
  "apps/browser/test-fixtures/store/bookmarks.ts",
  "apps/browser/test-fixtures/sync/adapters.ts",
  "apps/browser/test-fixtures/modules/settings/index.ts",
  "apps/browser/test-fixtures/store/bookmarkProjection.ts",
].map(path => [new URL(path, root).href, new URL(`legacy-bookmarks/${path.replace("apps/browser/test-fixtures/modules/settings/", "packages/settings/src/").replace("apps/browser/test-fixtures/", "apps/browser/src/")}`, import.meta.url)]));
const archived = new URL("apps/browser/test-fixtures/workspace/", root);
const legacyWorkspace = new Map([
  ["browser", "legacyWorkspace"],
  ["bookmarks", "bookmarks"],
  ["bookmarkProjection", "bookmarkProjection"],
  ["history", "history"],
  ["model", "model"],
  ["profiles", "profiles"],
  ["safeLibraryEdits", "safeLibraryEdits"],
  ["settings", "settings"],
]);
registerHooks({
  resolve(specifier, context, next) {
    if (modules.has(specifier)) return { url: specifier, shortCircuit: true };
    const parent = context.parentURL;
    if (parent && specifier.startsWith(".")) {
      const path = specifier.endsWith(".ts") ? specifier : `${specifier}.ts`;
      const target = new URL(path, parent);
      if (target.href.startsWith(archived.href)) {
        const name = target.pathname.split("/").at(-1);
        const source = name === "bookmarkReader.ts" ? "lib/bookmarks.ts" :
          name === "bookmarks.ts" || name === "bookmarkProjection.ts" ? `store/${name}` : null;
        if (source) return { url: new URL(`apps/browser/test-fixtures/${source}`, root).href, shortCircuit: true };
      }
      if (modules.has(parent)) {
        if (modules.has(target.href)) return { url: target.href, shortCircuit: true };
        const name = target.pathname.split("/").at(-1).slice(0, -3);
        const replacement = legacyWorkspace.get(name);
        if (replacement && target.pathname.includes("/test-fixtures/store/")) {
          return next(fileURLToPath(new URL(`${replacement}.ts`, archived)), context);
        }
      }
    }
    return next(specifier, context);
  },
  load(url, context, next) {
    const snapshot = modules.get(url);
    if (snapshot) return { format: "module", source: stripTypeScriptTypes(readFileSync(snapshot, "utf8").replace(/^export \* from "\.\/(newTab|hosted|omnibox|pages|prompt|toolbar)";$/gm, "")), shortCircuit: true };
    return next(url, context);
  },
});
