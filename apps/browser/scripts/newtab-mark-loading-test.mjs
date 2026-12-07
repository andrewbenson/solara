import assert from "node:assert/strict";
import { once } from "node:events";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer, request } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { launchWithReactNative as launch, reporter, session } from "../../../scripts/lib/instance.mjs";

const [appPath, ...args] = process.argv.slice(2);
if (!appPath) {
  console.error("usage: node newtab-mark-loading-test.mjs <Debug Solara.app> [--keep-data]");
  process.exit(2);
}

const scratch = mkdtempSync(join(tmpdir(), "ac-newtab-marks-"));
const rep = reporter(join(scratch, "test.log"), { name: "newtab-mark-loading-test" });
const metroPort = Number(process.env.METRO_PORT ?? 8081);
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
  const upstream = request({ host: "127.0.0.1", port: metroPort, path: req.url, method: req.method, headers: req.headers }, (response) => {
    res.writeHead(response.statusCode, response.headers);
    response.pipe(res);
  });
  upstream.on("error", () => res.destroy());
  req.pipe(upstream);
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
    metroPort: server.address().port,
    onboarded: true,
    session: session({ tabs: [{ id: "t1", url: "data:text/html,<title>Before New Tab</title>" }] }),
  });
  await rep.check("native snapshot responds while the New Tab mark response is held", async () => {
    try {
      const requested = once(server, "mark-request", { signal: AbortSignal.timeout(10000) });
      await Promise.all([requested, app.eval('return ac.store.getState().newTab("w1", { newTabCommand: true });')]);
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
