import assert from "node:assert/strict";
import { test } from "node:test";
import { menuShown, onAppEvent } from "@solara/shell";
import { emitAppEvent, shellNativeModules } from "../test-native/shell.ts";

test("application events use one native subscription and keep JavaScript listeners independent", () => {
  const shell = shellNativeModules.SolaraShell;
  const add = shell.addListener;
  let subscriptions = 0;
  shell.addListener = (name, listener) => {
    if (name === "onAppEvent") subscriptions++;
    return add(name, listener);
  };
  const first = [];
  const second = [];
  const a = onAppEvent((event) => first.push([event.type, menuShown()]));
  const b = onAppEvent((event) => second.push([event.type, menuShown()]));
  try {
    emitAppEvent({ type: "nativeMenu", open: true });
    a.remove();
    emitAppEvent({ type: "nativeMenu", open: false });
    assert.equal(subscriptions, 0);
    assert.deepEqual(first, [["nativeMenu", true]]);
    assert.deepEqual(second, [["nativeMenu", true], ["nativeMenu", false]]);
  } finally {
    a.remove();
    b.remove();
    shell.addListener = add;
  }
});
