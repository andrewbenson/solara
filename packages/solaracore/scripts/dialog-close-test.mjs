import assert from "node:assert/strict";
import { cpSync, mkdtempSync } from "node:fs";
import { createServer } from "node:http";
import { join, resolve } from "node:path";
import { acceptanceProbe } from "../../../scripts/lib/acceptance-probe.mjs";
import { crashReportsForInstance, devtools, launch, session, sleep } from "../../../scripts/lib/instance.mjs";
import { pageProbe } from "../../../scripts/lib/page-probe.mjs";

const [binary, scratch] = process.argv.slice(2);
assert.ok(binary && scratch, "dialog-close-test.mjs <Debug app> <scratch directory>");
const root = mkdtempSync(join(resolve(scratch), "dialog-close-"));
let data;
const server = createServer((request, response) => {
  response.writeHead(200, { "Content-Type": "text/html", "Cache-Control": "no-store" });
  response.end(`<!doctype html><title>Dialog fixture</title><body>Keyboard target<script>
    window.keys = 0;
    onkeydown = event => { if (event.key === "x") keys++; };
    onmessage = event => {
      if (event.source !== opener || event.origin !== location.origin || event.data !== "queue" || !document.hidden) return;
      alert(location.pathname);
      opener.postMessage(location.pathname + ":" + document.visibilityState, location.origin);
    };
    window.ready = true;
  </script>`);
});
await new Promise(done => server.listen(0, "127.0.0.1", done));
const base = `http://127.0.0.1:${server.address().port}`;
const homeUrl = base + "/home";
let app, home;
const driver = acceptanceProbe(() => app);
const runs = [];

async function until(label, read) {
  for (const end = Date.now() + 15000; Date.now() < end; await sleep(75)) {
    assert.ok(app.alive, `browser exited while waiting for ${label}`);
    const result = await read();
    if (result) return result;
  }
  throw new Error("Timed out waiting for " + label);
}

function noCrash() {
  for (const { pid, launchedAt } of runs) assert.deepEqual(crashReportsForInstance(data, pid, launchedAt), []);
}

const tabAt = url => until(url, () => driver.read(s => Object.values(s.tabs).find(t => t.url === url)));
const numberOf = id => until("native window for " + id, async () => {
  const browser = await driver.browserOf(id);
  return browser && driver.engine("devWindowNumber", browser);
});
const dialogs = async number => JSON.parse(await driver.engine("devWindow", number, "children"))
  .filter(child => child.visible && child.title.includes("127.0.0.1"));

async function keyboard(tab, page) {
  await until("keyboard on " + tab.url, async () => {
    const selected = await driver.read(s => {
      const w = s.windows[tab.windowId];
      return s.ui.focusedWindowId === tab.windowId && w?.activeTabIds[w.profileId] === tab.id;
    });
    if (!selected) return false;
    const { windows } = await app.snapshot({ windowId: tab.windowId, fields: ["windows.firstResponder"] });
    return /RenderWidgetHostViewCocoa/.test(windows[0]?.firstResponder) && await page.eval("document.hasFocus() && window.ready");
  });
  const count = await page.eval("keys");
  await app.probe("input.key", { windowId: tab.windowId, key: "x", keyCode: 7, modifiers: [], responder: true });
  await until("native key received by " + tab.url, async () => await page.eval("keys") === count + 1);
}

async function start(first) {
  app = await launch(binary, { data, onboarded: true, probe: true, keepData: true,
    session: first ? session({ tabs: [{ id: "home", url: homeUrl }] }) : undefined });
  runs.push(app);
  const page = await app.page(homeUrl, { timeout: 30000 });
  const tab = await tabAt(homeUrl);
  assert.equal((await driver.probe("backgroundInstance")).hidden, true);
  await until("home mounted", () => driver.mounted(tab.id));
  home = { ...tab, page, number: await numberOf(tab.id) };
  if (first) {
    await driver.command("updateSettings", { warnBeforeClosingWindow: false, warnBeforeQuitting: false });
  }
  await driver.focus(tab.windowId);
  await driver.page(tab.id, "focus");
  await keyboard(home, page);
}

async function verify() {
  await sleep(350);
  await app.probe("probe.hello");
  assert.deepEqual(await dialogs(home.number), []);
  await keyboard(home, home.page);
  noCrash();
}

async function show(page, number, types) {
  const opened = [], closed = [];
  page.on("Page.javascriptDialogOpening", event => opened.push(event));
  page.on("Page.javascriptDialogClosed", event => closed.push(event));
  await page.send("Page.enable");
  assert.deepEqual(await dialogs(number), []);
  const script = types.map(type => type + '("' + type + '")').join(";");
  await page.eval(`setTimeout(() => { ${script} }, 0); true`);
  for (const [index, type] of types.entries()) {
    await until(type, () => opened[index]);
    assert.equal(opened[index].type, type);
    assert.equal(opened[index].message, type);
    assert.equal(opened[index].hasBrowserHandler, true);
    await until("visible native " + type, async () => (await dialogs(number)).length === 1);
    assert.equal(closed.length, index);
    if (index + 1 < types.length) await page.send("Page.handleJavaScriptDialog", { accept: true });
  }
}

