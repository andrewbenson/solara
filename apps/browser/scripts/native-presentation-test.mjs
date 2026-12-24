import { sidebarPosition, sidebarSession } from "./sidebar-position-test.mjs";
import { escapeHtml } from "../../../scripts/lib/fixture-html.mjs";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { join, resolve } from "node:path";
import { assertNativeLaunch, launch, session, sleep } from "../../../scripts/lib/instance.mjs";

const [appArg, outArg, shots] = process.argv.slice(2);
assert.ok(appArg && outArg, "usage: node native-presentation-test.mjs <Debug app> <output directory> [--shots]");
const appPath = resolve(appArg);
const output = resolve(outArg);
assert.equal(execFileSync("/usr/libexec/PlistBuddy", ["-c", "Print CFBundleIdentifier", join(appPath, "Contents/Info.plist")], { encoding: "utf8" }).trim(), "network.benson.solara.dev");
assert.equal(existsSync(join(output, "data")), false, "use a fresh output directory");
mkdirSync(output, { recursive: true });
process.env.AC_UITEST_WAIT ??= "120";
const server = createServer((req, res) => {
  res.writeHead(200, { "content-type": "text/html" });
  res.end(`<!doctype html><title>${escapeHtml(req.url)}</title><style>html{background:#204060}body{height:9000px;margin:0;color:white;font:24px sans-serif}a{display:block;padding:30px}</style><a href="https://example.com/">presentation ${escapeHtml(req.url)}</a><input id="field"><script>document.addEventListener('keydown',e=>{if(e.key==='f')document.documentElement.requestFullscreen()});</script>`);
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const base = `http://127.0.0.1:${server.address().port}`;
const evidence = { checks: [], failures: [], samples: [] };
const nativeLayout = process.env.SOLARA_NATIVE_WINDOW_LAYOUT !== "0";
let app;
const connections = [];
const fixtureAction = (action, args = {}) => app.probe("layout.fixture", { action, ...args });
const layoutFixture = (action, args = {}) => fixtureAction(action, { windowId: "w1", ...args });
const read = () => layoutFixture("describe").catch((error) => {
  if (!["windowGone", "notReady"].includes(error.code)) throw error;
  return null;
});
const pageAction = (action, args = {}) => app.probe("page.driver", { action, windowId: "w1", ...args });
const activate = (tabId) => pageAction("activate", { tabId });
const closeTab = (tabId) => pageAction("closeTab", { tabId });
const reportFullscreen = (tabId, entered) => app.probe("page.inspect", { action: "fullscreen", windowId: "w1", tabId, entered });
async function until(label, readValue, accepts, timeout = 20000) {
  const deadline = Date.now() + timeout;
  let last;
  while (Date.now() < deadline) {
    assert.ok(app.alive, `${label}: instance exited`);
    last = await readValue();
    if (accepts(last)) return last;
    await sleep(100);
  }
  throw new Error(`${label}: deadline; last ${JSON.stringify(last)}`);
}
async function sample(label, accepts = () => true) {
  const shell = await until(label, read, (shell) => shell?.nativeLayout === nativeLayout && shell.layout?.current && accepts(shell.layout, shell));
  if (nativeLayout) {
    assert.ok(shell.layout.maxError <= 0.5, `${label}: native endpoints ${JSON.stringify(shell.layout.errors)}`);
    assert.deepEqual((shell.layout.missing ?? []).filter(name=>name.startsWith("page:")||name.startsWith("pane:")), [], `${label}: every native page/pane endpoint exists`);
    for (const [id, leaf] of Object.entries(shell.split?.leaves ?? {})) {
      const overlay = shell.split.overlays?.[id];
      if (!overlay || overlay.hidden) continue;
      assert.ok(leaf.window.every((v, i) => Math.abs(v - overlay.window[i]) <= 0.5), `${label}: ${id} page/overlay endpoints`);
    }
  }
  evidence.samples.push({ label, shell });
  return shell.layout;
}
async function check(label, body) {
  try {
    await body();
    evidence.checks.push(label);
    console.log(`PASS ${label}`);
  } catch (error) {
    evidence.failures.push({ label, error: String(error.stack ?? error) });
    process.exitCode = 1;
    console.error(`FAIL ${label}: ${error.message}`);
  }
}
const registrations = async () => (await fixtureAction("registrations"))
  .map(({ tabId, sessionGeneration, registrationGeneration, ready }) =>
    ({ tabId, sessionGeneration, registrationGeneration, browserId: ready?.browserId ?? null }))
  .sort((a, b) => a.tabId.localeCompare(b.tabId));
async function page(path) {
  const connection = await app.page(target => target.url === `${base}${path}`, { timeout: 20000 });
  connections.push(connection);
  return connection;
}
async function readyPage(connection) {
  await until("active fixture document committed", () => connection.eval("({url:location.href,ready:document.readyState,field:!!document.getElementById('field')})"),
    state => state.url.startsWith(`${base}/`) && state.ready === "complete" && state.field);
}
async function scroll(connection, direction) {
  await readyPage(connection);
  const key = direction === "down" ? { key: "End", code: "End", windowsVirtualKeyCode: 35, nativeVirtualKeyCode: 119 } : { key: "Home", code: "Home", windowsVirtualKeyCode: 36, nativeVirtualKeyCode: 115 };
  for (const type of ["keyDown", "keyUp"]) await connection.send("Input.dispatchKeyEvent", { type, ...key });
}
const key = (spec) => app.probe("input.key", { windowId: "w1", ...spec });
async function focusPage(tabId = "a") {
  assert.equal((await layoutFixture("focusPage", { tabId })).focused, true);
}
const windowState = async () => (await app.snapshot({ windowId: "w1", shortcuts: true })).windows[0];
async function focusedAddress(tabId) {
  return until(`focused address field for ${tabId}`, async () => {
    const snapshot = await app.snapshot({ windowId: "w1", shortcuts: true });
    const window = snapshot.windows.find((entry) => entry.id === "w1");
    return snapshot.consistent && window?.selectedTabId === tabId && window.firstResponder === "NSTextView"
      ? window.shortcutFields?.find((field) => field.value === `${base}/${tabId}`)
      : null;
  }, Boolean, 2000);
}
async function closeFields() {
  await layoutFixture("closeFields");
  await key({ key: "\u001b", keyCode: 53, modifiers: [] });
}
async function enterFullscreen(connection, id) {
  await readyPage(connection);
  await connection.eval("document.documentElement.requestFullscreen().then(()=>true)", { userGesture: true });
  await sample(`renderer fullscreen ${id}`, (layout) => layout.fullscreenTabId === id);
}
const engineFullscreen = () => layoutFixture("fullscreenState");
async function engineFullscreenExited(label) {
  const state = await until(label, engineFullscreen, (state) => state.fullScreen === false && !state.pageFullScreen?.transitioning);
  evidence.samples.push({ label, engineWindow: state });
}
async function exitFullscreen(connection) {
  await connection.eval("document.fullscreenElement?document.exitFullscreen().then(()=>true):true");
  await sample("renderer fullscreen exited", (layout) => layout.fullscreenTabId === null && !layout.windowTransitioning);
  await engineFullscreenExited("engine fullscreen exit settled");
}
try {
  app = await launch(appPath, {
    data: join(output, "data"), onboarded: true, probe: true, keepData: true,
    session: session(sidebarSession({ windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
      tabs: [{ id: "a", url: `${base}/a`, title: "A" }, { id: "b", url: `${base}/b`, title: "B" }],
      settings: { hideToolbarWhileScrolling: true, bookmarksBar: "always", warnBeforeClosingWindow: false, warnBeforeClosingLastTab: false, sleepInactiveTabs: false, developerMode: { default: { on: ["127.0.0.1"], off: [], reload: "reload" } } } })),
    env: { SOLARA_NATIVE_WINDOW_LAYOUT: nativeLayout ? "1" : "0", SOLARA_FAKE_FULLSCREEN_MS: "400" },
  });
  await app.waitForSnapshot({ windowId: "w1" }, ({ windows }) => windows[0]?.shell?.contract);
  await layoutFixture("settings", { settings: { hideToolbarWhileScrolling: true, bookmarksBar: "always" } });
  const a = await page("/a");
  await readyPage(a);
  await sample("initial native presentation");
  await sleep(500);
  await a.eval("window.__toolbarResizes=[];addEventListener('resize',()=>window.__toolbarResizes.push({width:innerWidth,height:innerHeight,at:performance.now()}));true");
  await check("renderer scroll controls native toolbar and overlay tops", async () => {
    await focusPage();
    await a.eval("window.__toolbarResizes=[];true");
    await scroll(a, "down");
    const collapsed = await sample("collapsed", (layout) => layout.toolbarModes?.a === "collapsed" && Math.abs(layout.presentationFacts.a.top - 20) <= 0.5);
    assert.equal(collapsed.presentationFacts.a.scrolledDown, true);
    assert.ok(collapsed.shownTops.a > collapsed.presentationFacts.a.top);
    await sleep(150);
    const hideResizes = await a.eval("window.__toolbarResizes");
    await a.eval("window.__toolbarResizes=[];true");
    await scroll(a, "up");
    await sample("shown", (layout) => layout.toolbarModes?.a === "shown" && Math.abs(layout.presentationFacts.a.top - layout.shownTops.a) <= 0.5);
    await sleep(150);
    const showResizes = await a.eval("window.__toolbarResizes");
    evidence.rendererResizes = { hide: hideResizes, show: showResizes };
    assert.ok(hideResizes.length <= 1, `hide resized the renderer ${hideResizes.length} times: ${JSON.stringify(hideResizes)}`);
    assert.ok(showResizes.length <= 1, `show resized the renderer ${showResizes.length} times: ${JSON.stringify(showResizes)}`);
  });
  await check("⌘L focuses the address field of the scrolled page", async () => {
    await focusPage();
    await scroll(a, "down");
    await sample("toolbar collapsed before address focus", (layout) => layout.toolbarModes.a === "collapsed");
    await key({ key: "l", keyCode: 37, modifiers: ["command"] });
    await sample("address focus reveals the toolbar", (layout) => layout.toolbarModes.a === "shown");
    evidence.scrolledAddressFocus = await focusedAddress("a");
  });
  await closeFields();
  await activate("b");
  const b = await page("/b");
  await readyPage(b);
  await activate("a");
  for (const spec of [{ key: "l", keyCode: 37, modifiers: ["command"] }, { key: "f", keyCode: 3, modifiers: ["command"] }]) {
    await check(`scroll then ⌘${spec.key.toUpperCase()} and switch preserves the newest field focus`, async () => {
      await closeFields();
      await activate("a");
      await sample("a selected", (layout) => layout.selectedTabId === "a");
      await focusPage();
      await scroll(a, "up");
      await sample("scroll reset", (layout) => layout.toolbarModes.a === "shown");
      await scroll(a, "down");
      await sample("scroll hidden before command", (layout) => layout.toolbarModes.a === "collapsed");
      await key({ ...spec });
      await sample("command reveal", (layout) => layout.toolbarModes.a === "shown");
      await app.probe("input.switchThenKey", { windowId: "w1", tabId: "b", delay: 0, key: spec.key === "l" ? "address" : "find" });
      await sample("new command target", (layout) => layout.selectedTabId === "b" && layout.toolbarModes.b === "shown");
      await sleep(450);
      const responder = await windowState();
      if (spec.key === "l") evidence.commandBarFocusTrace = (await windowState()).shortcuts?.focusTrace;
      if (spec.key === "l") evidence.switchedAddressFocus = await focusedAddress("b");
      assert.ok(responder.firstResponder && !["RenderWidgetHostViewCocoa", "NSWindow", "SolaraCoreNSWindow"].includes(responder.firstResponder), JSON.stringify(responder));
      await closeFields();
    });
  }
  await app.probe("page.inspect", { action: "split", windowId: "w1", tabs: ["a", "b"] });
  await sample("split installed", (layout) => layout.panes.a && layout.panes.b);
  const splitRegistrations = await registrations();
  assert.ok(splitRegistrations.filter((row) => ["a", "b"].includes(row.tabId)).every((row) => row.registrationGeneration > 0 && row.browserId !== null));
  await check("actual renderer fullscreen in the focused split pane preserves sibling pages", async () => {
    await activate("a");
    await sample("a selected for renderer fullscreen", (layout) => layout.selectedTabId === "a");
    await focusPage("a");
    await enterFullscreen(a, "a");
    const layout = await sample("focused split fullscreen geometry", (layout) => layout.fullscreenTabId === "a");
    assert.ok(layout.panes.a && layout.panes.b, "both pane hosts survive the cover");
    assert.ok(layout.pages.a[2] >= layout.pages.b[2]);
    assert.equal(await b.eval("document.visibilityState"), "visible");
    assert.deepEqual(await registrations(), splitRegistrations);
    await exitFullscreen(a);
    assert.deepEqual(await registrations(), splitRegistrations);
  });
  await check("Chrome rejects background fullscreen; current native facts cover an unfocused split pane without changing focus", async () => {
    await activate("a");
    await sample("a selected before background request", (layout) => layout.selectedTabId === "a");
    const rejected = await b.eval("document.documentElement.requestFullscreen().then(()=>({granted:true}),error=>({granted:false,name:error.name,message:error.message}))", { userGesture: true });
    evidence.unfocusedRendererRequest = rejected;
    assert.equal(rejected.granted, false, "Chrome refuses the unfocused document request");
    await sample("background renderer request rejected", (layout) => layout.fullscreenTabId === null && layout.selectedTabId === "a");
    assert.equal(await b.eval("!!document.fullscreenElement"), false);
    const focusBefore = { pages: await Promise.all([a.eval("document.hasFocus()"), b.eval("document.hasFocus()")]), responder: (await windowState()).firstResponder };
    const accepted = (await reportFullscreen("b", true)).accepted;
    assert.equal(accepted, true, "the current pooled registration accepts its native fullscreen fact");
    const layout = await sample("native unfocused split fullscreen fact", (layout) => layout.fullscreenTabId === "b" && layout.selectedTabId === "a");
    assert.ok(layout.panes.a && layout.panes.b, "both pane hosts survive the native cover");
    assert.ok(layout.pages.b[2] >= layout.pages.a[2]);
    assert.equal(await a.eval("document.visibilityState"), "visible");
    assert.deepEqual(await registrations(), splitRegistrations);
    const focusAfter = { pages: await Promise.all([a.eval("document.hasFocus()"), b.eval("document.hasFocus()")]), responder: (await windowState()).firstResponder };
    assert.deepEqual(focusAfter, focusBefore, "native presentation facts preserve the current responder");
    evidence.unfocusedNativeFact = { tabId: "b", name: "onFullscreen", accepted, selectedTabId: layout.selectedTabId, focusBefore, focusAfter };
    assert.equal((await reportFullscreen("b", false)).accepted, true);
    await sample("native unfocused fullscreen fact cleared", (layout) => layout.fullscreenTabId === null && layout.selectedTabId === "a");
  });
  await check("closing an actual renderer fullscreen split tab removes its facts and restores the surviving pane", async () => {
    await activate("b");
    await sample("b selected for renderer fullscreen close", (layout) => layout.selectedTabId === "b");
    await focusPage("b");
    await enterFullscreen(b, "b");
    await closeTab("b");
    await sample("fullscreen tab closed", (layout) => layout.fullscreenTabId === null && layout.selectedTabId === "a" && !layout.presentationFacts.b);
    await engineFullscreenExited("engine fullscreen tab close settled");
    await assert.rejects(reportFullscreen("b", true), { code: "invalidArgument" });
    const remaining = (await registrations()).find((row) => row.tabId === "a");
    assert.deepEqual(remaining, splitRegistrations.find((row) => row.tabId === "a"));
  });
  await check("Peek fullscreen closes without replacing the source page", async () => {
    const before = (await registrations()).find((row) => row.tabId === "a");
    const { id: peek } = await layoutFixture("openPeek", { tabId: "a", url: `${base}/peek` });
    const peekPage = await page("/peek");
    await focusPage(peek);
    await enterFullscreen(peekPage, peek);
    const layout = await sample("Peek fullscreen cover", (layout) => layout.fullscreenTabId === peek);
    assert.ok(layout.panes.a, "source pane remains mounted under Peek fullscreen");
    await closeTab(peek);
    await sample("Peek closed", (layout) => layout.fullscreenTabId === null && layout.selectedTabId === "a" && !layout.presentationFacts[peek]);
    await engineFullscreenExited("engine fullscreen Peek close settled");
    assert.deepEqual((await registrations()).find((row) => row.tabId === "a"), before);
  });
  await check("resize during acted Spaces transitions keeps window policy separate", async () => {
    for (const entered of [true, false]) {
      await layoutFixture("simulateSpaces", { entered });
      await sample("Spaces transitioning", (layout) => layout.windowTransitioning);
      await layoutFixture("resize", { wide: !entered });
      const layout = await sample("Spaces settled", (layout) => !layout.windowTransitioning && layout.windowFullscreen === entered);
      assert.equal(layout.fullscreenTabId, null);
      assert.equal(layout.toolbarModes.a, "shown");
    }
  });
  await check("only a hidden dock in Spaces removes the page frame", async () => {
    const before = await registrations();
    evidence.frameCaptures = {};
    async function frame(spaces, open, topTabs) {
      const label = [spaces ? "Spaces" : "window", topTabs ? "strip" : "sidebar", open ? "shown" : "hidden"].join(" ");
      const layout = await sample(label, (layout, shell) =>
        !layout.windowTransitioning && layout.windowFullscreen === spaces && layout.topTabs === topTabs &&
        shell.sidebarDock?.moving === false && shell.sidebarDock.dock === Number(open));
      if (!topTabs) assert.equal(layout.sidebarPosition, sidebarPosition, label);
      const [, , width, height] = layout.bounds;
      const [x, y, w, h] = layout.actual.card;
      const leaf = evidence.samples.at(-1).shell.split.leaves.a;
      assert.equal(leaf.radius, spaces && !open ? 0 : 10, label);
      if (spaces && !open) {
        assert.deepEqual(layout.actual.card, layout.bounds, label);
        assert.deepEqual(layout.toolbars.a, [0, 0, width, 41], label);
        const page = layout.actual["page:a"];
        assert.deepEqual(page, [0, layout.shownTops.a, width, height - layout.shownTops.a], label);
        assert.deepEqual(leaf.window, page, label);
      } else {
        assert.ok(x > 0 && y > 0 && x + w < width && y + h < height, label);
      }
      if (shots === "--shots" && !evidence.frameCaptures[label]) {
        const { artifact } = await app.probe("view.capture", { windowId: "w1" }, { timeout: 20000 });
        const name = label.replaceAll(" ", "-") + ".png";
        copyFileSync(join(app.data, artifact), join(output, name));
        evidence.frameCaptures[label] = name;
      }
    }
    for (const topTabs of [false, true]) {
      await layoutFixture("settings", { settings: { tabLayout: topTabs ? "top" : "sidebar", addressBar: "toolbar", sidebarIconsOnly: false } });
      await frame(false, true, topTabs);
      await layoutFixture("toggleSidebar");
      await frame(false, false, topTabs);
      await layoutFixture("simulateSpaces", { entered: true });
      await frame(true, false, topTabs);
      await layoutFixture("toggleSidebar");
      await frame(true, true, topTabs);
      await layoutFixture("toggleSidebar");
      await frame(true, false, topTabs);
      await layoutFixture("simulateSpaces", { entered: false });
      await frame(false, false, topTabs);
      await layoutFixture("toggleSidebar");
      await frame(false, true, topTabs);
    }
    assert.deepEqual(await registrations(), before);
  });
  await check("auto-hide keeps React Native off", async () => {
    assertNativeLaunch(await app.probe("storeUnavailable.state"));
    await sample("final coherent native layout");
  });
} catch (error) {
  evidence.error = String(error.stack ?? error);
  process.exitCode = 1;
  console.error(evidence.error);
} finally {
  for (const connection of connections) connection.close();
  if (app) await app.quit();
  await new Promise((done) => server.close(done));
  writeFileSync(join(output, "native-presentation-result.json"), JSON.stringify(evidence, null, 2));
  console.log(`evidence: ${output}`);
}
