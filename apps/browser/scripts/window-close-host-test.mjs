import assert from "node:assert/strict";
import { mkdtempSync, readFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const input = process.argv[2];
if (!input || resolve(input).startsWith("/Applications/")) throw new Error("usage: node window-close-host-test.mjs <Debug Solara.app>");
const scratch = mkdtempSync(join(tmpdir(), "ac-window-close-host-"));
const rep = reporter(join(scratch, "window-close-host-test.log"), { name: "window-close-host-test" });
const server = createServer((request, response) => {
  response.writeHead(200, { "content-type": "text/html" });
  response.end("<!doctype html><title>Close fixture</title><input id=work>");
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const base = `http://127.0.0.1:${server.address().port}`;
const fixture = session({
  windows: [
    { id: "successor", frame: [40, 40, 900, 650], activeTabIds: { default: "keep" } },
    { id: "closing", frame: [80, 80, 950, 680], activeTabIds: { default: "a" } },
  ],
  tabs: [
    { id: "keep", windowId: "successor", url: `${base}/keep` },
    { id: "a", windowId: "closing", url: `${base}/a` },
    { id: "b", windowId: "closing", url: `${base}/b` },
  ],
  settings: { warnBeforeClosingWindow: true },
});
fixture.focusedWindowId = "closing";
fixture.focusOrder = ["closing", "successor"];

let app;
const probe = (action, args = {}) => app.probe("window.closeDriver", { action, ...args });
const inventory = () => probe("inventory");
const until = async (name, check, ms = 8000) => {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    const value = await check();
    if (value) return value;
    await sleep(100);
  }
  throw new Error(`${name} timed out`);
};
const windowNumber = () => until("AppKit window", async () =>
  (await inventory()).windows.find((w) => w.id === "closing" && w.visible)?.number);
const windowAction = async (number, event) => (await probe("event", { number, event })).value;
const warning = async (choice) => (await probe("warning", { choice })).value;
const launchFixture = (name) => launch(resolve(input), { data: join(scratch, name), session: fixture, onboarded: true, probe: true,
  env: { SOLARA_TRACE_VISIBILITY: "1" } });
const didExitFullscreen = (number) => readFileSync(app.log, "utf8").includes(`window ${number} acted didExitFullScreen`);
const state = () => probe("state");
const receipt = async (tabId) => (await probe("receipt", { tabId })).value;
const ready = async (tabId) => (await app.probe("layout.fixture", { action: "registrations" }))
  .some((page) => page.tabId === tabId && page.ready);
async function readyPage(tab) {
  await until(`page ${tab} ready`, async () => {
    const value = await receipt(tab);
    return value && !value.includes(":unmounted:") &&
      await ready(tab) ? value : null;
  });
  const page = await app.page(`${base}/${tab}`);
  await until(`fixture document ${tab}`, () => page.eval('!!document.getElementById("work")').catch(() => false));
  return { value: await receipt(tab), page };
}

async function closeWarning(number) {
  await warning("hold");
  assert.equal(await windowAction(number, "close-button"), "clicked");
  assert.equal(await until("close warning", () => warning("read")), "Close 2 tabs?");
}

async function fakeFullscreen(number, ms) {
  assert.equal(await windowAction(number, `fakeFullScreenMs:${ms}`), String(ms));
  assert.equal(JSON.parse(await windowAction(number, "fakeFullScreen:1")).acted, true);
}

async function replaceDocument(tab, page, original) {
  await page.eval(`location.assign(${JSON.stringify(`${base}/replacement-${tab}`)}); true`);
  return until(`replacement document for ${tab}`, async () => {
    const value = await receipt(tab);
    return value && value !== original ? value : null;
  });
}

async function closedOnce(before, ms) {
  await until("window removed", async () => (await state()).ids === null, ms);
  await until("AppKit window removed", async () => !(await inventory()).windows.some((w) => w.id === "closing"));
  await sleep(350);
  assert.deepEqual(await state(), { ids: null, successor: "successor", undo: before.undo + 1,
    closedTabs: before.closedTabs, remaining: ["keep"] });
  assert.equal(await warning("read"), null);
}

try {
  app = await launchFixture("data");
  await rep.check("a cancelled quit retires the original warning and a reissued close commits once", async () => {
    await readyPage("a");
    const number = await windowNumber();
    const clickClose = () => windowAction(number, "close-button");
    const arm = async () => {
      await warning("hold");
      assert.equal(await clickClose(), "clicked");
      assert.equal(await until("close warning", () => warning("read")), "Close 2 tabs?");
    };
    const before = await state();
    assert.deepEqual(before.ids, ["a", "b"]);
    await arm();
    const { echo } = await probe("echo");
    const quit = await probe("cancelQuit");
    await warning("confirm");
    await sleep(450);
    const stale = await state();
    assert.deepEqual(stale, before, "the renderer echo or the old warning changed the workspace");
    const source = JSON.parse(await windowAction(number, "winfo"));
    assert.ok(!source.sheetWindow, "the origin has no attached warning sheet");
    assert.equal(await warning("read"), null);
    assert.equal(echo, true, "the active lane must deliver the renderer echo");
    assert.ok(!quit.error, quit.error);
    const receipts = () => Promise.all(["a", "b"].map(receipt));
    await arm();
    rep.log({ stage: "reissued warning", receipts: await receipts() });
    assert.equal(await warning("confirm"), "Close 2 tabs?");
    await until("window removed", async () => (await state()).ids === null).catch(async (error) => {
      rep.log({ stage: "reissued close did not finish", state: await state(), receipts: await receipts() });
      throw error;
    });
    await until("AppKit window removed", async () => !(await inventory()).windows.some((w) => w.id === "closing"));
    await sleep(350);
    assert.deepEqual(await state(), { ids: null, successor: "successor", undo: before.undo + 1,
      closedTabs: before.closedTabs, remaining: ["keep"] });
    assert.equal(await warning("read"), null);
  });
  await app.quit();
  app = await launchFixture("document");
  await rep.check("navigation during fullscreen exit re-presents the warning", async () => {
    const { page, value: original } = await readyPage("a");
    await page.eval('document.getElementById("work").value = "unsaved"; true');
    const before = await state();
    const number = await windowNumber();
    await fakeFullscreen(number, 3000);
    await closeWarning(number);
    const originalDetail = await warning("detail");
    assert.equal(await warning("confirm"), "Close 2 tabs?");
    await warning("hold");
    const replacement = await replaceDocument("a", page, original);
    assert.equal(JSON.parse(await windowAction(number, "fullScreen")).fullScreen, true, "navigation must precede fullscreen exit");
    assert.deepEqual(await state(), before);
    rep.log({ original, replacement, before });
    assert.equal(await until("fresh warning after fullscreen exit", () => warning("read")), "Close 2 tabs?");
    assert.deepEqual(await state(), before, "the first confirmation must leave the window and undo history intact");
    assert.equal(await windowNumber(), number, "the window must still be visible for the fresh warning");
    const replacementDetail = await warning("detail");
    assert.equal(await warning("confirm"), "Close 2 tabs?");
    assert.match(originalDetail, /1 tab may have unsaved changes/);
    assert.doesNotMatch(replacementDetail, /unsaved changes/);
    await closedOnce(before);
  });
  await app.quit();
  app = await launchFixture("fullscreen");
  await rep.check("confirmed fullscreen close commits once when documents stay put", async () => {
    const { page } = await readyPage("a");
    await page.eval('window.onbeforeunload = () => {}; true');
    const before = await state();
    const number = await windowNumber();
    await fakeFullscreen(number, 1200);
    await closeWarning(number);
    const detail = await warning("detail");
    assert.equal(await warning("confirm"), "Close 2 tabs?");
    assert.equal(JSON.parse(await windowAction(number, "fullScreen")).fullScreen, true);
    await closedOnce(before);
    assert.equal(didExitFullscreen(number), true, "window should close after fullscreen exit");
    assert.match(detail, /1 tab may have unsaved changes/, "the beforeunload page should be identified by the warning");
  });
  await app.quit();
  app = await launchFixture("background-navigation");
  await rep.check("background navigation during the warning leaves confirmation valid", async () => {
    await readyPage("a");
    const select = (position) => probe("selectTab", { windowId: "closing", position });
    await select(2);
    const { page, value: original } = await readyPage("b");
    await select(1);
    await until("originating tab selected", async () =>
      (await app.probe("workspace.commands", { action: "state" })).windows.closing.activeTabIds.default === "a");
    const { page: work } = await readyPage("a");
    await work.eval('document.getElementById("work").value = "unsaved"; true');
    const before = await state();
    const number = await windowNumber();
    await closeWarning(number);
    const replacement = await replaceDocument("b", page, original);
    const detail = await warning("detail");
    rep.log({ background: "b", original, replacement, detail });
    assert.equal(await warning("confirm"), "Close 2 tabs?");
    await closedOnce(before);
    assert.match(detail, /1 tab may have unsaved changes/, "the foreground tab should still be covered by the warning");
  });
  await app.quit();
  app = await launchFixture("fullscreen-timeout");
  await rep.check("confirmed close commits when fullscreen exit exceeds eight seconds", async () => {
    await readyPage("a");
    const before = await state();
    const number = await windowNumber();
    await fakeFullscreen(number, 16000);
    await closeWarning(number);
    const started = performance.now();
    assert.equal(await warning("confirm"), "Close 2 tabs?");
    await closedOnce(before, 12500);
    const elapsedMs = Math.round(performance.now() - started);
    rep.log({ elapsedMs, fullscreenExitCompleted: didExitFullscreen(number) });
    assert.ok(elapsedMs >= 7500, "close did not exercise the fullscreen deadline");
    assert.equal(didExitFullscreen(number), false, "the simulated transition should still be pending");
  });
  await app.quit();
  app = await launchFixture("animated-exit");
  await rep.check("window is hidden when the exit animation restores opacity", async () => {
    await readyPage("a");
    const before = await state();
    const number = await windowNumber();
    await probe("watchClose:closing");
    await closeWarning(number);
    assert.equal(await warning("confirm"), "Close 2 tabs?");
    await closedOnce(before);
    const snapshot = (await inventory()).closeObservation.exitSnapshot;
    assert.deepEqual(snapshot, { visible: false, opacity: 1 });
  });
} finally {
  try { await app?.quit(); } finally { server.close(); }
}
process.exitCode = rep.summary() ? 0 : 1;
