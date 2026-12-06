import assert from "node:assert/strict";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import { dirname, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";
import ts from "typescript";

const src = fileURLToPath(new URL("../", import.meta.url));

test("the browser has no runtime dependency on historical workspace state", () => {
  const violations = [];
  for (const entry of readdirSync(src, { recursive: true, withFileTypes: true })) {
    if (!entry.isFile() || !/\.tsx?$/.test(entry.name)) continue;
    const path = resolve(entry.parentPath, entry.name);
    const local = relative(src, path);
    if (local.startsWith("test-native/") || local.startsWith("sync/fixtures/")) continue;
    const file = ts.createSourceFile(path, readFileSync(path, "utf8"), ts.ScriptTarget.Latest, true);
    function check(source) {
      if (!source || !ts.isStringLiteralLike(source)) return;
      const target = resolve(dirname(path), source.text).replace(/\.tsx?$/, "");
      if (/(?:^|\/)(?:test-fixtures|test-native|fixtures)\//.test(target)) {
        violations.push(`${local}: ${source.text}`);
      }
      if (target === resolve(src, "store/browser") || target === resolve(src, "store/replicaMode")) {
        violations.push(`${local}: ${source.text}`);
      }
    }
    function visit(node) {
      if (ts.isImportDeclaration(node) || ts.isExportDeclaration(node)) check(node.moduleSpecifier);
      if (ts.isCallExpression(node) &&
          (node.expression.kind === ts.SyntaxKind.ImportKeyword || node.expression.getText(file) === "require")) {
        check(node.arguments[0]);
      }
      ts.forEachChild(node, visit);
    }
    visit(file);
  }
  assert.equal(existsSync(resolve(src, "store/browser.ts")), false);
  assert.equal(existsSync(resolve(src, "store/replicaMode.ts")), false);
  assert.deepEqual(violations, []);
});
