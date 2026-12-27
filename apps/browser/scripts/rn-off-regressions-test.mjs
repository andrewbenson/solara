import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { mkdtempSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { promisify } from "node:util";
import { assertNativeLaunch, attach, session, sleep } from "../../../scripts/lib/instance.mjs";

const [binary, feature] = process.argv.slice(2);
assert.ok(binary && ["pristine", "chromium", "webkit", "escape", "drop", "ticks", "disabled", "cross"].includes(feature),
  "node apps/browser/scripts/rn-off-regressions-test.mjs <Debug app> pristine|chromium|webkit|escape|drop|ticks|disabled|cross");
const scratch = mkdtempSync(join(tmpdir(), "ac-rn-off-"));
const data = join(scratch, "data");
const engine = feature === "webkit" ? "webkit" : "chromium";
const ids = ["first", "second", "third", "fourth", "fifth"];
let loaded = false;
const server = createServer((req, res) => {
  if (req.url === "/ready") {
    loaded = true;
    return res.end();
  }
  res.writeHead(200, { "Content-Type": "text/html", Connection: "close" });
  res.end(`<!doctype html><title>Fixture</title><audio loop preload="none"></audio><script>
    window.escapes = 0;
    addEventListener("keydown", event => { if (event.key === "Escape") window.escapes++ }, true);
    const audio = document.querySelector("audio");
    const bytes = new Uint8Array(8044).fill(128);
    bytes.set([82,73,70,70,100,31,0,0,87,65,86,69,102,109,116,32,16,0,0,0,1,0,1,0,64,31,0,0,64,31,0,0,1,0,8,0,100,97,116,97,64,31,0,0]);
    audio.src = URL.createObjectURL(new Blob([bytes], {type:"audio/wav"}));
    if (location.pathname === "/first") fetch("/ready");
  </script>`);
});
await new Promise(done => server.listen(0, "127.0.0.1", done));
const url = "http://127.0.0.1:" + server.address().port + "/";
const fixture = join(scratch, "fixture.json");
writeFileSync(fixture, JSON.stringify(session({
  tabs: ids.map(id => ({ id, url: url + id, engine, title: id, muted: feature === "pristine" && id === "first" })),
  settings: { tabLayout: "sidebar", tabReorderHaptics: feature !== "disabled" },
})));
let app;
async function start(seed) {
  loaded = false;
  const { stdout } = await promisify(execFile)("scripts/agent/ac", ["launch", resolve(binary), "--onboarded", "--data", data,
    "--switch", "--disable-audio-output", "--switch", "--autoplay-policy=no-user-gesture-required",
    ...(seed ? ["--session", fixture] : [])],
    { env: { ...process.env, AC_PROBE: "1", AC_KEEP_DATA: "1" }, timeout: 570000 });
  console.log(stdout.trim());
  app = attach(data);
  await app.waitForSnapshot({ windowId: "w1", fields: ["windows.tabIds"] }, s => s.windows[0]?.tabIds?.includes("first"));
  assertNativeLaunch(await app.probe("storeUnavailable.state"));
  if (engine === "webkit") {
    for (const end = Date.now() + 90000; !loaded && app.alive && Date.now() < end; ) await sleep(100);
    assert.ok(loaded, "WebKit audio fixture did not load");
  }
}
const action = (action, args = {}) => app.probe("driver.b", { windowId: "w1", action, ...args }, { timeout: 5000 });
const mute = (name = "pageMute") => action(name, { tabId: "first" });
async function expectMute(on) {
  let last;
  for (const end = Date.now() + 10000; Date.now() < end && app.alive; await sleep(100)) {
    last = await mute();
    if (last.ready && last.engine === engine && last.stored === on && last.muted === on &&
        (engine !== "webkit" || last.element === String(on))) {
      assert.equal(last.reactNative, false);
      console.log(last);
      return;
    }
  }
  assert.fail("expected mute " + on + ", got " + JSON.stringify(last));
}
async function waitForFixture(page) {
  for (const end = Date.now() + 10000; Date.now() < end && app.alive; await sleep(100)) {
    if (await page.eval("window.escapes === 0 && !!document.querySelector('audio')?.src").catch(() => false)) return;
  }
  assert.fail("fixture did not load");
}
async function playback() {
  const page = await app.page(url + "first");
  try {
    await waitForFixture(page);
    assert.equal(await page.eval("document.querySelector('audio').play().then(() => !document.querySelector('audio').paused)", { userGesture: true, timeout: 45000 }), true);
  } finally { page.close(); }
}
async function pristine() {
  await playback();
  await sleep(500);
  const expression = `(id)[(id)[(id)[NSClassFromString(@"SolaraCoreWebView") liveViewForTransferKey:@"first"] valueForKey:@"tab"] valueForKey:@"muted"]`;
  const { stdout } = await promisify(execFile)("xcrun", ["lldb", "--batch", "--attach-pid", String(app.pid),
    "-o", "script lldb.process.SetSelectedThread(next(t for t in lldb.process if t.GetQueueName() == 'com.apple.main-thread'))", "-o", "expression -l objc++ -O -- " + expression, "-o", "process detach"], { timeout: 65000 });
  const value = stdout.split("\n").map(line => line.trim()).find(line => /^[01]$/.test(line));
  assert.ok(value, "LLDB could not read the live tab mute bit");
  assert.equal(value, "1", "stored mute after Chromium playback");
}
async function media() {
  await expectMute(false);
  if (engine === "chromium") await playback();
  await mute("togglePageMute");
  await expectMute(true);
  assert.equal((await app.quit()).how, "quit");
  app = null;
  await start(false);
  const failures = [];
  try { await expectMute(true); } catch (e) { failures.push(e.message); }
  if (engine === "chromium") {
    await playback();
    try { await expectMute(true); } catch (e) { failures.push(e.message); }
  }
  await mute("togglePageMute");
  await expectMute(false);
  await mute("togglePageMute");
  await expectMute(true);
  assert.equal((await mute("clearPageMute")).stored, true);
  try { await expectMute(true); } catch (e) { failures.push(e.message); }
  await mute("togglePageMute");
  await sleep(350);
  await expectMute(false);
  await mute("clearPageMute");
  await sleep(350);
  await expectMute(false);
  assert.deepEqual(failures, []);
}
async function crossWindow() {
  const { value: { frame } } = await action("sidebarColumn");
  const { windowId, tabId } = await action("sidebarDragWindow", { opposite: true });
  await sleep(2500);
  const args = { fields: ["windows.tabIds", "root.haptics"] };
  const before = await app.waitForSnapshot(args, s => s.windows.some(w => w.id === windowId && w.tabIds.includes(tabId)));
  await action("sidebarDragToWindow", { windowId, tabId, targetWindowId: "w1", opposite: true,
    x: Math.round(frame[0] + frame[2] / 2), y: Math.round(frame[1] + frame[3] / 2) });
  const after = await app.waitForSnapshot(args, s => s.windows.some(w => w.id === "w1" && w.tabIds.includes(tabId)));
  assert.ok(after.haptics.shell.suppressed > before.haptics.shell.suppressed);
  assert.equal(after.haptics.performed, 0);
}
async function drag(cancel) {
  const snapshot = () => app.waitForSnapshot({ windowId: "w1", tabDrag: true, fields: ["windows.tabIds", "windows.sidebarDrag", "root.haptics"] },
    s => s.windows[0]?.sidebarDrag?.items.filter(i => i.kind === "row" && i.h > 0).length >= 4);
  if (cancel) {
    const page = await app.page(url + "first");
    try { await waitForFixture(page); } finally { page.close(); }
  }
  await action("fakeActiveClicks");
  const rows = [];
  for (const id of ids) {
    let frame;
    for (const end = Date.now() + 5000; Date.now() < end && app.alive; await sleep(80)) {
      ({ frame } = await app.probe("sidebar.row", { windowId: "w1", id }, { timeout: 1500 }));
      if (frame?.height > 0 && frame.width > 0) break;
    }
    assert.ok(frame?.height > 0 && frame.width > 0, "visible row " + id);
    rows.push(frame);
  }
  const x = Math.round(rows[0].x + rows[0].width / 2);
  const mouse = async (phase, y) => {
    await action("windowMouse", { phase, x, y: Math.round(y) });
    await sleep(160);
  };
  const y = rows[0].y + rows[0].height / 2;
  await mouse("down", y);
  await mouse("dragged", y + 8);
  let last = await snapshot();
  assert.ok(last.windows[0].sidebarDrag.active);
  let target = y;
  const ticks = [];
  for (const row of rows.slice(1, cancel || feature === "drop" ? 2 : 4)) {
    target = row.y + row.height * 0.85;
    await mouse("dragged", target);
    const next = await snapshot();
    const gap = next.windows[0].sidebarDrag.gapKey;
    assert.ok(gap && gap !== last.windows[0].sidebarDrag.gapKey, "changed valid gap");
    ticks.push(next.haptics.shell.suppressed - last.haptics.shell.suppressed);
    last = next;
  }
  async function escape() {
    const key = await app.probe("input.key", { windowId: "w1", key: "\u001b", keyCode: 53, modifiers: [], focus: "page", send: true });
    assert.equal(key.handledBy, "sent");
    await sleep(250);
  }
  if (cancel) await escape();
  const held = (await snapshot()).windows[0].sidebarDrag;
  await mouse("up", target);
  await sleep(650);
  const after = await snapshot();
  const order = after.windows[0].tabIds;
  console.log({ ticks, active: held.active, escaping: held.escaping, order });
  assert.equal(after.haptics.performed, 0);
  if (cancel) {
    const page = await app.page(url + "first");
    try {
      assert.deepEqual([held.active, held.escaping, order], [false, false, ids]);
      assert.equal(await page.eval("window.escapes"), 0);
      await escape();
      assert.equal(await page.eval("window.escapes"), 1, "idle Escape reaches the page");
    } finally { page.close(); }
  } else if (feature === "drop") {
    assert.deepEqual(order, ["second", "first", "third", "fourth", "fifth"]);
  } else {
    assert.deepEqual(order, ["second", "third", "fourth", "first", "fifth"]);
    assert.deepEqual(ticks, feature === "disabled" ? [0, 0, 0] : [1, 1, 1]);
  }
}
try {
  await start(true);
  if (feature === "pristine") await pristine();
  else if (["chromium", "webkit"].includes(feature)) await media();
  else if (feature === "cross") await crossWindow();
  else await drag(feature === "escape");
  console.log("PASS", feature);
} finally {
  server.close();
  if (app?.alive) await app.quit();
}
