import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "../../..");
function tokens(source) {
  const pattern = /\/\/[^\n]*|\/\*[\s\S]*?\*\/|"""[\s\S]*?"""|"(?:\\[\s\S]|[^"\\])*"|'(?:\\[\s\S]|[^'\\])*'|^[ \t]*#(?:if|elseif|else|endif)\b[^\n]*|[A-Za-z_$][\w$]*|\?\.|&&|\|\||=>|[^\s]/gm;
  let line = 1;
  let end = 0;
  const result = [];
  for (const match of source.matchAll(pattern)) {
    line += source.slice(end, match.index).split("\n").length - 1;
    if (!match[0].startsWith("//") && !match[0].startsWith("/*")) result.push({ value: match[0].trim(), line });
    line += match[0].split("\n").length - 1;
    end = match.index + match[0].length;
  }
  return result;
}

function snapshotSeamTokens(source, debug) {
  const stack = [];
  return tokens(source).filter(({ value }) => {
    if (value.startsWith("#if ")) { stack.push(value.slice(4).trim() === "DEBUG" ? debug : true); return false; }
    if (value === "#endif") { stack.pop(); return false; }
    return stack.every(Boolean);
  }).map(({ value }) => value);
}

test("snapshot failure environment read and helper are Debug-only", () => {
  const source = readFileSync(resolve(root, "packages/store/ios/StoreModule.swift"), "utf8");
  for (const marker of ["debugSnapshotFailure", '\"SOLARA_TEST_STORE_SNAPSHOT_FAIL\"']) {
    assert.ok(snapshotSeamTokens(source, true).includes(marker), marker);
    assert.ok(!snapshotSeamTokens(source, false).includes(marker), `${marker} leaks to Release`);
    const unguarded = source.replace(/#if DEBUG|#endif/g, "");
    assert.ok(snapshotSeamTokens(unguarded, false).includes(marker), `${marker} regression detector`);
  }
});

test("dock recorder, bridge and snapshot are Debug-only", () => {
  const markers = new Map([
    ["native/SolaraKit/Sources/SolaraUI/WindowShell/DockAnimator.swift", ["devDockStep", "devDockVelocity"]],
    ["native/SolaraKit/Sources/SolaraUI/WindowShell/SidebarDock.swift", ["devDockTrace", "devDockPeekEnabled", "devTraceDock", "devRecordDock"]],
    ["packages/settings/ios/TopStrip/NativeTopStrip.swift", ['"dockTrace"', "devDockSnapshot"]],
  ]);
  for (const [file, names] of markers) {
    const source = readFileSync(resolve(root, file), "utf8");
    for (const name of names) {
      assert.ok(snapshotSeamTokens(source, true).includes(name), `${file}: ${name}`);
      assert.ok(!snapshotSeamTokens(source, false).includes(name), `${file}: ${name} leaks to Release`);
      assert.ok(snapshotSeamTokens(source.replace(/#if DEBUG|#endif/g, ""), false).includes(name), `${name} regression detector`);
    }
  }
});
