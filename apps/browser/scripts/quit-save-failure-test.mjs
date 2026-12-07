import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, rmdirSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { evalWithArgs } from "../../../scripts/lib/evalArgs.mjs";
import { launch, session, sleep } from "../../../scripts/lib/instance.mjs";

const [bundle, only] = process.argv.slice(2);
assert.ok(bundle, "usage: node quit-save-failure-test.mjs <Debug Solara.app> [--wait-only|--discard-only|--external-only]");
assert.ok(!only || ["--wait-only", "--discard-only", "--external-only"].includes(only), `unknown test selector: ${only}`);
const scratch = mkdtempSync(join(tmpdir(), "ac-quit-save-failure-"));
const look = JSON.stringify({ version: 2, themes: [], favicons: { images: [], profiles: {}, themes: {} } });
const server = createServer((_req, res) => {
  res.setHeader("content-type", "text/html").end("<title>Quit recovery</title>");
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const url = `http://127.0.0.1:${server.address().port}/`;
let app;
let restore;
let passed = false;
const lifecycle = (action) => app.eval(evalWithArgs((action) => expo.modules.SolaraApp.devWindowLifecycle(action, false), action));

async function until(label, read, timeout = 8000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    const result = await read();
    if (result) return result;
    await sleep(50);
  }
  assert.fail(label);
}

async function blockSessionExport(name) {
  app = await launch(resolve(bundle), {
    data: join(scratch, name), onboarded: true, probe: true, keepData: true,
    session: session({ tabs: [{ id: "a", url }], settings: { warnBeforeQuitting: false } }),
    files: { "launch-look.json": look },
    ready: "return !!ac.native.state()?.tabs.a",
  });
  const page = await app.page(url);
  try {
    await until("workspace page did not finish loading", () => page.eval('document.readyState === "complete"'));
  } finally {
    page.close();
  }
  assert.equal(await app.eval("return expo.modules.SolaraStoreAdapter.flush(3);"), "saved");
  const path = join(app.data, "session.json");
  const backup = join(app.data, "session-backup.json");
  renameSync(path, backup);
  mkdirSync(path);
  restore = () => {
    if (!existsSync(backup)) return;
    rmdirSync(path);
    renameSync(backup, path);
  };
  await lifecycle("holdQuitSaveRecovery");
  await app.eval('ac.native.command("updateSettings", { searchEngine: "duckduckgo" }); return true;');
  assert.equal(await app.eval("return ac.native.state().settings.searchEngine;"), "duckduckgo");
  return path;
}

async function requestMenuQuit() {
  const action = 'expo.modules.SolaraApp.devMenuItems("Solara", ["Quit Solara"])';
  const result = await app.eval(`return ${action};`);
  assert.ok(result.some((item) => item.action === "quit:" && item.key === "q"), JSON.stringify(result));
}

function requestExternalQuit() {
  const request = spawnSync("osascript", ["-l", "JavaScript", "-e",
    `ObjC.import("AppKit"); $.NSRunningApplication.runningApplicationWithProcessIdentifier(${app.pid}).terminate`],
    { timeout: 3000, encoding: "utf8" });
  assert.equal(request.status, 0, request.stderr);
  assert.equal(request.stdout.trim(), "true");
}

async function expectRecovery() {
  const state = await until("failed save did not reach the quit recovery choices", async () => {
    const { quit } = await lifecycle("quitState");
    return quit?.saveChoices || quit?.cancelled ? quit : null;
  });
  assert.deepEqual(state.saveChoices, ["Wait", "Quit Without Saving"], "the writer error must offer recovery");
  assert.equal(state.cancelled, 0);
  assert.equal(state.approved, 0);
  assert.match(app.output(), /\[quit-test\] save=failed: shadow export/);
}

async function selectRecovery(action) {
  await app.eval(evalWithArgs((action) => {
    setTimeout(() => expo.modules.SolaraApp.devWindowLifecycle(action, false), 250);
    return true;
  }, action));
  await until("quit did not exit after the recovery choice", () => app.exited, 15000);
  await app.quit();
  if (app.output().includes("Teardown watchdog expired")) console.log("Engine teardown watchdog fired after native approval");
}

try {
  if (!only || only === "--wait-only") {
    const sessionPath = await blockSessionExport("wait");
    await requestMenuQuit();
    await expectRecovery();
    restore();
    await selectRecovery("waitForQuitSave");
    assert.equal(JSON.parse(readFileSync(sessionPath)).settings.searchEngine, "duckduckgo");
    assert.equal(app.output().split("[quit-test] reply=true").length - 1, 1);
    console.log("PASS user quit offers Wait after a write failure and saves once after repair");
  }

  if (!only || only === "--discard-only") {
    const blockedPath = await blockSessionExport("discard");
    await requestMenuQuit();
    await expectRecovery();
    const data = app.data;
    const download = { id: randomUUID(), state: "finished", url, profile: "", startTime: Date.now() };
    const docs = {
      "sync.json": JSON.stringify({ quitTest: "sync" }),
      "history.json": JSON.stringify({ quitTest: "history" }),
    };
    for (const name of Object.keys(docs)) {
      const path = join(data, name);
      if (existsSync(path)) renameSync(path, path + ".before-test");
      mkdirSync(path);
    }
    await app.eval(`for (const [name, text] of Object.entries(${JSON.stringify(docs)})) expo.modules.SolaraShell.writeDocument(name, text); return true;`);
    await until("test documents did not enter retry", () =>
      app.output().includes("Saving pairing document failed") && app.output().includes("Saving history.json failed"));
    for (const name of Object.keys(docs)) rmdirSync(join(data, name));
    await app.eval(`
      setTimeout(() => {
        ac.native.command("updateSettings", { searchEngine: "brave" });
        ac.native.command("upsertDownload", ${JSON.stringify(download)});
        expo.modules.SolaraApp.devWindowLifecycle("quitWithoutSaving", false);
      }, 100);
      return true;
    `);
    await until("discard did not exit", () => app.exited, 15000);
    await app.quit();
    assert.equal(app.output().split("[quit-test] reply=true").length - 1, 1);
    assert.equal(app.output().split("[store] quit flush:").length - 1, 1, "quit retried the failing session shadow");
    assert.equal(readFileSync(join(data, "launch-look.json"), "utf8"), look);
    restore();
    assert.notEqual(JSON.parse(readFileSync(blockedPath)).settings.searchEngine, "brave");
    for (const [name, text] of Object.entries(docs)) {
      assert.equal(existsSync(join(data, name)) ? readFileSync(join(data, name), "utf8") : null, text, name + " did not land");
    }
    app = await launch(resolve(bundle), { data, keepData: true, onboarded: true, probe: true, ready: "return !!ac.native.state()?.tabs.a" });
    const state = await app.eval('return ac.native.state();');
    assert.equal(state.settings.searchEngine, "brave");
    assert.ok(state.downloads.some((row) => row.id === download.id && row.state === download.state));
    for (const [name, text] of Object.entries(docs)) {
      assert.equal(readFileSync(join(data, name), "utf8"), text);
    }
    await app.quit();
    console.log("PASS Quit Without Saving skips the session shadow and preserves late settings, downloads, sync and history");
  }

  if (!only || only === "--external-only") {
    await blockSessionExport("external");
    requestExternalQuit();
    await until("external quit stalled on a write error", () => app.output().includes("[quit-test] reply=true"), 8000);
    await until("external quit did not exit after approval", () => app.exited, 15000);
    await app.quit();
    assert.match(app.output(), /\[quit-test\] save=failed: shadow export/);
    assert.equal(app.output().split("[quit-test] reply=true").length - 1, 1);
    assert.doesNotMatch(app.output(), /quit alert/);
    if (app.output().includes("Teardown watchdog expired")) console.log("Engine teardown watchdog fired after Apple-event approval");
    restore();
    console.log("PASS Apple-event quit makes a best-effort save and exits after a write failure");
  }
  passed = true;
} finally {
  restore?.();
  if (app?.alive) {
    await lifecycle("waitForQuitSave").catch(() => {});
    await app.quit();
  }
  server.closeAllConnections();
  server.close();
  if (passed) rmSync(scratch, { recursive: true, force: true });
  else console.error(`Quit recovery fixtures kept at ${scratch}`);
}
