import assert from "node:assert/strict";
import { monitorExit } from "./lib/monitor-exit.mjs";
import { randomUUID } from "node:crypto";
import { spawnSync } from "node:child_process";
import { createServer } from "node:http";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, session, sleep } from "../../../scripts/lib/instance.mjs";

const [bundle, only] = process.argv.slice(2);
assert.ok(bundle, "usage: node native-quit-test.mjs <Debug Solara.app> [--download-only|--report-only|--staging-only|--no-js-only|--restored-sync]");
assert.ok(!only || ["--download-only", "--report-only", "--staging-only", "--no-js-only", "--restored-sync"].includes(only), `unknown test selector: ${only}`);
const scratch = mkdtempSync(join(tmpdir(), "ac-native-quit-"));
const downloads = join(scratch, "downloads");
const syncFolder = join(scratch, "sync");
const restoredSync = only === "--restored-sync";
mkdirSync(downloads);
if (restoredSync) mkdirSync(syncFolder);
let transfer;
let progressTimer;
const chunk = Buffer.alloc(32 * 1024, 7);
const server = createServer((req, res) => {
  if (req.url === "/file.bin") {
    transfer = res;
    res.writeHead(200, { "content-type": "application/octet-stream", "content-length": chunk.length * 2,
      "content-disposition": 'attachment; filename="quit-test.bin"' });
    res.write(chunk);
    return;
  }
  res.setHeader("content-type", "text/html");
  const theme = req.url === "/plain" ? "" : '<meta name="theme-color" content="#3569ab">';
  res.end('<title>Native quit</title>' + theme);
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const base = `http://127.0.0.1:${server.address().port}`;
const fixture = (path) => session({
  windows: [{ id: "w1", activeTabIds: { default: "a" } }],
  tabs: [{ id: "a", url: base + path, title: "Native quit" }],
  settings: { warnBeforeQuitting: false },
});
let app;
let success = false;
const start = (name, path = "/", files = {}) => launch(resolve(bundle), {
  data: join(scratch, name), fresh: true, keepData: true, session: fixture(path), files, onboarded: true, probe: true,
  env: { SOLARA_DOWNLOADS_DIR: downloads, ...(restoredSync ? { SOLARA_NATIVE_SYNC: "1", SOLARA_SYNC_DEFAULT_FOLDER: syncFolder } : {}) },
  ready: "return !!ac.native.state()?.tabs.a",
});
function requestQuit() {
  const reply = spawnSync("osascript", ["-l", "JavaScript", "-e",
    `ObjC.import("AppKit"); $.NSRunningApplication.runningApplicationWithProcessIdentifier(${app.pid}).terminate`],
    { timeout: 3000, encoding: "utf8" });
  assert.equal(reply.status, 0, reply.stderr);
  assert.equal(reply.stdout.trim(), "true");
}
async function until(label, read, ms = 8000) {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    const result = await read();
    if (result) return result;
    await sleep(50);
  }
  assert.fail(label);
}
const lifecycle = (action) => app.eval(`return expo.modules.SolaraApp.devWindowLifecycle(${JSON.stringify(action)}, false);`, { timeout: 2500 });
const nativeState = () => app.eval("return ac.native.state();", { timeout: 2500 });
const checkLook = (path = "/") => {
  const look = JSON.parse(readFileSync(join(app.data, "launch-look.json"), "utf8"));
  assert.equal(look.version, 2);
  assert.ok(look.themes.some((row) => row.tab === "a" && row.page === base + path && row.color), "the native page color was saved");
};

try {
  if (!only || only === "--download-only" || restoredSync) {
    app = await start("download");
    if (restoredSync) {
      assert.ok((await app.snapshot({ windowId: "w1" })).tabs.some((tab) => tab.id === "a" && tab.url === base + "/"));
      await app.ready({ test: "return !!globalThis.acSync && acSync.ownership().owner === 'native';" });
      assert.equal(await app.eval(`return acSync.turnOnSync(${JSON.stringify(syncFolder)}).then((result) => result.ok === true);`), true);
      await until("native Sync did not reach updated", () => app.eval("return acSync.useSync.getState().status === 'updated';"), 30000);
    }
    const page = await app.page(base + "/");
    await page.eval(`location.href = ${JSON.stringify(base + "/file.bin")}; true`, { userGesture: true });
    await until("download did not start", async () => transfer && (await nativeState()).downloads.some((row) => row.state === "downloading"));
    assert.equal((await lifecycle("cancelDownloadQuit")).error, undefined);
    requestQuit();
    const declined = await until("download quit confirmation did not run", async () => {
      const state = await lifecycle("quitState");
      return state.quit?.downloadPrompts === 1 && state.quit;
    });
    assert.equal(declined.approved, 0);
    assert.deepEqual(declined.trace, []);
    assert.ok(app.alive);
    await until("the engine did not finish cancelling quit", () => app.output().includes("[solaracore] quit cancelled"));
    assert.ok(!transfer.destroyed);
    if (restoredSync) {
      assert.equal(await app.eval("return acSync.useSync.getState().enabled && Object.values(acSync.replicaEntries()).every((count) => count === 0);"), true);
      assert.ok((await app.snapshot({ windowId: "w1" })).tabs.some((tab) => tab.id === "a"));
    }
    assert.ok((await nativeState()).downloads.some((row) => row.url === base + "/file.bin" && row.state === "downloading"));
    assert.equal((await lifecycle("holdQuitSaveRecovery")).error, undefined);
    assert.equal((await lifecycle("approveDownloadQuit")).error, undefined);
    const waitForExit = await monitorExit(app.pid);
    progressTimer = setInterval(() => {
      if (transfer && !transfer.destroyed) transfer.write(chunk.subarray(0, 32));
    }, 25);
    assert.equal(await app.eval('return expo.modules.SolaraApp.devPostKey("w1", "menu:q", 12, ["command"]);'), true);
    await waitForExit();
    clearInterval(progressTimer);
    await app.quit();
    const savedDownloads = JSON.parse(readFileSync(join(app.data, "downloads.json"), "utf8")).downloads;
    assert.ok(savedDownloads.some((row) => row.url === base + "/file.bin" && ["cancelled", "failed", "interrupted"].includes(row.state)));
    assert.equal(app.output().split("[quit-test] reply=true").length - 1, 1);
    assert.doesNotMatch(app.output(), /quit alert|save=failed:/);
    console.log("PASS cancelling quit keeps the download active, and approving quit preserves its interrupted row without a save alert (exit 0)");
    if (restoredSync) {
      app = await launch(resolve(bundle), {
        data: app.data, keepData: true, onboarded: true, probe: true,
        env: { SOLARA_NATIVE_SYNC: "1", SOLARA_SYNC_DEFAULT_FOLDER: syncFolder },
        ready: "return !!globalThis.acSync && acSync.ownership().owner === 'native';",
      });
      assert.ok((await app.snapshot({ windowId: "w1" })).tabs.some((tab) => tab.id === "a"));
      await until("native Sync did not resume after retrying quit", () => app.eval("return acSync.useSync.getState().enabled && acSync.useSync.getState().status === 'updated';"), 30000);
      await app.quit();
      console.log("PASS restored workspace and active native Sync survived cancelled quit, retry and relaunch");
    }
  }

  if (!only || only === "--report-only") {
    app = await start("report", "/plain");
    const pageWithoutTheme = await app.page(base + "/plain");
    await until("page without a theme loaded", () => pageWithoutTheme.eval('document.readyState === "complete"'));
    pageWithoutTheme.close();
    assert.equal(await app.eval('return expo.modules.SolaraStoreAdapter.devHoldQuitReports("a", 1500);'), true);
    await until("quit did not continue with the report barrier delayed", () =>
      app.output().includes("[quit-test] reply=true"), 6000);
    await until("the app did not exit after quit continued", () => app.exited, 15000);
    await app.quit();
    const trace = app.output();
    assert.match(trace, /\[quit-test\] save=timedOut/);
    assert.equal(trace.split("[quit-test] reply=true").length - 1, 1);
    assert.doesNotMatch(trace, /quit alert|quit cancelled/);
    if (trace.includes("Teardown watchdog expired")) console.log("Engine teardown watchdog fired after delayed-report approval");
    console.log("PASS Command-Q continues with a delayed report barrier and replies once");
  }

  if (!only || only === "--staging-only") {
    const uuid = randomUUID();
    const retry = randomUUID();
    const blocked = join(scratch, "missing-downloads");
    const staging = join(downloads, ".solara-download-" + uuid);
    const row = (folder, id) => ({
      id: "wk-download-" + id, filename: id + ".bin", state: "failed", received: 1, total: 2,
      path: "", url: base + "/file.bin", destination: join(folder, id + ".bin"),
      staging: join(folder, ".solara-download-" + id),
    });
    mkdirSync(staging);
    writeFileSync(join(staging, "partial"), chunk);
    app = await start("staging", "/", { "downloads.json": { downloads: [row(downloads, uuid), row(blocked, retry)] } });
    await until("native staging cleanup removes only successful metadata", async () => {
      const rows = (await nativeState()).downloads;
      const cleaned = rows.find((entry) => entry.filename === uuid + ".bin");
      const remaining = rows.find((entry) => entry.filename === retry + ".bin");
      return cleaned && !cleaned.stagingId && remaining?.stagingId === retry;
    });
    assert.ok(!existsSync(staging));
    assert.equal((await app.quit()).how, "quit");
    console.log("PASS restored WebKit staging is removed and unavailable staging keeps retry metadata");
  }
  if (!only || only === "--no-js-only") {
    app = await start("no-js");
    await until("page theme reported", async () => (await nativeState()).live?.a?.themeColor);
    assert.equal(await app.eval("return expo.modules.SolaraStoreAdapter.flush(3);", { timeout: 5000 }), "saved");
    await app.eval("setTimeout(() => { const end = Date.now() + 10000; while (Date.now() < end) {} }, 100); return true;");
    await sleep(250);
    requestQuit();
    await until("launch-look save depended on the stalled JavaScript thread", () =>
      existsSync(join(app.data, "launch-look.json")), 4500);
    checkLook();
    await until("native approval depended on the stalled JavaScript thread", () => app.output().includes("[quit-test] reply=true"), 1000);
    await until("app did not exit after the JavaScript thread recovered", () => app.exited, 13000);
    await app.quit();
    console.log("PASS quit saves launch look and approves termination with the JavaScript thread blocked");
  }
  success = true;
} finally {
  clearInterval(progressTimer);
  transfer?.destroy();
  server.closeAllConnections();
  server.close();
  if (app && (!success || app.alive)) await app.quit();
  if (success) rmSync(scratch, { recursive: true, force: true });
  else {
    for (const line of (app?.output() ?? "").split("\n").filter((line) => /\[quit-test\]|quit flush/.test(line))) console.error(line);
    console.error(`Native quit fixtures kept at ${scratch}`);
  }
}
