import { monitorExit } from "./lib/monitor-exit.mjs";
import { jsLiteral } from "../../../scripts/lib/evalArgs.mjs";
import { escapeHtml } from "../../../scripts/lib/fixture-html.mjs";
import assert from "node:assert/strict";
import { execFile } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { promisify } from "node:util";
import { launchWithReactNative as launch, session, sleep } from "../../../scripts/lib/instance.mjs";

const earlyQuitCheck = "early Apple-event quit (10 launches)";
const checks = [earlyQuitCheck, "red close button", "Shift Command W", "File Close Window", "background reopen and activation refusal", "Dock delegate and activation callback ordering", "window menu and scripting exclusion", "live page and workspace identity", "Command N creates a distinct window", "private close", "two windows keep only the last", "rapid close preserves the last live workspace in both request orders", "live Chrome beforeunload activation and quit cancellation", "hidden Chrome beforeunload quit cancellation and background-tab adoption", "simulated update termination and relaunch", "hidden Apple-event quit and relaunch under both restore preferences"];
const args = process.argv.slice(2);
if (args.includes("--list")) {
  checks.forEach((check) => console.log(check));
  process.exit(0);
}
const appPath = args.find((arg) => !arg.startsWith("--"));
if (args.includes("--help")) {
  console.log("usage: node apps/browser/scripts/last-window-test.mjs <Debug Solara.app> [--keep-data] [--early-quit] | --list\nReads ac.native.state() on every query; null means the native workspace is unavailable and the leg cannot proceed.");
  process.exit(0);
}
if (!appPath || args.some((arg) => arg.startsWith("--") && !["--keep-data", "--early-quit"].includes(arg))) {
  console.error("usage: node apps/browser/scripts/last-window-test.mjs <Debug Solara.app> [--keep-data] [--early-quit] | --list");
  process.exit(2);
}
const scratch = mkdtempSync(join(tmpdir(), "solara-last-window-"));
const server = createServer((req, res) => {
  res.writeHead(200, { "content-type": "text/html" });
  res.end(`<title>${escapeHtml(req.url)}</title><input id="draft"><script>window.nonce=crypto.randomUUID();window.unloads=0;addEventListener("beforeunload",()=>window.unloads++);</script>`);
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const pageURL = (name) => `http://127.0.0.1:${server.address().port}/${name}`;
if (args.includes("--early-quit")) {
  const failures = [];
  const execute = promisify(execFile);
  for (let run = 1; run <= 10; run++) {
    const data = join(scratch, `early-${run}`);
    let instance;
    try {
      instance = await launch(resolve(appPath), { data, onboarded: true, keepData: true, ready: false, js: "live",
        session: session({ tabs: [{ id: "early-tab", url: pageURL("early") }], settings: { warnBeforeQuitting: false } }) });
      const observe = await monitorExit(instance.pid, { requireSuccess: false });
      await sleep(Math.max(0, 2000 - (Date.now() - instance.launchedAt)));
      const quitAt = Date.now();
      const launchMs = quitAt - instance.launchedAt;
      let sampling;
      const timer = setTimeout(() => {
        sampling = execute("/usr/bin/sample", [String(instance.pid), "1", "1", "-file", join(data, "quit.sample.txt")],
          { timeout: 4000 }).catch((error) => console.error(`early quit ${run}: sample failed: ${error.message}`));
      }, 5000);
      let quit;
      let exit;
      let elapsed;
      try {
        [quit, exit] = await Promise.all([instance.quit({ timeout: 14000 }), observe().catch((error) => ({ error: error.message }))]);
        elapsed = Date.now() - quitAt;
      } finally {
        clearTimeout(timer);
        await sampling;
      }
      const watchdog = instance.output().includes("Teardown watchdog expired");
      const ok = quit.how === "quit" && exit.code === 0 && elapsed < 15000 && !watchdog;
      console.log(`${ok ? "PASS" : "FAIL"} early quit ${run}/10 launch=${launchMs}ms quit=${elapsed}ms exit=${exit.code ?? "unknown"} raw=${exit.raw ?? "unknown"} watchdog=${watchdog}`);
      if (exit.error) console.error(`early quit ${run}: ${exit.error}`);
      if (!ok) failures.push(run);
    } catch (error) {
      failures.push(run);
      console.error(`FAIL early quit ${run}/10: ${error.message}`);
    } finally {
      if (instance?.alive) await instance.quit();
    }
  }
  console.log(`${failures.length ? "FAIL" : "PASS"} ${earlyQuitCheck}: ${10 - failures.length}/10; evidence ${scratch}`);
  process.exitCode = failures.length ? 1 : 0;
  server.closeAllConnections();
  await new Promise((done) => server.close(done));
  if (!failures.length && !args.includes("--keep-data")) rmSync(scratch, { recursive: true, force: true });
  await Promise.all([process.stdout, process.stderr].map((stream) => new Promise((done) => stream.write("", done))));
  process.exit(process.exitCode);
}
let app;
let passed = false;
const run = (body) => app.eval(body, { timeout: 8000 });
const lifecycle = (action = "inventory", foreground = false) => run(`return expo.modules.SolaraApp.devWindowLifecycle(${jsLiteral(action)},${jsLiteral(foreground)});`);
const state = () => run(`const s=ac.native.state(); const w=s.windows.w1; return {window:w&&{id:w.id,profileId:w.profileId,tabIds:w.tabIds,activeTabIds:w.activeTabIds,sidebarOpen:w.sidebarOpen,keptOnClose:w.keptOnClose},tabs:Object.fromEntries(Object.entries(s.tabs).filter(([,t])=>t.windowId==="w1").map(([id,t])=>[id,{id:t.id,windowId:t.windowId,profileId:t.profileId,url:t.url,pinned:t.pinned}])),groups:Object.fromEntries(Object.entries(s.groups).filter(([,g])=>g.windowId==="w1")),splits:Object.fromEntries(Object.entries(s.splits).filter(([,g])=>g.windowId==="w1")),selection:s.selection.w1,closedWindows:s.closedWindows,parkedPins:s.parkedPins};`);
const withoutMarker = (value) => {
  const copy = structuredClone(value);
  delete copy.window.keptOnClose;
  return copy;
};
async function until(label, accept, timeout = 10000) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    assert.ok(app.alive, `${label}: app exited`);
    const value = await accept();
    if (value) return value;
    await sleep(100);
  }
  throw new Error(`${label}: deadline exceeded`);
}
const quitTrace = () => lifecycle("quitState").then((state) => state.quit.trace);
const nativeWindow = (id) => lifecycle().then((inventory) => inventory.windows.find((w) => w.id === id));
const waitVisible = (id, visible) => until(`${id} visible=${visible}`, async () => (await nativeWindow(id))?.visible === visible);
const newWindow = async (privateWindow = false) => {
  const before = await run("return ac.native.state().windowOrder;");
  if (privateWindow) await run('return expo.modules.SolaraApp.devMenuCommand("newIncognitoWindow",null);');
  else assert.equal(await run('return expo.modules.SolaraApp.devPostKey("w1","menu:n",45,["command"]);'), true);
  const id = await until("new store window", () => run(`return ac.native.state().windowOrder.find(id=>!${jsLiteral(before)}.includes(id));`));
  await waitVisible(id, true);
  return id;
};
const closeNative = async (id, action = "close-button") => {
  const window = await nativeWindow(id);
  assert.ok(window, `missing ${id}`);
  await run(`return expo.modules.SolaraCEF.devWindow(${jsLiteral(window.number)},${jsLiteral(action)});`);
};
const closed = async (id) => until(`${id} physically closed`, async () => !await nativeWindow(id) && await run(`return !ac.native.state().windows[${jsLiteral(id)}];`));
const pass = (name) => console.log(`PASS ${name}`);

