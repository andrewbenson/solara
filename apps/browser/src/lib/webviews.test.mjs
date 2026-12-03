import assert from "node:assert/strict";
import { test } from "node:test";
import { webviewMount, webviewRef, webviews } from "./webviews.ts";

test("a temporary Peek ref cannot replace or unregister the promoted page", () => {
  const temporary = webviewRef("peek", true);
  const destination = webviewRef("peek");
  const outgoing = {};
  const incoming = {};
  temporary(outgoing);
  assert.equal(webviews.get("peek"), outgoing);

  destination(incoming);
  const incomingMount = webviewMount("peek");
  temporary(null);
  temporary({});
  temporary(null);

  assert.equal(webviews.get("peek"), incoming);
  assert.equal(webviewMount("peek"), incomingMount);
  destination(null);
  assert.equal(webviews.has("peek"), false);
});
