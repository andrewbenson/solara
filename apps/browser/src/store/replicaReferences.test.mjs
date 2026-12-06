import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { dirname, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";
import ts from "typescript";

const src = fileURLToPath(new URL("../", import.meta.url));
const browser = resolve(src, "store/browser");

function replicaReferences(path) {
  const file = ts.createSourceFile(path, readFileSync(path, "utf8"), ts.ScriptTarget.Latest, true);
  const references = new Set();
  function visit(node) {
    if ((ts.isImportDeclaration(node) || ts.isExportDeclaration(node)) && node.moduleSpecifier) {
      const source = node.moduleSpecifier;
      if (ts.isStringLiteral(source) && resolve(dirname(path), source.text.replace(/\.tsx?$/, "")) === browser) {
        if (ts.isImportDeclaration(node)) {
          const clause = node.importClause;
          if (!clause) references.add("side effect");
          else if (!clause.isTypeOnly) {
            if (clause.name || (clause.namedBindings && ts.isNamespaceImport(clause.namedBindings))) references.add("*");
            if (clause.namedBindings && ts.isNamedImports(clause.namedBindings)) {
              for (const binding of clause.namedBindings.elements) {
                if (!binding.isTypeOnly) references.add((binding.propertyName ?? binding.name).text);
              }
            }
          }
        } else if (!node.isTypeOnly) references.add("export");
      }
    }
    if (ts.isCallExpression(node) && (node.expression.kind === ts.SyntaxKind.ImportKeyword ||
        ts.isIdentifier(node.expression) && node.expression.text === "require")) {
      const [source] = node.arguments;
      if (source && ts.isStringLiteralLike(source) && resolve(dirname(path), source.text.replace(/\.tsx?$/, "")) === browser)
        references.add("dynamic");
    }
    ts.forEachChild(node, visit);
  }
  visit(file);
  return [...references].filter((name) => name !== "batchStoreUpdates").sort();
}

test("runtime imports of the workspace replica stay within the audited compatibility entry points", () => {
  const actual = [];
  for (const file of readdirSync(src, { recursive: true, withFileTypes: true })) {
    if (!file.isFile() || !/\.tsx?$/.test(file.name)) continue;
    const path = resolve(file.parentPath, file.name);
    const names = replicaReferences(path);
    if (names.length) actual.push(`${relative(src, path)} ${names.join(" ")}`);
  }
  assert.deepEqual(actual.sort(), [
    "components/InlinePage.tsx useBrowser",
    "components/layout/history.ts useBrowser",
    "components/layout/pageState.ts useBrowser",
    "components/onboarding/state.ts useBrowser",
    "components/pageEvents.ts useBrowser",
    "lib/bookmarks.ts useBrowser",
    "lib/devHarness.ts useBrowser",
    "lib/devRefusalChecks.ts useBrowser",
    "lib/engineSignIn.ts useBrowser",
    "lib/focusHandoff.ts useBrowser",
    "lib/history.ts useBrowser",
    "lib/launchLook.ts useBrowser",
    "lib/lazyProfiles.ts useBrowser",
    "lib/nativeEvents.ts dynamic",
    "lib/perfMarks.ts useBrowser",
    "lib/persist.ts useBrowser",
    "main.tsx setStoreBatching useBrowser",
    "store/hooks.ts useBrowser",
    "store/pinOrderChoices.ts useBrowser",
    "store/sidebarRail.ts useBrowser",
    "store/tabWatch.ts useBrowser",
    "store/workspaceCommands.ts useBrowser",
    "store/workspaceReads.ts useBrowser",
    "sync/adapters.ts useBrowser",
    "sync/commandJournal.ts useBrowser",
    "sync/engine.ts useBrowser",
    "sync/fixtures/pinned-v0.2.38.ts useBrowser",
    "sync/fixtures/pinned-v0.2.40.ts useBrowser",
    "sync/pinned.ts useBrowser",
  ]);
});
