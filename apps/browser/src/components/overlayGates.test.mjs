import assert from "node:assert/strict";
import { test } from "node:test";
const { pillPresence } = await import("./overlayGates.ts");

test("the cli pill mounts nothing while hidden and gone", () => {
  assert.deepEqual(pillPresence(false, false, false), { mounted: false, shown: false });
});

test("the cli pill mounts the moment it is shown, and reveals on the next frame", () => {
  assert.deepEqual(pillPresence(false, false, true), { mounted: true, shown: false });
  assert.deepEqual(pillPresence(true, true, true), { mounted: true, shown: true });
});

test("the cli pill stays mounted through its 250 ms hide, then unmounts", () => {
  assert.deepEqual(pillPresence(true, false, false), { mounted: true, shown: false });
  assert.deepEqual(pillPresence(false, false, false), { mounted: false, shown: false });
});
