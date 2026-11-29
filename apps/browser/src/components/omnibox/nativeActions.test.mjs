import assert from "node:assert/strict";
import { test } from "node:test";

globalThis.__DEV__ = true;
const { omniboxActionDriver, recordOmniboxFallback } = await import("./nativeActions.ts");

test("a leaked native action callback is visible without any JavaScript execution", () => {
  omniboxActionDriver.disableJS(true);
  omniboxActionDriver.reset();
  recordOmniboxFallback("open", { nativeActions: true });
  recordOmniboxFallback("switch", { nativeActions: false });
  assert.deepEqual(omniboxActionDriver.state(), { disabled: true, received: { switch: 1 }, executed: {} });
});
