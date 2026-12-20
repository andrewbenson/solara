import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";

const source = (name) => readFileSync(new URL(`../ios/${name}`, import.meta.url), "utf8");

const listed = (name) => {
  const text = source("PageCalls.swift");
  const list = text.slice(text.indexOf(`public static let ${name}`), text.indexOf("]", text.indexOf(`public static let ${name}`)));
  return new Set([...list.matchAll(/"(\w+)"/g)].map((m) => m[1]));
};
const dispatched = listed("methods");
const nativeOnly = listed("nativeOnlyMethods");

const methods = source("PageCalls.swift");
const cases = body => new Set([...body.matchAll(/^    case (.*?):/gm)].flatMap(match =>
  [...match[1].matchAll(/"(\w+)"/g)].map(item => item[1])));
const chrome = cases(methods.split("private static func engine(")[1].split("private static func webKit(")[0]);
const webKit = cases(methods.split("private static func webKit(")[1].split("\n}")[0]);

test("the Chrome dispatcher implements every listed method", () => {
  assert.deepEqual(chrome, dispatched);
});

test("credential answers are native-only", () => {
  assert.deepEqual([...nativeOnly].sort(), ["answerAutofillOffer", "answerPasswordOffer"]);
  for (const method of nativeOnly) assert.ok(chrome.has(method));
});

test("the WebKit dispatcher has no method missing from the list", () => {
  for (const method of webKit) assert.ok(dispatched.has(method), method);
});
