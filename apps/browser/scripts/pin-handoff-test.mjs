import assert from "node:assert/strict";
import { copyFileSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const appArg = args.find((arg) => !arg.startsWith("--"));
if (!appArg || args.some((arg) => arg.startsWith("--") && arg !== "--keep-data")) {
  console.error("usage: node pin-handoff-test.mjs <Debug Solara.app> [--keep-data]");
  process.exit(2);
}
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-pin-handoff-"));
const rep = reporter(join(scratch, "pin-handoff-test.log"), { name: "pin-handoff-test" });
const server = createServer((_request, response) => {
  response.writeHead(200, { "content-type": "text/html" });
  response.end('<!doctype html><title>PIN</title><body style="background:#acd;font:36px sans-serif">Shared page<input value="kept"></body>');
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const url = `http://127.0.0.1:${server.address().port}/pin`;
let app;
let page;
const until = async (name, body, milliseconds = 12000) => {
  const deadline = Date.now() + milliseconds;
  let last;
  while (Date.now() < deadline) {
    assert.ok(app.alive, "the owned app is alive");
    last = await body();
    if (last) return last;
    await sleep(100);
  }
  throw new Error(`${name}: never matched (${JSON.stringify(last)})`);
};
const state = () => app.probe("workspace.commands", { action: "state" });
const overlays = async () => (await app.snapshot({ windowId: "w1", fields: ["windows.paneOverlays"] })).windows[0].paneOverlays;
const sidebar = (action, args = {}) => app.probe("sidebar.driver", { action, windowId: "w1", ...args });
const handoff = (action, args = {}) => app.probe("window.handoff", { action, ...args });
const nativeOnly = async () => assert.equal((await app.probe("storeUnavailable.state")).reactNativeStarted, false);
try {
  for (const appearance of ["light", "dark"]) {
    await rep.check(`${appearance}-handoff`, async () => {
      app = await launch(resolve(appArg), {
        data: join(scratch, appearance), fresh: true, onboarded: true, probe: true,
        env: { SOLARA_NATIVE_WINDOW_LAYOUT: process.env.SOLARA_NATIVE_WINDOW_LAYOUT ?? "1" },
        session: session({
          windows: [{ id: "w1", activeTabIds: { default: "a" } }],
          tabs: [{ id: "a", url, title: "PIN" }],
          settings: { appearance, warnBeforeClosingWindow: false, warnBeforeClosingLastTab: false },
        }),
      });
      page = await app.page((target) => target.url === url && target.title === "PIN");
      assert.equal(await page.eval("document.title"), "PIN", "the fixture document committed");
      await nativeOnly();
      await page.eval('globalThis.pinHandoffMarker = "same-document"; true');
      const originalTarget = await app.pageTarget("/pin");
      const number = (await app.snapshot()).windows.find((w) => w.id === "w1").chromeWindowNumber;
      assert.ok(number, "the source window has a native number");
      await sidebar("pinRows", { tabIds: ["a"], pinned: true });
      const { id: target } = await handoff("open");
      const copy = await until("mirrored copy", async () => Object.values((await state()).tabs)
        .find((tab) => tab.windowId === target && tab.pinned && (tab.pinKey ?? tab.id) === "a")?.id);
      await app.probe("window.fixture", { action: "activate", windowId: target, tabId: copy });
      const frozen = await until("page handed to the target window", async () => {
        const { tabs } = await state();
        return tabs.a?.windowId !== "w1" && Object.values(tabs).find((t) => t.windowId === "w1" && t.pageIn === "a")?.id;
      });
      const cover = await until("native frozen cover", async () => {
        const view = (await overlays())?.tabs?.[frozen]?.frozenPage;
        return view?.hasImage && view;
      });
      assert.equal(cover.dark, appearance === "dark", "the native wash uses the window appearance");
      assert.ok(cover.frame[2] > 0 && cover.frame[3] > 0, "the native cover fills a real page area");
      await nativeOnly();
      assert.equal((await app.pageTarget("/pin"))?.id, originalTarget.id, "handoff retains the Chrome target");
      assert.deepEqual(await page.eval('[globalThis.pinHandoffMarker, document.querySelector("input").value]'), ["same-document", "kept"], "the shared page retains its document");
      await sleep(250);
      const image = join(scratch, `${appearance}.png`);
      const { artifact } = await app.probe("view.capture", { windowId: "w1" }, { timeout: 5000 });
      copyFileSync(join(app.data, artifact), image);
      const snapshot = await app.snapshot();
      assert.ok(snapshot.consistent && snapshot.tabs.some((tab) => tab.id === "a" && tab.windowId === target), "the native snapshot confirms the live page moved");
      const point = [cover.frame[0] + cover.frame[2] / 2, cover.frame[1] + cover.frame[3] / 2];
      const [x, y] = point;
      const { hit } = await sidebar("hit", { x, y });
      writeFileSync(join(scratch, `${appearance}-before-click.json`), JSON.stringify({ frozen, copy, cover, number, point, hit }, null, 2));
      assert.match(hit, /FrozenPageView/, "the real window hit must reach the native frozen cover");
      await sidebar("pointer", { x, y });
      for (const event of ["moved", "down", "up"]) {
        await sidebar("mouse", { x, y, event, count: 1 });
        await sleep(30);
      }
      await sleep(250);
      const clicked = { tabs: (await state()).tabs, overlays: await overlays() };
      writeFileSync(join(scratch, `${appearance}-after-click.json`), JSON.stringify(clicked, null, 2));
      await until("click returns the shared page to the source window", async () => (await state()).tabs.a?.windowId === "w1");
      await until("native cover goes away", async () => !Object.values((await overlays())?.tabs ?? {}).some((tab) => tab.frozenPage));
      assert.equal((await app.pageTarget("/pin"))?.id, originalTarget.id, "pullback retains the Chrome target");
      assert.deepEqual(await page.eval('[globalThis.pinHandoffMarker, document.querySelector("input").value]'), ["same-document", "kept"], "pullback retains the same document");
      await nativeOnly();
      writeFileSync(join(scratch, `${appearance}.json`), JSON.stringify({ target, copy, frozen, cover, snapshot, returned: await app.snapshot() }, null, 2));
      page.close();
      page = null;
      await app.quit();
      app = null;
      return { image, copy, frozen, target: originalTarget.id, frame: cover.frame };
    });
    page?.close();
    page = null;
    await app?.quit();
    app = null;
  }
  await rep.check("pinned-split-handoff-keeps-one-page", async () => {
    const sourceURL = `${url}/split-source`;
    app = await launch(resolve(appArg), {
      data: join(scratch, "split"), fresh: true, onboarded: true, probe: true,
      env: { SOLARA_NATIVE_WINDOW_LAYOUT: process.env.SOLARA_NATIVE_WINDOW_LAYOUT ?? "1" },
      session: session({
        windows: [{ id: "w1", activeTabIds: { default: "source" } }],
        tabs: [{ id: "source", url: sourceURL, title: "PIN" }, { id: "previous", url: `${url}/previous`, title: "PIN" }],
        settings: { shareTabsAcrossWindows: true, sleepInactiveTabs: false, warnBeforeClosingWindow: false },
      }),
    });
    page = await app.page(sourceURL);
    for (let attempt = 0; attempt < 20 && !await page.eval('!!document.querySelector("input")'); attempt++) await sleep(100);
    assert.equal(await page.eval('document.querySelector("input")?.value'), "kept", "the source document committed");
    await page.eval('globalThis.splitHandoffMarker = "same-document"; true');
    const original = await app.pageTarget(sourceURL);
    const { windowId, second } = await handoff("group", { url });
    const { third } = await handoff("split", { url, windowId, second });
    const copy = await until("unvisited mirror and shared live page", async () => {
      const tabs = Object.values((await state()).tabs);
      const mirror = tabs.find((tab) => tab.windowId === "w1" && tab.pinKey === third && tab.unloaded);
      return mirror && tabs.find((tab) => tab.windowId === windowId && tab.pageIn === "source")?.id;
    });
    await handoff("replace", { windowId, third, copy });
    await until("source page moved into the split", async () => {
      const s = await state();
      return s.tabs.source.windowId === windowId && Object.values(s.splits).some((split) => split.tabIds.includes("source"));
    });
    assert.equal((await state()).windows.w1.activeTabIds.default, "previous");
    const matching = (await app.targets()).filter(target => target.type === "page" && target.url === sourceURL);
    assert.deepEqual(matching.map(target => target.id), [original.id], "Chrome retained exactly one page for the handed-off document");
    assert.equal(await page.eval("globalThis.splitHandoffMarker"), "same-document");
    return { windowId, sourceTarget: original.id };
  });
} catch (error) {
  rep.record("run", { error });
} finally {
  page?.close();
  await app?.quit().catch(() => {});
  server.close();
  if (!keep && rep.disposable) rmSync(scratch, { recursive: true, force: true });
}
const failed = rep.results.filter((result) => !result.ok);
console.log(`${rep.results.length - failed.length}/${rep.results.length} passed; ${rep.logFile}`);
process.exit(failed.length ? 1 : 0);
