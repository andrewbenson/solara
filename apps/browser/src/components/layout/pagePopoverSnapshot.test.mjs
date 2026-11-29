import assert from "node:assert/strict";
import { test } from "node:test";
import { setPopover, usePages } from "./pageState.ts";

test("the native popover event and reply apply one store update per change", () => {
  const updates = [];
  const stop = usePages.subscribe((state) => updates.push(state.popover));
  try {
    setPopover("page", null);
    setPopover("page", "siteControls");
    setPopover("page", "siteControls");
    setPopover("page", null);
    setPopover("page", null);
    assert.deepEqual(updates, [{ page: "siteControls" }, {}]);
  } finally {
    stop();
    setPopover("page", null);
  }
});
