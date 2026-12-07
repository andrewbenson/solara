import assert from "node:assert/strict";
import { createServer } from "node:http";
import { mkdtempSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { jsLiteral } from "../../../scripts/lib/evalArgs.mjs";
import { launchWithReactNative as launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const [appArg, lane = "pooled", checkOnly] = process.argv.slice(2);
assert.ok(appArg && ["pooled", "inline"].includes(lane), "usage: forward-history-test.mjs <Debug app> [pooled|inline]");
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
const run = (body) => app.eval(`
  const S = ac.store.getState;
  const M = expo.modules.SolaraStoreAdapter;
  const tab = (id) => S().tabs[id];
  const page = (id) => ac.webviews.get(id);
  const browser = (id) => Number(Object.entries(ac.pageState.getState().browsers).find(([, tabId]) => tabId === id)?.[0] ?? 0);
  const progress = (id) => typeof M.devLoadProgress === "function"
    ? M.devLoadProgress(id) : Promise.resolve(ac.pageProgress.pageProgressOf(id));
  const kept = (id) => typeof M.forwardOverlay === "function"
    ? JSON.parse(M.forwardOverlay(id) ?? "null")
    : ac.pageState.getState().pages[id]?.newTabShown ?? null;
  ${body}
`, { timeout: 12000 });
async function until(label, body, details) {
  const deadline = Date.now() + 15000;
  let last;
  while (Date.now() < deadline) {
    last = await run(body).catch((error) => ({ error: error.message }));
    if (last && !last.error) return last;
    await sleep(100);
  }
  const context = details ? await run(details).catch((error) => ({ error: error.message })) : last;
  throw new Error(`${label}: ${JSON.stringify(context)}`);
}
async function waitForResponse(path, response) {
  const deadline = Date.now() + 15000;
  while (!response() && Date.now() < deadline) await sleep(50);
  const request = response();
  assert.ok(request, `no HTTP request for ${path}`);
  return request;
}
async function newPrewarmTab() {
  if (lane === "inline") await until("the inline prewarm capability is ready", "return ac.preload.newTabPrewarmOn();");
  return jsLiteral(await run(`return S().newTab("w1", { newTabCommand: ${lane === "pooled"} });`));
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
      SOLARA_TAB_POOL: lane === "pooled" ? "1" : "0", SOLARA_NATIVE_PAGES_POOL: lane === "pooled" ? "1" : "0",
    },
  });
  for (const [name, start, first] of [
    ["renderer scheme", "chrome://version/", "solara://version/"],
    ["web URL", `${origin}/first`, `${origin}/first`],
    ["redirect", `${origin}/redirect`, `${origin}/first`],
  ]) {
    if (checkOnly && checkOnly !== name) continue;
    await rep.check(name, async () => {
      const id = jsLiteral(await run('return S().newTab("w1");'));
      await until("New Tab is active", `return S().windows.w1.activeTabIds.default === ${id} && tab(${id})?.url === "";`);
      await run(`S().navigate(${id}, ${jsLiteral(start)}, { userInitiated: true }); return true;`);
      await until("first document", `return page(${id})?.navigationEntries().then((entries) =>
        tab(${id})?.url === ${jsLiteral(first)} && S().live[${id}]?.isLoading === false &&
        entries.find((entry) => entry.current)?.url === ${jsLiteral(first)});`);
      const second = `${origin}/second-${encodeURIComponent(name)}`;
      await run(`S().navigate(${id}, ${jsLiteral(second)}, { userInitiated: true }); return true;`);
      await until("second document", `return tab(${id})?.url === ${jsLiteral(second)} && S().live[${id}]?.canGoBack && S().live[${id}]?.isLoading === false;`,
        `return page(${id}).navigationEntries().then((entries) => ({
          url: tab(${id})?.url, navigation: tab(${id})?.navigation?.url,
          isLoading: S().live[${id}]?.isLoading, canGoBack: S().live[${id}]?.canGoBack,
          entries: entries.map(({ url, current }) => ({ url, current }))
        }));`);
      const entries = await run(`return page(${id}).navigationEntries();`);
      const index = entries.findIndex((entry) => entry.current);
      assert.ok(index > 0);
      assert.equal(entries[0].url, first);
      await run(`return acSwipe.history.open(${id}, -1).then(() => true);`);
      const row = await until("New Tab history row", `return expo.modules.SolaraMedia.describePaneOverlays("w1")
        .then(JSON.parse).then((state) => state.tabs?.[${id}]?.history?.controls?.["New Tab"] ?? null);`);
      const number = await until("the history menu window", `return expo.modules.SolaraCEF.chromeWindows()
        .then((windows) => windows.find((window) => window.visible)?.window ?? null);`);
      const point = [Math.round(row[0] + row[2] / 2), Math.round(row[1] + row[3] / 2)].join(",");
      await run(`const C = expo.modules.SolaraCEF;
        const pause = () => new Promise((done) => setTimeout(done, 60));
        return C.devWindow(${number}, ${jsLiteral(`mouse:moved:${point}`)}).then(pause)
          .then(() => C.devWindow(${number}, ${jsLiteral(`mouse:down:${point}`)})).then(pause)
          .then(() => C.devWindow(${number}, ${jsLiteral(`mouse:up:${point}`)}));`);
      await until("New Tab covers the first history entry", `return page(${id}).navigationEntries().then((entries) =>
        tab(${id})?.url === "" && kept(${id})?.url === ${jsLiteral(first)} && entries.find((entry) => entry.current)?.url === ${jsLiteral(first)});`,
        `return page(${id}).navigationEntries().then((entries) => ({
          url: tab(${id})?.url, kept: kept(${id})?.url ?? null, renderer: entries.find((entry) => entry.current)?.url,
          fromNewTab: ac.pageState.getState().pages[${id}]?.wasNewTab ?? false,
          backToNewTab: ac.pageState.getState().pages[${id}]?.backToNewTab ?? false
        }));`);
      await run(`return expo.modules.SolaraApp.devWorkspaceMenuCommand("w1", "forward", JSON.stringify({ tabId: ${id} }));`);
      await until("Forward reveals the kept document", `return page(${id}).navigationEntries().then((entries) =>
        tab(${id})?.url === ${jsLiteral(first)} && kept(${id}) === null && entries.find((entry) => entry.current)?.url === ${jsLiteral(first)});`);
    });
  }
  if (!checkOnly || checkOnly === "progress") await rep.check("prewarmed renderer load survives Store adoption", async () => {
    const id = await newPrewarmTab();
    const url = jsLiteral(`${origin}/prewarm-load`);
    await until("blank renderer mounted", `return tab(${id})?.url === "" && !!page(${id});`, `return {
      url: tab(${id})?.url, mounted: !!page(${id}), placeholder: tab(${id})?.newTabPlaceholder ?? false
    };`);
    assert.equal(await run(`return progress(${id});`), 0);
    await run(`return page(${id}).loadUrl(${url}).then(() => true);`);
    const partial = await until("Store adopted one physical load with partial progress", `return progress(${id}).then((value) =>
      tab(${id})?.url === ${url} && tab(${id})?.navigation?.url === ${url} && value > 0 && value < 1 ? value : null);`);
    await until("the same load finished", `return progress(${id}).then((value) =>
      tab(${id})?.url === ${url} && !S().live[${id}]?.isLoading && value === 1);`);
    assert.equal(firstLoads, 1);
    return { partial, firstLoads };
  });
  if (lane === "inline" && (!checkOnly || checkOnly === "move")) await rep.check("first explicit same-URL navigation loads after an inline move", async () => {
    const id = await newPrewarmTab();
    const url = jsLiteral(`${origin}/move-load`);
    await until("blank renderer mounted", `return tab(${id})?.url === "" && !!page(${id});`);
    await run(`return page(${id}).loadUrl(${url}).then(() => true);`);
    const first = await waitForResponse("/move-load", () => movingDocument);
    const before = await until("the adopted load is still progressing", `return progress(${id}).then((value) =>
      tab(${id})?.navigation?.url === ${url} && browser(${id}) && value > 0 && value < 1 ? { browser: browser(${id}), value } : null);`);
    const destination = await run(`return S().moveTabsToWindow([${id}], null);`);
    await until("the same renderer mounted in the destination", `return tab(${id})?.windowId === ${jsLiteral(destination)}
      && browser(${id}) === ${before.browser} && !!page(${id});`);
    first.end('<img src="/move-asset-ready"><img src="/move-asset">');
    const heldAsset = await waitForResponse("/move-asset", () => movingAsset);
    await until("the first load is still running after the move", `return progress(${id}).then((value) =>
      value > ${before.value} && value < 1 && browser(${id}) === ${before.browser} ? value : null);`);
    assert.equal(movedLoads, 1);
    assert.equal(heldAsset.destroyed, false);
    const prior = await run(`return tab(${id}).navigation.seq;`);
    await run(`S().navigate(${id}, ${url}, { userInitiated: true }); return true;`);
    await until("the first explicit navigation loaded on the same renderer", `return tab(${id})?.navigation?.seq !== ${prior}
      && tab(${id})?.title === "New execution" && browser(${id}) === ${before.browser};`);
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
