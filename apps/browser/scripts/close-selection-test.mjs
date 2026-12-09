import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { fixturePage } from "../../../scripts/lib/fixture-html.mjs";
import { windowFixture } from "../../../scripts/lib/window-fixture.mjs";

const args = process.argv.slice(2);
const appArg = args.find((arg) => !arg.startsWith("--"));
assert.ok(appArg, "usage: node close-selection-test.mjs <Debug Solara.app> [--keep-data]");
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-close-selection-"));
const rep = reporter(join(scratch, "close-selection-test.log"), { name: "close-selection-test" });
const server = createServer((req, res) => {
  res.writeHead(200, { "content-type": "text/html" });
  res.end(fixturePage(req.url.slice(1)));
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const names = ["a", "b", "c", "d", "e"];
const expectedTitles = names.map((id) => id.toUpperCase());
const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "c" } }],
  tabs: names.map((id) => ({ id, url: `http://127.0.0.1:${server.address().port}/${id}`, title: id.toUpperCase() })),
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
});

let app;
try {
  app = await launch(resolve(appArg), {
    data: join(scratch, "data"), session: fixture, onboarded: true, probe: true, ready: false,
  });
  const window = windowFixture(app, "w1");
  const titles = (state) => state.tabIds.map((id) => state.tabs[id].title);
  const press = (key, keyCode, ...modifiers) => app.probe("input.key",
    { windowId: "w1", key, keyCode, modifiers: ["command", ...modifiers], focus: "window" });
  const snapshot = (predicate) => app.waitForSnapshot({ windowId: "w1" },
    (state) => state.consistent && !!state.windows[0] && predicate(state, state.windows[0]), { timeout: 8000 });
  const sheet = () => window.command("sheet");
  const untilSheet = async (present) => {
    const deadline = Date.now() + 6000;
    while (Date.now() < deadline) {
      const current = await sheet();
      if (Boolean(current.sheet) === present) return current;
      await sleep(100);
    }
    throw new Error(`close sheet did not ${present ? "appear" : "dismiss"}`);
  };
  await window.until("pages titled", (state) => titles(state).join() === expectedTitles.join(), 15000);
  await rep.check("native-sidebar-menu-reads-close-3-tabs", async () => {
    await window.select(["b", "c", "e"]);
    const dry = await window.command("inspectClose");
    assert.equal(dry.title, "Close 3 Tabs");
    const native = await snapshot((state, chrome) => chrome.tabIds.join() === names.join() &&
      chrome.tabIds.map((id) => state.tabs.find((tab) => tab.id === id)?.title).join() === expectedTitles.join());
    assert.equal(native.windows[0].selectedTabId, "c");
    return dry.title;
  });
  await rep.check("native-sidebar-cmd-w-closes-the-selection", async () => {
    await press("w", 13);
    const state = await window.until("3 closed", (value) => value.tabIds.length === 2 && value);
    assert.deepEqual(titles(state), ["A", "D"]);
    assert.deepEqual(state.selection, []);
    await snapshot((value, chrome) => chrome.tabIds.join() === "a,d" && value.tabs.map(({ id }) => id).join() === "a,d");
    return titles(state);
  });
  await rep.check("native-sidebar-shift-cmd-t-reopens-all-3", async () => {
    await press("t", 17, "shift");
    const state = await window.until("5 restored", (value) => value.tabIds.length === 5 && value);
    assert.deepEqual(titles(state), expectedTitles);
    assert.deepEqual(state.closed, []);
    await snapshot((native, chrome) => chrome.tabIds.join() === state.tabIds.join() &&
      chrome.tabIds.map((id) => native.tabs.find((tab) => tab.id === id)?.title).join() === expectedTitles.join());
    return titles(state);
  });
  await rep.check("native-sidebar-closing-the-window-asks-once", async () => {
    await window.settings({ warnBeforeClosingLastTab: true });
    await window.open();
    const ids = await window.until("a New Tab", (value) => value.tabIds.length === 6 && value.tabIds);
    assert.equal((await window.command("enableSheets")).enabled, true);
    await window.select(ids);
    assert.equal((await sheet()).sheet, false);
    await press("w", 13);
    const info = await untilSheet(true);
    assert.ok(info.sheetText.includes("Close 6 tabs?"), `sheet reads ${info.sheetText.join(" | ")}`);
    await sleep(500);
    assert.equal((await sheet()).sheetWindow, info.sheetWindow, "a second sheet replaced the first");
    await window.command("escapeSheet", { sheetWindow: info.sheetWindow });
    await untilSheet(false);
    await sleep(800);
    assert.equal((await sheet()).sheet, false, "asked again after Cancel");
    await snapshot((state, chrome) => chrome.tabIds.join() === ids.join() && state.tabs.length === ids.length);
    return info.sheetText.join(" | ");
  });
} catch (error) {
  rep.record("run", { error });
} finally {
  await app?.quit();
  server.close();
  if (!keep && rep.disposable) rmSync(scratch, { recursive: true, force: true });
}
const failed = rep.results.filter((result) => !result.ok);
console.log(`${rep.results.length - failed.length}/${rep.results.length} passed${failed.length ? `; log ${rep.logFile}` : ""}`);
process.exit(failed.length ? 1 : 0);
