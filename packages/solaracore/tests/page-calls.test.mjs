import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

const source = (name) => readFileSync(new URL(`../ios/${name}`, import.meta.url), "utf8");

const viewFunctions = (name, view) => {
  const text = source(name);
  const body = text.slice(text.indexOf(`View(${view}.self)`));
  return new Set([...body.matchAll(/AsyncFunction\("(\w+)"\)/g)].map((m) => m[1]));
};

const listed = (name) => {
  const text = source("PageCalls.swift");
  const list = text.slice(text.indexOf(`public static let ${name}`), text.indexOf("]", text.indexOf(`public static let ${name}`)));
  return new Set([...list.matchAll(/"(\w+)"/g)].map((m) => m[1]));
};
const dispatched = listed("methods");
const nativeOnly = listed("nativeOnlyMethods");

test("pageCall dispatches every method of the Chrome page view, by the same names", () => {
  assert.deepEqual([...dispatched].filter((m) => !nativeOnly.has(m)).sort(), [...viewFunctions("CefModule.swift", "CefWebView")].sort());
});

test("credential answers are dispatched only for Swift: no page view exposes them and JS page calls refuse them", () => {
  assert.deepEqual([...nativeOnly].sort(), ["answerAutofillOffer", "answerPasswordOffer"]);
  for (const method of nativeOnly) {
    assert.ok(dispatched.has(method));
    assert.ok(!viewFunctions("CefModule.swift", "CefWebView").has(method));
    assert.ok(!viewFunctions("WebKitModule.swift", "WebKitTabView").has(method));
  }
  const reports = readFileSync(new URL("../../store/ios/RNPageReports.swift", import.meta.url), "utf8");
  const call = reports.slice(reports.indexOf("private static func call("));
  assert.ok(call.indexOf("PageCalls.nativeOnlyMethods.contains(method)") >= 0);
  assert.ok(call.indexOf("PageCalls.nativeOnlyMethods.contains(method)") < call.indexOf("PageCalls.run("));
});

test("the WebKit page view has no method the dispatcher lacks", () => {
  const missing = [...viewFunctions("WebKitModule.swift", "WebKitTabView")].filter((m) => !dispatched.has(m));
  assert.deepEqual(missing, []);
});
