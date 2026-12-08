import assert from "node:assert/strict";
import { once } from "node:events";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { pageProbe } from "../../../scripts/lib/page-probe.mjs";

const [appPath, ...args] = process.argv.slice(2);
if (!appPath) {
  console.error("usage: node newtab-mark-loading-test.mjs <Debug Solara.app> [--keep-data]");
  process.exit(2);
}

const scratch = mkdtempSync(join(tmpdir(), "ac-newtab-marks-"));
const rep = reporter(join(scratch, "test.log"), { name: "newtab-mark-loading-test" });
const pending = new Set();
const image = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jPn0AAAAASUVORK5CYII=", "base64");
let holdMarks = true;
const sendImage = (response) => {
  response.writeHead(200, { "content-type": "image/png" });
  response.end(image);
};
const server = createServer((req, res) => {
  if (/\/ntp-mark[^/?]*\.png(?:\?|$)/.test(req.url)) {
    if (!holdMarks) return sendImage(res);
    pending.add(res);
    res.on("close", () => pending.delete(res));
    server.emit("mark-request");
    return;
  }
  res.writeHead(404).end();
});
const releaseMarks = () => {
  holdMarks = false;
  for (const response of pending) sendImage(response);
  pending.clear();
};

let app;
try {
  server.listen(0, "127.0.0.1");
  await once(server, "listening");
  app = await launch(appPath, {
    data: join(scratch, "data"),
    onboarded: true,
    session: session({ tabs: [{ id: "t1", url: "data:text/html,<title>Before New Tab</title>" }] }),
  });
  await rep.check("native snapshot responds while the New Tab mark response is held", async () => {
    try {
      const requested = once(server, "mark-request", { signal: AbortSignal.timeout(10000) });
      const driver = pageProbe(app);
      await driver.openNewTab("w1");
      const url = `http://127.0.0.1:${server.address().port}/ntp-mark.png`;
      await Promise.all([requested, (async () => {
        for (const end = Date.now() + 10000; Date.now() < end; await sleep(100)) {
          if ((await driver.run("markFixture", { windowId: "w1", url })).ok) return;
        }
        throw new Error("the native New Tab mark fixture was not installed");
      })()]);
      assert.ok(pending.size > 0, "the mark fetch is in flight");
      const state = await app.snapshot({ fields: ["windows.tabIds"] }, { timeout: 1000 });
      assert.ok(pending.size > 0, "the snapshot arrived before the mark response");
      assert.ok(state.consistent);
      assert.ok(state.windows.some((window) => window.id === "w1"));
    } finally {
      releaseMarks();
    }
  });
} finally {
  releaseMarks();
  await app?.quit({ graceful: false });
  server.closeAllConnections();
  if (server.listening) await new Promise((done) => server.close(done));
  if (!args.includes("--keep-data")) rmSync(scratch, { recursive: true, force: true });
}
process.exit(rep.summary() ? 0 : 1);
