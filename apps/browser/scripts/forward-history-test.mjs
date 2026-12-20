import assert from "node:assert/strict";
import { createServer } from "node:http";
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { driverProbe } from "../../../scripts/lib/driver-b-probe.mjs";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const [appArg, lane = "pooled", checkOnly] = process.argv.slice(2);
assert.ok(appArg && lane === "pooled", "usage: forward-history-test.mjs <Debug app> [pooled]");
const scratch = mkdtempSync(join(tmpdir(), "ac-forward-history-"));
const rep = reporter(join(scratch, "driver.log"), { name: `forward-history-${lane}` });
let firstLoads = 0;
let movedLoads = 0;
let movingDocument;
let movingAsset;
const server = createServer((req, res) => {
  if (req.url === "/move-load") {
    movedLoads++;
    res.writeHead(200, { "content-type": "text/html", "cache-control": "no-store" });
    if (movedLoads === 1) {
      movingDocument = res;
      return res.write('<!doctype html><title>Moving load</title><link rel="icon" href="data:,">' + " ".repeat(4096));
    }
    return res.end('<!doctype html><title>New execution</title><link rel="icon" href="data:,">');
  }
  if (req.url === "/move-asset-ready") {
    res.writeHead(200, { "content-type": "image/svg+xml", "cache-control": "no-store" });
    return res.end('<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1"></svg>');
  }
  if (req.url === "/move-asset") {
    res.writeHead(200, { "content-type": "image/svg+xml", "content-length": "65536", "cache-control": "no-store" });
    res.write('<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1">' + " ".repeat(4096));
    movingAsset = res;
    return;
  }
  if (req.url === "/prewarm-load") {
    firstLoads++;
    res.writeHead(200, { "content-type": "text/html", "cache-control": "no-store" });
    return res.end('<!doctype html><title>Prewarm progress</title><link rel="icon" href="data:,"><img src="/prewarm-asset">');
  }
  if (req.url === "/prewarm-asset") {
    const timer = setTimeout(() => {
      res.writeHead(200, { "content-type": "image/svg+xml", "cache-control": "no-store" });
      res.end('<svg xmlns="http://www.w3.org/2000/svg" width="1" height="1"></svg>');
    }, 4000);
    res.on("close", () => clearTimeout(timer));
    return;
  }
  if (req.url === "/redirect") {
    res.writeHead(302, { location: "/first" });
    return res.end();
  }
  res.writeHead(200, { "content-type": "text/html" });
  res.end('<!doctype html><title>History fixture</title><link rel="icon" href="data:,">');
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const origin = `http://127.0.0.1:${server.address().port}`;
let app;
const call = (action, args) => driverProbe(app).call(action, args);
const state = async (tabId, entries = false) => {
  const [workspace, renderer] = await Promise.all([driverProbe(app).state(), call("forwardState", { tabId, entries })]);
  for (const entry of renderer.entries ?? []) {
    if (entry.url === "chrome://version/") entry.url = "solara://version/";
  }
  return { ...renderer, tab: workspace.tabs[tabId], live: workspace.live[tabId], active: workspace.windows.w1.activeTabIds.default };
};
async function until(label, sample, accept = Boolean) {
  const deadline = Date.now() + 15000;
  let last;
  while (Date.now() < deadline) {
    last = await sample();
    if (accept(last)) return last;
    await sleep(100);
  }
  throw new Error(`${label}: ${JSON.stringify(last)}`);
}
const current = (s) => s.entries?.find((entry) => entry.current)?.url;
async function waitForResponse(path, response) {
  const deadline = Date.now() + 15000;
  while (!response() && Date.now() < deadline) await sleep(50);
  const request = response();
  assert.ok(request, `no HTTP request for ${path}`);
  return request;
}
async function newPrewarmTab() {
  return (await call("placeholder")).id;
}

try {
  app = await launch(resolve(appArg), {
    data: join(scratch, "data"), onboarded: true, probe: true, fresh: true,
    session: session({
      windows: [{ id: "w1", frame: [80, 80, 1200, 800], activeTabIds: { default: "seed" } }],
      tabs: [{ id: "seed", url: `${origin}/seed` }],
      settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
    }),
    env: {
      SOLARA_NATIVE_SHELL: "1", SOLARA_NATIVE_WINDOW_LAYOUT: "1", SOLARA_SHELL_PANES: "1",
      SOLARA_TAB_POOL: "1", SOLARA_NATIVE_PAGES_POOL: "1",
    },
  });
  await app.waitForSnapshot({}, (s) => s.windows.some((w) => w.id === "w1" && w.chromeWindowNumber));
  for (const [name, start, first] of [
    ["renderer scheme", "chrome://version/", "solara://version/"],
    ["web URL", `${origin}/first`, `${origin}/first`],
    ["redirect", `${origin}/redirect`, `${origin}/first`],
  ]) {
    if (checkOnly && checkOnly !== name) continue;
    await rep.check(name, async () => {
      const { id } = await call("blankTab");
      await until("New Tab is active", () => state(id), (s) => s.active === id && s.tab?.url === "");
      await call("forwardNavigate", { tabId: id, url: start });
      await until("first document", () => state(id, true), (s) =>
        s.tab?.url === first && s.live?.isLoading === false && current(s) === first);
      const second = `${origin}/second-${encodeURIComponent(name)}`;
      await call("forwardNavigate", { tabId: id, url: second });
      const { entries } = await until("second document", () => state(id, true), (s) =>
        s.tab?.url === second && s.live?.canGoBack && s.live?.isLoading === false);
      const index = entries.findIndex((entry) => entry.current);
      assert.ok(index > 0);
      assert.equal(entries[0].url, first);
      await call("historyBackMenu", { tabId: id });
      const row = await until("New Tab history row", async () => {
        const snapshot = await app.snapshot();
        return snapshot.windows.find((w) => w.id === "w1")?.paneOverlays?.tabs?.[id]?.history?.controls?.["New Tab"];
      });
      await until("the history menu window", async () => (await app.snapshot()).windows.find((w) => w.id === "w1")?.chromeWindowNumber);
      const x = Math.round(row[0] + row[2] / 2), y = Math.round(row[1] + row[3] / 2);
      await driverProbe(app).move(x, y);
      await driverProbe(app).click(x, y);
      await until("New Tab covers the first history entry", () => state(id, true), (s) =>
        s.tab?.url === "" && s.kept === first && current(s) === first);
      await call("forward", { tabId: id });
      await until("Forward reveals the kept document", () => state(id, true), (s) =>
        s.tab?.url === first && s.kept === null && current(s) === first);
    });
  }
  if (!checkOnly || checkOnly === "progress") await rep.check("prewarmed renderer load survives Store adoption", async () => {
    const id = await newPrewarmTab();
    const url = `${origin}/prewarm-load`;
    const blank = await until("blank renderer mounted", () => state(id), (s) => s.tab?.url === "" && s.mounted);
    assert.equal(blank.progress, 0);
    await call("fixturePage", { tabId: id, method: "loadUrl", arguments: [url] });
    const { progress: partial } = await until("Store adopted one physical load with partial progress", () => state(id), (s) =>
      s.tab?.url === url && s.tab?.navigation?.url === url && s.progress > 0 && s.progress < 1);
    await until("the same load finished", () => state(id), (s) => s.tab?.url === url && !s.live?.isLoading && s.progress === 1);
    assert.equal(firstLoads, 1);
    return { partial, firstLoads };
  });
  if (!checkOnly || checkOnly === "move") await rep.check("first explicit same-URL navigation loads after a window move", async () => {
    const id = await newPrewarmTab();
    const url = `${origin}/move-load`;
    await until("blank renderer mounted", () => state(id), (s) => s.tab?.url === "" && s.mounted);
    await call("fixturePage", { tabId: id, method: "loadUrl", arguments: [url] });
    const first = await waitForResponse("/move-load", () => movingDocument);
    const before = await until("the adopted load is still progressing", () => state(id), (s) =>
      s.tab?.navigation?.url === url && s.browser && s.progress > 0 && s.progress < 1);
    const { id: destination } = await call("moveRenderer", { tabId: id });
    await until("the same renderer mounted in the destination", () => state(id), (s) =>
      s.tab?.windowId === destination && s.browser === before.browser && s.mounted);
    await call("pageProgressStart", { windowId: destination, tabId: id });
    first.end('<img src="/move-asset-ready"><img src="/move-asset">');
    const heldAsset = await waitForResponse("/move-asset", () => movingAsset);
    const running = await until("the first load is still running after the move", () => state(id), (s) =>
      s.progress > before.progress && s.live?.isLoading && s.browser === before.browser);
    const { seen } = await call("pageProgressEnd", { windowId: destination });
    assert.ok([running.progress, ...seen].some(value => value > before.progress && value < 1),
      `expected intermediate progress after the move, started at ${before.progress}, saw ${JSON.stringify(seen)}`);
    assert.equal(movedLoads, 1);
    assert.equal(heldAsset.destroyed, false);
    const prior = (await state(id)).tab.navigation.seq;
    await call("forwardNavigate", { tabId: id, url });
    await until("the first explicit navigation loaded on the same renderer", () => state(id), (s) =>
      s.tab?.navigation?.seq !== prior && s.tab?.title === "New execution" && s.browser === before.browser);
    assert.equal(movedLoads, 2);
    assert.equal(heldAsset.destroyed, true);
    return { browser: before.browser, movedLoads };
  });
} finally {
  if (app) await app.quit();
  server.closeAllConnections();
  server.close();
}
if (!rep.summary()) process.exitCode = 1;
