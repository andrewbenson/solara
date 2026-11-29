import assert from "node:assert/strict";
import { test } from "node:test";
import { sampleShortcutHandoff } from "./shortcut-handoff-timing.mjs";

test("a late post is measured again without relaxing the requested gap", async () => {
  const attempts = [
    { held: 53.9, inDestination: true, inPage: "" },
    { held: 24, inDestination: true, inPage: "" },
  ];
  const discarded = [];
  const result = await sampleShortcutHandoff(20, "paste", async () => attempts.shift(), ({ held }) => discarded.push(held));
  assert.deepEqual(discarded, [53.9]);
  assert.deepEqual(result, { held: 24, inDestination: true, inPage: "", passed: true });
});

test("a paste that reaches the page is a failure even when the posts ran late", async () => {
  let samples = 0;
  const result = await sampleShortcutHandoff(20, "paste", async () => {
    samples++;
    return { held: 53.9, inDestination: true, inPage: "paste" };
  });
  assert.equal(samples, 1);
  assert.equal(result.passed, false);
});

test("posting late every time fails after three attempts", async () => {
  let samples = 0;
  const result = await sampleShortcutHandoff(20, "paste", async () => {
    samples++;
    return { held: 50, inDestination: true, inPage: "" };
  });
  assert.equal(samples, 3);
  assert.equal(result.passed, false);
});
