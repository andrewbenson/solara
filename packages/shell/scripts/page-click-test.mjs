import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { join, resolve } from "node:path";
import { launch, session, sleep } from "../../../scripts/lib/instance.mjs";

const [binary, scratch] = process.argv.slice(2);
const dir = mkdtempSync(join(resolve(scratch), "page-click-"));
const library = join(dir, "probe.dylib");
const log = join(dir, "positions");
writeFileSync(log, "");
execFileSync("xcrun", ["clang", "-fobjc-arc", "-dynamiclib", "-framework", "AppKit", "-framework", "QuartzCore",
  "-o", library, join(import.meta.dirname, "page-click-probe.m")], { timeout: 60000 });
const server = createServer((request, response) => {
  response.setHeader("Content-Type", "text/html");
  response.end(`<!doctype html><button id="target" style="position:absolute;left:340px;top:104px;width:60px;height:14px"></button>
    <script>window.hits=[];addEventListener("mousedown", e => hits.push([e.target.id,e.clientX,e.clientY]))</script>`);
});
let app;
await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
try {
  const url = `http://127.0.0.1:${server.address().port}/target`;
  app = await launch(binary, { data: join(dir, "data"), probe: true, onboarded: true,
    session: session({ settings: { tabLayout: "sidebar", addressBar: "toolbar" }, tabs: [{ id: "a", url }] }),
    env: { DYLD_INSERT_LIBRARIES: library, SOLARA_CLICK_LOG: log } });
  const page = await app.page(url);
  try {
    for (const end = Date.now() + 15000; Date.now() < end && !await page.eval("!!window.hits");) await sleep(50);
    assert.deepEqual(await page.eval("hits = []; [target.offsetLeft, target.offsetTop, target.offsetWidth, target.offsetHeight]"), [340, 104, 60, 14]);
    writeFileSync(log, "");
    async function expectClick(count) {
      for (const end = Date.now() + 5000; Date.now() < end; await sleep(30)) {
        const received = await page.eval("hits.length");
        if (received === count) return;
        assert.ok(received < count, `unexpected extra click at step ${count}`);
      }
      assert.fail(`no click for transition ${count}`);
    }
    for (let i = 0; i < 24; i++) {
      await app.probe("layout.fixture", { action: "settings", windowId: "w1", settings: { addressBar: i % 2 ? "toolbar" : "sidebar" } });
      await expectClick(i + 1);
    }
    await app.probe("layout.fixture", { action: "settings", windowId: "w1", settings: { addressBar: "sidebar" } });
    await expectClick(25);
    for (let i = 0; i < 12; i++) {
      await app.probe("layout.fixture", { action: "toggleSidebar", windowId: "w1" });
      await expectClick(i + 26);
      await sleep(450);
    }
    const hits = await page.eval("hits");
    const positions = readFileSync(log, "utf8").trim().split("\n");
    console.log({ positions, hits });
    assert.equal(positions.length, 37);
    assert.equal(hits.length, 37);
    for (const hit of hits.slice(0, 25)) assert.deepEqual(hit, ["target", 370, 111]);
    for (const [id, x, y] of hits.slice(25)) {
      assert.equal(id, "target");
      assert.ok(Math.abs(x - 370) <= 1);
      assert.equal(y, 111);
    }
    writeFileSync(log + ".band", "");
    for (const target of ["a", "", "a", ""]) {
      const before = await page.eval("hits.length");
      const bar = await app.probe("driver.b", { action: "mediaCapture", windowId: "w1", operation: "bar", tabId: "a", target });
      assert.equal(bar.ok, true);
      await sleep(600);
      const count = readFileSync(log, "utf8").trim().split("\n").length;
      assert.ok(count > before, "no sharing bar movement sampled");
      await expectClick(count);
    }
    const bandHits = await page.eval("hits.slice(37)");
    console.log({ bandHits });
    for (const [id, x, y] of bandHits) {
      assert.equal(id, "target");
      assert.equal(x, 370);
      assert.ok(Math.abs(y - 111) <= 1);
    }
  } finally {
    page.close();
  }
} finally {
  server.close();
  await app?.quit();
}
