import { pageProbe } from "../../../scripts/lib/page-probe.mjs";
import { settingsProbe } from "../../../scripts/lib/settings-probe.mjs";
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { createServer } from "node:http";
import { execFileSync } from "node:child_process";
import { mkdirSync } from "node:fs";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const [appPath, scratchArg, mode = "default"] = process.argv.slice(2);
if (!appPath || !scratchArg || !["default", "safe"].includes(mode)) {
  console.error("usage: node translation-lifecycle-test.mjs <Debug app> <scratch> [default|safe]");
  process.exit(2);
}

const scratch = resolve(scratchArg);
mkdirSync(scratch, { recursive: true });
const report = reporter(join(scratch, "translation.log"), { name: `translation-lifecycle-${mode}` });
const original = "Das ist ein deutscher Text über die Stadt und ihre Geschichte. Die Menschen leben seit vielen Jahren hier.";
const paragraphs = Array.from({ length: 12 }, (_, index) => `<p>Deutscher Absatz Nummer ${index}.</p>`).join("");
const server = createServer((request, response) => {
  response.writeHead(200, { "content-type": "text/html; charset=utf-8", "cache-control": "no-store" });
  response.end(`<!doctype html><html lang="de"><title>Übersetzung</title><link rel="icon" href="data:,"><p id="text">${original} <a href="/other">Weiterlesen</a></p><code>Originalcode</code>${paragraphs}</html>`);
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const url = `http://127.0.0.1:${server.address().port}/article`;
const suite = mode === "safe" ? `solara-translation-${randomUUID()}` : null;
const env = suite
  ? { SOLARA_LAUNCH_SWITCHES_DEFAULTS: suite, SOLARA_LAUNCH_SWITCHES_OPTION: "1" } : {};
const quote = JSON.stringify;
let app;
const drive = (action, args = {}) => app.probe("driver.b", { action, windowId: "w1", ...args });
const workspace = () => settingsProbe(app).workspace();
const state = (tabId) => drive("translationState", { tabId });
const page = async (tabId, method, ...args) => {
  const windowId = (await workspace()).tabs[tabId].windowId;
  const { value } = await drive("fixturePage", { tabId, windowId, method, arguments: args });
  return typeof value === "string" ? JSON.parse(value) : value;
};
const words = (id) => page(id, "evaluate", "post('result', JSON.stringify(document.querySelector('#text')?.textContent))");
const act = (tabId, operation) => drive("translationAction", { tabId, operation });
const fixture = (delay = 0, fail = false) => drive("translationFixture", { delay, fail });
const until = async (description, read, matches = Boolean) => {
  const end = Date.now() + 12000;
  let last;
  while (Date.now() < end) {
    try {
      last = await read();
      if (matches(last)) return last;
    } catch (error) {
      last = error.message;
    }
    await sleep(100);
  }
  throw new Error(`${description}: ${quote(last)}`);
};
const offered = (id) => until(`German offer for ${id}`, () => state(id), (value) => value?.source === "de" && value.document);
const phase = (id, expected) => until(`${id} is ${expected}`, () => state(id), (value) => value?.phase === expected);
const unchanged = (id) => until(`original text in ${id}`, () => words(id), (text) => text?.startsWith(original));

try {
  app = await launch(resolve(appPath), {
    data: join(scratch, "data"), fresh: true, onboarded: true, probe: true, env,
    session: session({
      windows: [{ id: "w1", activeTabIds: { default: "a" }, frame: [80, 80, 1100, 740] }],
      tabs: [{ id: "a", url, title: "Übersetzung" }],
      settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
    }),
  });
  await pageProbe(app).waitForWindows("w1");
  const startup = await fixture();
  const initial = await until("active tab", async () => {
    const w = (await workspace()).windows.w1;
    return w.activeTabIds[w.profileId];
  });
  if (suite) {
    assert.equal(startup.safeMode, true);
    await pageProbe(app).navigate(initial, url);
  }

  await report.check("detection, translation, live additions, and exact revert", async () => {
    const offer = await offered(initial);
    assert.ok(offer.rows.some((row) => row.id === "translate:toggle"));
    await until("native toolbar translation button", async () => {
      const toolbars = JSON.parse((await drive("toolbarStates")).json);
      return toolbars.find((bar) => bar.tabId === initial)?.url?.trailing?.find((button) => button.id === "translate");
    });
    const before = await unchanged(initial);
    await act(initial, "translate");
    await phase(initial, "translated");
    assert.match(await words(initial), /^TR: /);
    const after = await page(initial, "evaluate", "document.querySelector('#text').appendChild(document.createTextNode(' Ein neuer Absatz.')); post('result', 'true');");
    assert.equal(after, true);
    await until("dynamic text translated", () => words(initial), (text) => text?.includes("TR:") && text.includes("Ein neuer Absatz.") && text.split("TR:").length >= 3);
    await act(initial, "revert");
    await phase(initial, "idle");
    await until("exact original text after revert", () => words(initial), (text) => text === `${before} Ein neuer Absatz.`);
  });

  await report.check("cancel, reload at the same URL, and a failed batch leave original text", async () => {
    await fixture(1600);
    await act(initial, "translate");
    const pending = await phase(initial, "translating");
    assert.equal(pending.progress, null);
    await until("delayed progress toast", () => state(initial), (value) => value?.phase === "translating" && value.progress != null);
    await act(initial, "revert");
    assert.equal((await phase(initial, "idle")).progress, null);
    await sleep(1800);
    await unchanged(initial);

    const old = await offered(initial);
    await act(initial, "translate");
    await phase(initial, "translating");
    await page(initial, "reload");
    await until("different document at same URL", () => state(initial), (value) => value?.phase === "idle" && value?.document && value.document !== old.document);
    await sleep(1800);
    await unchanged(initial);

    await fixture(0, true);
    await offered(initial);
    await act(initial, "translate");
    await until("failed batch returned to idle", () => state(initial), (value) => value?.phase === "idle" && value?.lastError === "test translation failed");
    await unchanged(initial);
    await fixture();
  });

  if (mode === "default") {
    const window = (await workspace()).tabs[initial].windowId;
    await report.check("never translate is shared with private windows and is read-only there", async () => {
      await act(initial, "never");
      await until("site translation disabled", () => state(initial), (value) => value?.never && value.source == null);
      const { windowId: privateWindow } = await drive("privateFixtureWindow", { url });
      const privateTab = await until("private page", async () => {
        const w = (await workspace()).windows[privateWindow];
        return w?.activeTabIds[w.profileId];
      });
      const blocked = await until("private inherited rule", () => state(privateTab), (value) => value?.never);
      assert.deepEqual(blocked.rows, []);
      await act(privateTab, "allow");
      assert.equal((await state(initial)).never, true);
      await act(initial, "allow");
      const offer = await offered(privateTab);
      assert.ok(offer.rows.some((row) => row.id === "translate:toggle"));
      assert.ok(offer.rows.every((row) => row.id !== "translate:never"));
      await pageProbe(app).closeWindow(privateWindow);
    });

    await report.check("Peek promotion cannot deliver a pending result into its source or replacement", async () => {
      await fixture(2000);
      await pageProbe(app).activate(window, initial);
      const { id: peek } = await drive("openPeek", { tabId: initial, url });
      assert.ok(peek);
      await offered(peek);
      await act(peek, "translate");
      await phase(peek, "translating");
      assert.ok((await drive("peekAction", { tabId: peek, operation: "expand" })).ok);
      await until("Peek promoted", async () => { const s = await workspace(); return !s.peeks[window] && !!s.tabs[peek]; });
      await phase(peek, "idle");
      await sleep(2200);
      await unchanged(initial);
      await unchanged(peek);
      await offered(peek);
      await act(peek, "translate");
      await phase(peek, "translating");
      await pageProbe(app).closeTab(window, peek);
      await pageProbe(app).activate(window, initial);
      await until("closed Peek receipt", () => state(peek), (value) => value && !value.document);
    });

    await report.check("profile moves retire pending results and isolate site rules", async () => {
      const prior = await offered(initial);
      await act(initial, "translate");
      await phase(initial, "translating");
      const { id: profile } = await settingsProbe(app).write("create", { name: "Translation Work" });
      await drive("moveToProfile", { tabId: initial, profileId: profile });
      await until("replacement in Work", () => state(initial), (value) => value?.profile === profile && value.phase === "idle" && value.document && value.document !== prior.document);
      await sleep(2200);
      await unchanged(initial);
      await act(initial, "never");
      await until("Work site rule", () => state(initial), (value) => value?.never);
      await drive("moveToProfile", { tabId: initial, profileId: "default" });
      assert.equal((await offered(initial)).never, false);
    });

    await report.check("engine replacement rejects a delayed Chromium result", async () => {
      await fixture(2000);
      const old = await offered(initial);
      await act(initial, "translate");
      await phase(initial, "translating");
      await drive("togglePageEngine", { tabId: initial });
      await until("WebKit engine", async () => (await workspace()).tabs[initial]?.engine === "webkit");
      await until("WebKit document", () => state(initial), (value) => value?.document && value.document !== old.document && value.phase === "idle");
      await sleep(2200);
      await unchanged(initial);
    });

    await report.check("Little Solara can translate and closing it retires its receipt", async () => {
      await fixture();
      await drive("newLittleSolara");
      const small = await until("Little Solara page", async () => {
        const w = Object.values((await workspace()).windows).find((candidate) => candidate.kind === "small");
        return w?.activeTabIds[w.profileId];
      });
      await pageProbe(app).navigate(small, url);
      await offered(small);
      await act(small, "translate");
      await phase(small, "translated");
      assert.match(await words(small), /^TR: /);
      await pageProbe(app).closeWindow((await workspace()).tabs[small].windowId);
      await until("closed Little Solara receipt", () => state(small), (value) => value && !value.document);
    });
  }

} catch (error) {
  report.record("run", { error });
} finally {
  await app?.quit();
  server.close();
  if (suite) {
    try { execFileSync("defaults", ["delete", suite], { stdio: "ignore" }); } catch {}
  }
}

process.exitCode = report.summary() ? 0 : 1;