try {
  for (const restoreSession of [true, false]) {
    const data = join(scratch, `restore-${restoreSession}`);
    const fixture = session({
      windows: [{ id: "w1", frame: [48, 90, 900, 600], activeTabIds: { default: "a" } }],
      tabs: ["a", "b", "pin"].map((id) => ({ id, url: pageURL(id), pinned: id === "pin" })),
      groups: [{ id: "g", windowId: "w1", profileId: "default", name: "Reading", icon: null, color: null, collapsed: false, pinned: false, tabIds: ["a", "b"], createdAt: 0 }],
      splits: [{ id: "sp", windowId: "w1", tabIds: ["a", "b"], orientation: "horizontal", sizes: [0.5, 0.5] }],
      settings: { restoreSession: true, sleepInactiveTabs: false, warnBeforeClosingWindow: true, warnBeforeQuitting: false },
    });
    app = await launch(resolve(appPath), { data, fresh: true, session: fixture, onboarded: true, probe: true, keepData: true, ready: "return !!ac.native.state()?.windows.w1" });
    const page = await app.page(pageURL("a"));
    await until("fixture document ready", () => page.eval('!!document.querySelector("#draft") && typeof window.nonce==="string"').catch(() => false));
    await until("loaded split pages", () => run('return ["a","b"].every(id=>!ac.native.state().live[id]?.isLoading);'));
    const targetId = (await app.pageTarget(pageURL("a"))).id;
    const nonce = await page.eval('document.querySelector("#draft").value="unsent draft";document.querySelector("#draft").focus();document.querySelector("#draft").setSelectionRange(2,7);window.nonce');
    await run('ac.native.command("setSelection","w1",["a","b"]);globalThis.__lastWindowWarnings=[];globalThis.__lastWindowRequests=[];expo.modules.SolaraShell.confirm=(options)=>{__lastWindowWarnings.push(options);return Promise.resolve({confirmed:false,suppressed:false});};ac.shell.onWindowEvent(e=>{if(e.type==="closeRequest")__lastWindowRequests.push(e.id);});return true;');
    const original = await nativeWindow("w1");
    if (!original.excluded) assert.equal((await lifecycle()).windowsMenu.includes(original.number), true, "visible window must appear in the Window menu before hiding");
    assert.equal((await lifecycle()).scriptingCount, 1);
    const verifyLive = async (unloads = 0) => {
      assert.equal((await app.pageTarget(pageURL("a")))?.id, targetId);
      assert.deepEqual(await page.eval('[window.nonce,document.querySelector("#draft").value,window.unloads,document.activeElement.id,document.querySelector("#draft").selectionStart,document.querySelector("#draft").selectionEnd]'), [nonce, "unsent draft", unloads, "draft", 2, 7]);
    };
    const verifyHidden = async (before) => {
      await until("retained marker", async () => (await state()).window?.keptOnClose === true);
      await waitVisible("w1", false);
      await sleep(250);
      assert.equal((await nativeWindow("w1")).visible, false);
      assert.deepEqual(withoutMarker(await state()), withoutMarker(before));
      assert.deepEqual(await run("return __lastWindowWarnings;"), []);
      assert.deepEqual(await run("return __lastWindowRequests;"), []);
      const inventory = await lifecycle();
      const hidden = inventory.windows.find((w) => w.id === "w1");
      assert.equal(hidden.number, original.number);
      assert.equal(hidden.excluded, true);
      assert.equal(inventory.windowsMenu.includes(original.number), false);
      assert.equal(inventory.scriptingCount, 0);
      assert.equal(app.windows().includes(original.number), false);
      await verifyLive();
    };
    const verifyShown = async (before) => {
      await waitVisible("w1", true);
      await until("cleared marker", async () => !(await state()).window?.keptOnClose);
      const shown = await nativeWindow("w1");
      assert.equal(shown.number, original.number);
      assert.deepEqual(shown.frame, original.frame);
      assert.equal(shown.excluded, original.excluded);
      assert.equal(shown.collection, original.collection);
      assert.deepEqual(withoutMarker(await state()), withoutMarker(before));
      await verifyLive();
    };
    for (const [index, trigger] of ["red close button", "Shift Command W", "File Close Window"].entries()) {
      const before = await state();
      if (index === 0) await closeNative("w1");
      if (index === 1) await run('return ac.shell.devKeyEquivalent("w1",{key:"w",keyCode:13,modifiers:["command","shift"],focus:"window"});');
      if (index === 2) await run('return expo.modules.SolaraApp.devMenuItems("File",["Close Window"]);');
      await verifyHidden(before);
      await lifecycle("activation");
      await lifecycle("dock");
      await waitVisible("w1", false);
      assert.equal(await run("return ac.native.state().windowOrder.length;"), 1);
      if (index % 2 === 0) {
        await lifecycle("activation", true);
        await lifecycle("dock", true);
      } else {
        await lifecycle("dock", true);
        await lifecycle("activation", true);
      }
      await lifecycle("dock", true);
      await verifyShown(before);
      assert.equal(await run("return ac.native.state().windowOrder.length;"), 1);
      pass(`${trigger}; same page/workspace; guarded background and scoped native callbacks, restoreSession=${restoreSession}`);
    }
    await run('ac.native.command("updateSettings",{warnBeforeClosingWindow:false});return true;');
    const beforeNew = await state();
    await closeNative("w1");
    await verifyHidden(beforeNew);
    const second = await newWindow();
    assert.notEqual(second, "w1");
    assert.notEqual((await nativeWindow(second)).number, original.number);
    assert.equal((await state()).window.keptOnClose, true);
    await closeNative(second);
    await closed(second);
    await waitVisible("w1", false);
    pass(`Command N creates a distinct window and closing it leaves retained w1 hidden, restoreSession=${restoreSession}`);
    await lifecycle("dock", true);
    const privateId = await newWindow(true);
    assert.equal(await run(`return ac.native.state().windows[${jsLiteral(privateId)}].incognito;`), true);
    await closeNative(privateId);
    await closed(privateId);
    assert.equal((await lifecycle()).retained, null);
    pass(`private windows physically close, restoreSession=${restoreSession}`);
    const other = await newWindow();
    await closeNative(other);
    await closed(other);
    assert.equal((await state()).window.keptOnClose, undefined);
    await waitVisible("w1", true);
    await closeNative("w1");
    await waitVisible("w1", false);
    assert.equal((await state()).window.keptOnClose, true);
    pass(`with two windows only the last is retained, restoreSession=${restoreSession}`);
    await lifecycle("dock", true);
    const popupURL = pageURL("quit-activation");
    await page.eval(`window.quitActivationTarget=window.open(${jsLiteral(popupURL)},"_blank");!!window.quitActivationTarget`, { userGesture: true });
    const popupId = await until("quit activation popup", () => run(`return Object.values(ac.native.state().tabs).find(t=>t.url===${jsLiteral(popupURL)})?.id;`));
    await run('ac.store.getState().activate("a");return true;');
    await page.eval('document.querySelector("#draft").focus();document.querySelector("#draft").setSelectionRange(2,7);true');
    const popupBrowser = await until("quit popup renderer", () => run(`return Object.entries(ac.pageState.getState().browsers).find(([,id])=>id===${jsLiteral(popupId)})?.[0];`));
    const activationEvents = () => run(`return expo.modules.SolaraCEF.devEvents(${jsLiteral(Number(popupBrowser))}).then(events=>events.filter(e=>e.name==="activateRequest"));`);
    const activationIndex = async () => (await activationEvents()).at(-1)?.t ?? 0;
    const activationAfter = async (since) => (await activationEvents()).find(event => event.t > since && event.payload.reason === "page");
    const focusPopup = "window.quitActivationTarget.focus(); true";
    await until("popup is a placed background renderer in the live window", async () =>
      !(await state()).window.keptOnClose && (await nativeWindow("w1")).visible &&
      await run(`return expo.modules.SolaraCEF.devWindowNumber(${jsLiteral(Number(popupBrowser))});`) === original.number);
    const active = (snapshot) => snapshot.window.activeTabIds[snapshot.window.profileId];
    const selectSource = () => run('ac.store.getState().activate("a");return true;');
    let since = await activationIndex();
    await page.eval(focusPopup, { userGesture: true });
    await until("renderer activation admitted before quit", async () =>
      !!(await activationAfter(since)) && active(await state()) === popupId);
    await selectSource();
    await until("beforeunload source active", async () => active(await state()) === "a");
    const visibleBefore = await state();
    const dialogRequests = [];
    await page.send("Page.enable");
    const stopVisibleDialog = page.on("Page.javascriptDialogOpening", (dialog) => dialogRequests.push(dialog.type));
    const visibleQuitStart = (await quitTrace()).length;
    try {
      await page.eval('window.activateDuringQuit=(event)=>{window.quitActivationTarget.focus();event.preventDefault();event.returnValue="";};addEventListener("beforeunload",window.activateDuringQuit);true', { userGesture: true });
      since = await activationIndex();
      assert.equal(await run('return expo.modules.SolaraApp.devPostKey("w1","menu:q",12,["command"]);'), true);
      await until("live quit reaches beforeunload with a renderer focus request", async () =>
        dialogRequests.includes("beforeunload") && await activationAfter(since));
      assert.deepEqual((await quitTrace()).slice(visibleQuitStart), [{ event: "admitted", kept: false }]);
      assert.deepEqual(await state(), visibleBefore, "activation during live quit changed the workspace");
      await page.send("Page.handleJavaScriptDialog", { accept: false });
      const cancelled = await until("live quit cancelled", async () => {
        const trace = (await quitTrace()).slice(visibleQuitStart);
        return trace.some(({ event }) => event === "cancelled") ? trace : null;
      });
      assert.deepEqual(cancelled, [{ event: "admitted", kept: false }, { event: "cancelled", kept: false }]);
      assert.deepEqual(await state(), visibleBefore, "activation during live quit replayed after cancellation");
      pass(`renderer activation admitted before live quit and refused through cancellation, restoreSession=${restoreSession}`);
    } finally {
      stopVisibleDialog();
      if (app.alive) {
        await page.send("Page.handleJavaScriptDialog", { accept: false }).catch(() => {});
        await page.eval('removeEventListener("beforeunload",window.activateDuringQuit);delete window.activateDuringQuit;true').catch(() => {});
      }
    }
    const rapid = await newWindow();
    const rapidNumber = (await nativeWindow(rapid)).number;
    await run(`return expo.modules.SolaraCEF.devWindow(${jsLiteral(rapidNumber)},"close-button").then(()=>new Promise(resolve=>setTimeout(resolve,100))).then(()=>expo.modules.SolaraCEF.devWindow(${jsLiteral(original.number)},"close-button"));`);
    await closed(rapid);
    await waitVisible("w1", false);
    assert.equal((await state()).window.keptOnClose, true);
    assert.equal((await nativeWindow("w1")).number, original.number);
    assert.equal((await state()).closedWindows.some((window) => window.id === "w1"), false);
    await verifyLive(1);
    pass(`rapid close preserves the last live workspace, restoreSession=${restoreSession}`);
    const cancelledBefore = await state();
    const dialogs = [];
    let acceptDialog = false;
    await page.send("Page.enable");
    const stopDialogs = page.on("Page.javascriptDialogOpening", (dialog) => {
      dialogs.push(dialog.type);
      void page.send("Page.handleJavaScriptDialog", { accept: acceptDialog }).catch(() => {});
    });
    const hiddenQuitStart = (await quitTrace()).length;
    try {
      await page.eval('window.lastWindowBeforeUnload=(event)=>{window.quitActivationTarget.focus();event.preventDefault();event.returnValue="";};addEventListener("beforeunload",window.lastWindowBeforeUnload);true', { userGesture: true });
      const activationBefore = (await activationEvents()).at(-1)?.t ?? 0;
      assert.equal(await run('return expo.modules.SolaraApp.devPostKey("w1","menu:q",12,["command"]);'), true);
      await until("hidden page beforeunload dialog", () => dialogs.includes("beforeunload"));
      const request = await until("renderer activation during hidden quit", async () =>
        (await activationEvents()).find(event => event.t > activationBefore && event.payload.reason === "page"));
      pass(`renderer requested activation during hidden quit (${request.payload.reason}), restoreSession=${restoreSession}`);
      await sleep(1000);
      assert.ok(app.alive, "cancelled quit terminated the app");
      const trace = await until("native quit cancellation", async () => {
        const events = (await quitTrace()).slice(hiddenQuitStart);
        return events.some(({ event }) => event === "cancelled") ? events : null;
      });
      assert.deepEqual(trace, [{ event: "admitted", kept: true }, { event: "cancelled", kept: true }]);
      assert.deepEqual(await state(), cancelledBefore, `cancelled-quit native inventory: ${JSON.stringify(await lifecycle())}`);
      assert.equal((await lifecycle()).retained, "w1");
      assert.equal((await nativeWindow("w1")).visible, false);
      assert.equal((await app.pageTarget(pageURL("a")))?.id, targetId);
      assert.deepEqual(await page.eval('[window.nonce,document.querySelector("#draft").value]'), [nonce, "unsent draft"]);
      assert.equal(await run("return ac.native.state().windowOrder.length;"), 1);
      const backgroundURL = pageURL("chrome-background");
      const link = await page.eval(`const link=document.createElement("a");link.href=${jsLiteral(backgroundURL)};link.textContent="Background tab";document.body.append(link);const box=link.getBoundingClientRect();({x:box.x+box.width/2,y:box.y+box.height/2});`);
      for (const type of ["mousePressed", "mouseReleased"]) await page.send("Input.dispatchMouseEvent", { type, x: link.x, y: link.y, button: "left", clickCount: 1, modifiers: 4 });
      const backgroundId = await until("Chrome-origin background tab", () => run(`return Object.values(ac.native.state().tabs).find(tab=>tab.url===${jsLiteral(backgroundURL)})?.id;`));
      await sleep(500);
      assert.equal(await run(`return ac.native.state().tabs[${jsLiteral(backgroundId)}].windowId;`), "w1");
      assert.deepEqual(await run("return ac.native.state().windowOrder;"), ["w1"]);
      assert.deepEqual((await lifecycle()).windows.map((window) => [window.id, window.number, window.visible]), [["w1", original.number, false]]);
      assert.equal((await lifecycle()).retained, "w1");
      assert.deepEqual((await state()).window.activeTabIds, cancelledBefore.window.activeTabIds);
      assert.equal((await app.pageTarget(pageURL("a")))?.id, targetId);
      assert.deepEqual(await page.eval('[window.nonce,document.querySelector("#draft").value]'), [nonce, "unsent draft"]);
      pass(`hidden Chrome beforeunload cancellation and Chrome background-tab adoption preserve window identity and visibility, restoreSession=${restoreSession}`);
    } finally {
      acceptDialog = true;
      if (app.alive) await page.eval('removeEventListener("beforeunload",window.lastWindowBeforeUnload);delete window.lastWindowBeforeUnload;true').catch(() => {});
      stopDialogs();
    }
    await run(`ac.store.getState().closeTab(${jsLiteral(popupId)});ac.native.command("updateSettings",{restoreSession:${jsLiteral(restoreSession)}});return true;`);
    const expected = await state();
    const observedExit = await monitorExit(app.pid);
    const quitStart = Date.now();
    const quit = await app.quit({ timeout: 14000 });
    assert.equal(quit.how, "quit", "Apple-event quit must finish without a signal fallback");
    assert.ok(Date.now() - quitStart < 15000, "Apple-event quit exceeded 15 seconds");
    const quitMs = Date.now() - quitStart;
    await observedExit();
    app = null;
    const document = JSON.parse(readFileSync(join(data, "session.json"), "utf8"));
    assert.equal(document.windows.find((w) => w.id === "w1")?.keptOnClose, true);
    assert.equal(document.closedWindows.some((w) => w.id === "w1"), false);
    app = await launch(resolve(appPath), { data, onboarded: true, probe: true, keepData: true, ready: "return !!ac.native.state()?.windows.w1" });
    const restored = await state();
    assert.deepEqual(restored.window.tabIds, expected.window.tabIds);
    assert.deepEqual(restored.window.activeTabIds, expected.window.activeTabIds);
    assert.deepEqual(restored.tabs, expected.tabs);
    assert.deepEqual(restored.groups, expected.groups);
    assert.deepEqual(restored.splits, expected.splits);
    assert.ok(!restored.window.keptOnClose);
    await waitVisible("w1", true);
    pass(`hidden Apple-event quit (exit 0, ${quitMs}ms) and visible workspace relaunch, restoreSession=${restoreSession}`);
    await closeNative("w1");
    await waitVisible("w1", false);
    await until("retained marker before simulated update", async () => (await state()).window.keptOnClose === true);
    const beforeUpdate = await state();
    await run('return expo.modules.SolaraApp.devSimulatePendingUpdate("9.9.9","quit");');
    const updateExit = await monitorExit(app.pid);
    const updateStart = Date.now();
    await run('setTimeout(()=>expo.modules.SolaraApp.installPendingUpdate(),100);return true;');
    await updateExit();
    assert.ok(Date.now() - updateStart < 15000, "simulated update quit exceeded 15 seconds");
    await app.quit();
    app = null;
    const updateDocument = JSON.parse(readFileSync(join(data, "session.json"), "utf8"));
    assert.equal(updateDocument.windows.find((window) => window.id === "w1")?.keptOnClose, true);
    app = await launch(resolve(appPath), { data, onboarded: true, probe: true, keepData: true, ready: "return !!ac.native.state()?.windows.w1" });
    const afterUpdate = await state();
    assert.deepEqual(afterUpdate.window.tabIds, beforeUpdate.window.tabIds);
    assert.deepEqual(afterUpdate.window.activeTabIds, beforeUpdate.window.activeTabIds);
    assert.deepEqual(afterUpdate.tabs, beforeUpdate.tabs);
    assert.deepEqual(afterUpdate.groups, beforeUpdate.groups);
    assert.deepEqual(afterUpdate.splits, beforeUpdate.splits);
    assert.ok(!afterUpdate.window.keptOnClose);
    await waitVisible("w1", true);
    await app.quit();
    app = null;
    pass(`simulated update termination (exit 0) and visible retained-workspace relaunch, restoreSession=${restoreSession}`);
  }
  const reverseData = join(scratch, "rapid-reverse");
  app = await launch(resolve(appPath), { data: reverseData, fresh: true, onboarded: true, probe: true, keepData: true, session: session({
    windows: [{ id: "w1" }, { id: "w2" }],
    tabs: [{ id: "first", windowId: "w1", url: pageURL("rapid-first") }, { id: "last", windowId: "w2", url: pageURL("rapid-last") }],
    settings: { restoreSession: true, sleepInactiveTabs: false, warnBeforeClosingWindow: false, warnBeforeQuitting: false },
  }), ready: "return !!ac.native.state()?.windows.w2" });
  await waitVisible("w1", true);
  await waitVisible("w2", true);
  const reversePage = await app.page(pageURL("rapid-last"));
  await until("reverse fixture document ready", () => reversePage.eval('typeof window.nonce==="string"').catch(() => false));
  const reverseNonce = await reversePage.eval("window.nonce");
  const reverseTarget = (await app.pageTarget(pageURL("rapid-last"))).id;
  const reverseWindow = await nativeWindow("w2");
  const firstWindow = await nativeWindow("w1");
  await run(`return expo.modules.SolaraCEF.devWindow(${jsLiteral(firstWindow.number)},"close-button").then(()=>new Promise(resolve=>setTimeout(resolve,100))).then(()=>expo.modules.SolaraCEF.devWindow(${jsLiteral(reverseWindow.number)},"close-button"));`);
  await closed("w1");
  await waitVisible("w2", false);
  assert.equal((await lifecycle()).retained, "w2");
  assert.equal((await nativeWindow("w2")).number, reverseWindow.number);
  assert.deepEqual(await run(`const s=ac.native.state();return {order:s.windowOrder,tabs:s.windows.w2.tabIds,kept:s.windows.w2.keptOnClose,closed:s.closedWindows.some(window=>window.id==="w2")};`), { order: ["w2"], tabs: ["last"], kept: true, closed: false });
  assert.equal((await app.pageTarget(pageURL("rapid-last"))).id, reverseTarget);
  assert.deepEqual(await reversePage.eval("[window.nonce,window.unloads]"), [reverseNonce, 0]);
  await app.quit();
  app = null;
  pass("rapid close in reverse request order retains the second original window and its live page");
  passed = true;
  console.log("Lifecycle callback tests invoke the actual delegate/notification with a scoped foreground retention decision; the app stays background-only. Actual Dock clicks, Cmd Tab, Mission Control, multi-display Spaces and a staged Sparkle install/handoff remain owner checks; update termination uses the existing simulated pending-update hook.");
} finally {
  await app?.quit();
  server.closeAllConnections();
  await new Promise((done) => server.close(done));
  if (passed && !args.includes("--keep-data")) rmSync(scratch, { recursive: true, force: true });
  else console.log(`Evidence: ${scratch}`);
}