async function gone(tab, targetId) {
  await until("tab and renderer target removed", async () =>
    await driver.read(s => !s.tabs[tab.id]) && !(await app.targets()).some(t => t.id === targetId));
}

async function profileWorker(profile) {
  const path = join(data, "fixture-ext");
  cpSync(join(import.meta.dirname, "fixtures/ext"), path, { recursive: true });
  const { id, error } = await driver.engine("exts.install", path, profile);
  assert.ok(id, error);
  const worker = await devtools(await until("profile worker", async () => (await app.targets()).find(t =>
    t.type === "service_worker" && t.url.startsWith(`chrome-extension://${id}/`))));
  await until("windows API", () => worker.eval("!!globalThis.chrome?.windows?.remove"));
  return worker;
}

async function visible(label, ...types) {
  const url = base + "/" + label;
  const profile = label === "profile" && await driver.command("createProfile", { name: "Work" });
  const separate = label === "window" || profile;
  if (separate) {
    const id = await driver.openWindow({ profileId: profile || "default", url });
    await pageProbe(app).waitForWindows(id);
    await driver.focus(id);
  } else if (label === "peek") {
    const { id } = await driver.drive("openPeek", { tabId: home.id, url });
    await until("Peek", () => driver.read(s => s.peeks[home.windowId]?.tabId === id));
  } else {
    await driver.openUrls([url], home.windowId);
  }
  const tab = await tabAt(url);
  await until("mounted " + label, () => driver.mounted(tab.id));
  if (label === "split") {
    const split = await driver.split([home.id, tab.id]);
    await driver.activate(tab.id);
    await until("both panes", () => driver.read(s => [home.id, tab.id].every(id => s.splits[split]?.tabIds.includes(id))));
  }
  const number = await numberOf(tab.id);
  const worker = profile && await profileWorker(profile);
  const page = await app.page(url);
  try {
    await until("visible page", () => page.eval("window.ready && !document.hidden"));
    if (label === "leave") {
      const prompts = [];
      page.on("Page.javascriptDialogOpening", event => prompts.push(event));
      await page.send("Page.enable");
      assert.equal(await page.eval('onbeforeunload = e => { e.preventDefault(); e.returnValue = ""; }; navigator.userActivation.hasBeenActive', { userGesture: true }), true);
      await pageProbe(app).navigate(tab.id, base + "/left");
      await until("leave question", () => prompts.length);
      assert.equal(prompts[0].type, "beforeunload");
      assert.equal(prompts[0].hasBrowserHandler, true);
      await page.send("Page.close");
      await page.send("Page.handleJavaScriptDialog", { accept: true });
      await gone(tab, page.target.id);
      assert.equal(prompts.length, 1);
      await verify();
      return;
    }
    await show(page, number, types);
    if (label === "navigate") {
      await pageProbe(app).navigate(tab.id, base + "/left");
      await until("replacement document", () => page.eval('location.pathname === "/left" && window.ready').catch(() => false));
      assert.deepEqual(await dialogs(number), []);
      await keyboard(tab, page);
    }
    if (profile) {
      const strip = (await driver.engine("tabStrips")).strips.find(s => s.profile === profile && s.tabs.some(t => t.key === tab.id));
      assert.ok(strip && Number.isInteger(strip.strip));
      await worker.eval(`chrome.windows.remove(${strip.strip}).then(() => true)`);
    } else if (separate) {
      await driver.engine("devWindow", number, "close-button");
    } else if (label === "peek") {
      assert.ok((await driver.drive("peekAction", { tabId: tab.id, operation: "dismiss" })).ok);
    } else {
      await driver.closeTab(tab.id);
    }
    await gone(tab, page.target.id);
    if (separate) await until("window removed", () => driver.read(s => !s.windows[tab.windowId]));
    await verify();
  } finally {
    page.close();
    if (worker) worker.close();
  }
}

