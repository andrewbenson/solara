import assert from "node:assert/strict";
import { writeFile } from "node:fs/promises";
import { resolve } from "node:path";
import { createServer } from "node:http";
import { attach } from "../../../scripts/lib/instance.mjs";
import { acceptanceProbe } from "../../../scripts/lib/acceptance-probe.mjs";
import { pageProbe } from "../../../scripts/lib/page-probe.mjs";
import { setTimeout as sleep } from "node:timers/promises";
import { escapeHtml } from "../../../scripts/lib/fixture-html.mjs";

const [data, mode] = process.argv.slice(2);
assert.ok(data && ["safe", "normal"].includes(mode), "usage: draft-sleep-probe.mjs <data> <safe|normal>");
const app = attach(data);
const driver = acceptanceProbe(() => app);
const pages = pageProbe(app);
let uploading = false;
const server = createServer((request, response) => {
  if (request.method === "POST" && request.url === "/upload") {
    request.once("data", () => { uploading = true; request.pause(); });
    response.on("close", () => { uploading = false; });
    return;
  }
  response.writeHead(200, { "Content-Type": "text/html", "Cache-Control": "no-store" });
  response.end(`<!doctype html><title>${escapeHtml(request.url)}</title><input id="draft" value="old"><input id="file" type="file"><div style="height:5000px"></div>`);
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const base = `http://127.0.0.1:${server.address().port}`;
try {
  const until = async (label, read) => {
    for (const end = Date.now() + 14000; Date.now() < end; await sleep(150)) {
      const value = await read();
      if (value) return value;
    }
    throw new Error(label);
  };
  const windowId = await until("fixture window", () => driver.windowFor());
  const drive = (operation, tabId) => driver.drive("sleepFixture", { windowId, operation, tabId }).then(result => result.value);
  assert.equal((await driver.drive("workspaceStatus", { windowId })).safeMode, mode === "safe");
  assert.equal(JSON.parse(await drive("status")).running, mode === "normal");
  const add = async suffix => {
    const id = await pages.openTab(windowId, base + suffix);
    await until("fixture page ready", async () => await driver.mounted(id)
      && await driver.read(state => state.live[id]?.isLoading === false && state.tabs[id]?.url === base + suffix));
    return id;
  };
  const auto = await add("/auto-dirty");
  const manual = await add("/manual-dirty");
  const upload = await add("/upload");
  const file = resolve(data, "upload-fixture.bin");
  await writeFile(file, Buffer.alloc(8 * 1024 * 1024, 42));
  const sender = await app.page(base + "/upload");
  try {
    const { root } = await sender.send("DOM.getDocument");
    const { nodeId } = await sender.send("DOM.querySelector", { nodeId: root.nodeId, selector: "#file" });
    await sender.send("DOM.setFileInputFiles", { nodeId, files: [file] });
    await sender.eval('void fetch("/upload", { method: "POST", body: document.querySelector("#file").files[0] })');
    await until("upload started", () => uploading);
  } finally { sender.close(); }
  const clean = await add(mode === "safe" ? "/clean" : "/start");
  if (mode === "normal") {
    await pages.navigate(clean, base + "/clean");
    await until("clean navigation", () => driver.read(s => s.tabs[clean]?.url === base + "/clean" && s.live[clean]?.canGoBack && !s.live[clean]?.isLoading));
  }
  const control = await app.page(base + "/clean");
  let history;
  try {
    history = await control.eval("scrollTo(0, 850); history.length");
    assert.equal(await control.eval("scrollY"), 850);
  } finally { control.close(); }
  await add("/shown");
  for (const suffix of ["/auto-dirty", "/manual-dirty"]) {
    const page = await app.page(base + suffix);
    try {
      assert.equal(await page.eval('document.querySelector("#draft").value = "fixture draft"; document.querySelector("#draft").value !== document.querySelector("#draft").defaultValue'), true);
    } finally { page.close(); }
  }
  await sleep(900);
  await until("hidden fixtures eligible", async () => {
    const observations = await Promise.all([auto, manual, clean].map(id => driver.page(id, "reasonsNotToSleep")));
    return observations.every(reasons => reasons?.length === 0);
  });
  const discarded = id => driver.read(s => !!s.live[id]?.discarded);
  assert.equal(await discarded(clean), false);
  assert.equal(await drive("sleep", upload), false);
  if (mode === "safe") assert.equal(await drive("sleep", clean), false);
  const manualSlept = await drive("sleep", manual);
  try {
    const grace = JSON.parse(await drive("status")).launchGraceMs;
    if (mode === "normal" && grace > 0) await sleep(grace + 100);
    await drive("pressure:critical");
    const { slept } = JSON.parse(await drive("sweep"));
    if (mode === "safe") assert.deepEqual(slept, []);
    else assert.ok(slept.includes(clean), "the clean control should sleep");
    assert.equal(uploading, true);
    for (const id of [auto, manual, upload]) assert.equal(await discarded(id), false);
    assert.equal(await discarded(clean), mode === "normal");
    assert.deepEqual({ manualSlept, automaticSlept: slept.includes(auto) },
      { manualSlept: false, automaticSlept: false }, "both draft tabs should stay awake");
  } finally { await drive("pressure:normal"); }
  if (mode === "normal") {
    await driver.activate(clean);
    await until("clean wake", async () => !(await discarded(clean)) && await driver.read(s => !s.live[clean]?.isLoading));
    const awake = await app.page(base + "/clean");
    try {
      await until("restored scroll", async () => await awake.eval("scrollY") === 850);
      assert.equal(await awake.eval("history.length"), history);
      assert.equal(await awake.eval("document.title"), "/clean");
    } finally { awake.close(); }
    await driver.page(clean, "goBack");
    await until("restored previous entry", () => driver.read(s => s.tabs[clean]?.url === base + "/start" && s.live[clean]?.canGoForward));
  }
  console.log(`PASS ${mode} mode preserves both drafts and the upload. Clean control ${mode === "normal" ? "slept and restored scroll and history" : "stayed awake"}.`);
} finally {
  server.closeAllConnections();
  await new Promise((done) => server.close(done));
}
