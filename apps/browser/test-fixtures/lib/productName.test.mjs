import assert from "node:assert/strict";
import { test } from "node:test";
const { appInfo } = await import("../test-native/index.ts");

appInfo.appName = "Solara";
appInfo.switchesURL = "https://stats.example.com/flags.json";
appInfo.updateFeedURL = "https://github.com/example/solara/releases/latest/download/appcast.xml";

const { PRODUCT, SERVICES } = await import("./productName.ts");

test("the archived product name matches the app identity", () => {
  assert.equal(PRODUCT, "Solara");
});

test("service copy names the servers this build talks to", () => {
  assert.deepEqual(SERVICES, { updateHost: "github.com", switchFile: "stats.example.com/flags.json" });
});

test("the product scheme recognizes its internal page URLs", async () => {
  const { APP_SCHEME } = await import("./productName.ts");
  const { internalPageOf } = await import("../components/pages/internalUrls.ts");
  const { urlForDisplay } = await import("@solara/core");
  assert.equal(APP_SCHEME, "solara");
  assert.equal(internalPageOf("solara://history?q=x"), "history");
  assert.equal(internalPageOf("solara://bookmarks"), "bookmarks");
  assert.equal(internalPageOf("SOLARA://Downloads/"), "downloads");
  assert.equal(internalPageOf("chrome://history"), null);
  assert.equal(internalPageOf("solara://version"), null);
  assert.equal(internalPageOf("https://solara.example/history"), null);
  assert.equal(urlForDisplay("chrome://version/"), "solara://version");
});