async function background(label) {
  const url = base + "/" + label;
  assert.equal(await home.page.eval(`window.reply = ""; window.child = open(${JSON.stringify(url)}, "_blank");
    onmessage = e => { if (e.source === child && e.origin === location.origin) reply = e.data; }; !!child`, { userGesture: true }), true);
  const tab = await tabAt(url);
  assert.equal(tab.windowId, home.windowId);
  await driver.activate(tab.id);
  await until("same-origin child visible", () => home.page.eval("child.ready && !child.document.hidden"));
  const target = await until("child target", async () => (await app.targets()).find(t => t.url === url));
  const shown = label.startsWith("shown-");
  if (shown) {
    const page = await devtools(target);
    try {
      await show(page, home.number, ["alert"]);
    } finally {
      page.close();
    }
    await until("debugger detached", () => page.closed);
  }
  await driver.activate(home.id);
  await until("background child", () => home.page.eval("child.document.hidden"));
  await keyboard(home, home.page);
  if (!shown) {
    await home.page.eval('child.postMessage("queue", location.origin)');
    await until("alert returned while hidden", async () => await home.page.eval("reply") === "/" + label + ":hidden");
  }
  assert.deepEqual(await dialogs(home.number), []);
  let requested = false;
  if (label === "pending-request") {
    const result = await driver.drive("sleepFixture", { operation: "sleep", tabId: tab.id });
    assert.equal(typeof result.value, "boolean");
    requested = result.value;
    console.log("sleepFixture", requested, result.reason);
    if (!requested) {
      assert.ok(result.reason);
      assert.equal(await driver.read(s => s.live[tab.id]?.discarded), false);
      await verify();
    }
  }
  if (label === "reveal" || (label === "pending-request" && !requested)) {
    await driver.activate(tab.id);
    await until("queued alert shown", async () => (await dialogs(home.number)).length === 1);
  }
  if (label.endsWith("sleep")) {
    const worker = await profileWorker("");
    try {
      const matches = await worker.eval(`chrome.tabs.query({}).then(tabs => tabs.filter(t => t.url === ${JSON.stringify(url)}))`);
      assert.equal(matches.length, 1);
      const [child] = matches;
      assert.equal(child.active, false);
      assert.equal(child.discarded, false);
      assert.ok(Number.isInteger(child.id));
      assert.equal(await home.page.eval("child.document.hidden"), true);
      const result = await worker.eval(`chrome.tabs.discard(${child.id})`);
      assert.equal(result.id, child.id);
      assert.equal(result.discarded, true);
    } finally {
      worker.close();
    }
  }
  if (requested || label.endsWith("sleep")) {
    await until("discarded", () => driver.read(s => s.live[tab.id]?.discarded));
    await verify();
    await driver.activate(tab.id);
    await until("awake", async () => {
      assert.deepEqual(await dialogs(home.number), []);
      return driver.read(s => !s.live[tab.id]?.discarded && s.tabs[tab.id]?.url === url);
    });
    const awake = await app.page(url);
    try {
      await until("fresh document", async () => {
        assert.deepEqual(await dialogs(home.number), []);
        return awake.eval("window.ready && document.wasDiscarded && !document.hidden").catch(() => false);
      });
      assert.deepEqual(await dialogs(home.number), []);
      await keyboard(tab, awake);
    } finally {
      awake.close();
    }
    noCrash();
  }
  await driver.closeTab(tab.id);
  await gone(tab, target.id);
  await verify();
}

async function quit() {
  const result = await app.quit();
  assert.equal(result.how, "quit");
  assert.ok(app.exited);
  await sleep(1000);
  noCrash();
}

async function restore() {
  await show(home.page, home.number, ["alert"]);
  await quit();
  home.page.close();
  app = home = undefined;
  await start(false);
  await verify();
}

const cases = [
  ["alert", visible, "alert"],
  ["confirm", visible, "confirm"],
  ["prompt", visible, "prompt"],
  ["reveal", background],
  ["pending-close", background],
  ["shown-then-hidden", background],
  ["pending-request", background],
  ["pending-sleep", background],
  ["shown-sleep", background],
  ["navigate", visible, "prompt"],
  ["leave", visible],
  ["twice", visible, "alert", "confirm"],
  ["split", visible, "alert"],
  ["peek", visible, "prompt"],
  ["window", visible, "alert"],
  ["profile", visible, "confirm"],
  ["quit and restore", restore],
];

const failed = [];
try {
  for (const [label, run, ...types] of cases) {
    data = join(root, label.replaceAll(" ", "-"));
    runs.length = 0;
    app = home = undefined;
    const errors = [];
    try {
      await start(true);
      await run(label, ...types);
    } catch (error) {
      errors.push(error);
    }
    try {
      home?.page.close();
      if (app) await quit();
    } catch (error) {
      errors.push(error);
    }
    try {
      noCrash();
    } catch (error) {
      errors.push(error);
    }
    if (errors.length) {
      failed.push(label);
      console.error("FAIL", label, data, ...errors);
    } else {
      console.log("PASS", label);
    }
  }
} finally {
  server.close();
}
console.log(`Summary: ${cases.length - failed.length} passed, ${failed.length} failed of ${cases.length}`, failed);
if (failed.length) process.exitCode = 1;
