import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

for (const [name, probe] of [["swipe-capsule-test", /app\.probe\("input\.swipe"/], ["native-layout-default-test", /app\.probe\("window\.fixture"/]]) {
  test(`${name} uses native probes with React Native off`, () => {
    const source = readFileSync(new URL(`../../../scripts/${name}.mjs`, import.meta.url), "utf8");
    assert.doesNotMatch(source, /app\.eval\(|globalThis\.expo|SOLARA_REACT_NATIVE/);
    assert.match(source, probe);
  });
}
