import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, session, sleep } from "../../../scripts/lib/instance.mjs";

const [bundle] = process.argv.slice(2);
assert.ok(bundle, "usage: node launch-favicon-relaunch-test.mjs <Debug Solara.app>");
const scratch = mkdtempSync(join(tmpdir(), "ac-launch-favicon-"));
const data = join(scratch, "data");
const png = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGMwzVz9HwAEaQJJI2pJAAAAAABJRU5ErkJggg==";
const server = createServer((req, res) => {
  if (req.url === "/favicon.ico") res.writeHead(404).end();
  else res.setHeader("content-type", "text/html").end("<title>Launch favicon</title>");
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const base = `http://127.0.0.1:${server.address().port}`;
const existing = base + "/page-1";
const added = base + "/page-241";
const pages = Object.fromEntries(Array.from({ length: 241 }, (_, index) => [`${base}/page-${index + 1}`, 0]));
const look = { version: 2, themes: [], favicons: { images: [png], profiles: { "": { pages, srcs: {} } }, themes: {} } };
const start = (opts = {}) => launch(resolve(bundle), {
  data, onboarded: true, probe: true, keepData: true, ready: false, ...opts,
});
const icon = async (app, url) => {
  const deadline = Date.now() + 10000;
  while (Date.now() < deadline) {
    const { uri } = await app.probe("window.fixture", { action: "favicon", url }).catch((error) => {
      if (error.code === "notReady") return {};
      throw error;
    });
    if (uri) return uri;
    await sleep(80);
  }
  return null;
};
let app;
let passed = false;
try {
  app = await start({
    fresh: true,
    files: { "launch-look.json": look },
    session: session({ tabs: [{ id: "a", url: existing }, { id: "b", url: added }], settings: { warnBeforeQuitting: false } }),
  });
  assert.equal(await icon(app, existing), png, "page 241 invalidated the original launch favicon");
  assert.equal(await icon(app, added), png);
  assert.equal((await app.quit()).how, "quit");
  const saved = JSON.parse(readFileSync(join(data, "launch-look.json"), "utf8")).favicons;
  assert.deepEqual(Object.keys(saved.profiles[""].pages).sort(), [existing, added].sort());
  assert.deepEqual(saved.images, [png]);

  app = await start();
  assert.equal(await icon(app, existing), png, "the original favicon disappeared after the launch-look rewrite");
  assert.equal(await icon(app, added), png);
  assert.equal((await app.quit()).how, "quit");
  console.log("PASS relaunch reads an existing favicon and the added alias, before and after compacting the seed");
  passed = true;
} finally {
  if (app?.alive) await app.quit();
  server.closeAllConnections();
  server.close();
  if (passed) rmSync(scratch, { recursive: true, force: true });
  else console.error(`Launch favicon fixtures kept at ${scratch}`);
}
