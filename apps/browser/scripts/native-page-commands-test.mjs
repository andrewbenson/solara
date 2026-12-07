import { jsLiteral } from "../../../scripts/lib/evalArgs.mjs";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { join, resolve } from "node:path";
import { launchWithReactNative as launch, session, sleep } from "../../../scripts/lib/instance.mjs";

const [appArg, outputArg] = process.argv.slice(2);
assert.ok(appArg && outputArg, "usage: node apps/browser/scripts/native-page-commands-test.mjs <Debug app> <fresh output directory>");
const baseline = process.argv.includes("--baseline");
const slice10Only = process.argv.includes("--slice10-only");
const historyPresentationOnly = process.argv.includes("--history-presentation-only");
const batteryMode = process.argv.find(arg => arg.startsWith("--battery="))?.split("=")[1];
const earlyClaim = process.argv.includes("--early-claim");
const revealMode = process.argv.find(arg => arg.startsWith("--reveal="))?.split("=")[1];
const offeredFocus = revealMode === "offered-focus";
const closeWarningOnly = process.argv.includes("--close-warning-only");
const appPath = resolve(appArg);
const output = resolve(outputArg);
assert.equal(execFileSync("/usr/libexec/PlistBuddy", ["-c", "Print CFBundleIdentifier", join(appPath, "Contents/Info.plist")], { encoding: "utf8", timeout: 5000 }).trim(), "network.benson.solara.dev");
mkdirSync(output, { recursive: true });
const evidence = [];
const requests = new Map();
const server = createServer((req, res) => {
  const path = new URL(req.url, "http://x").pathname;
  requests.set(path, (requests.get(path) ?? 0) + 1);
  if (path === "/slow") {
    res.writeHead(200, { "content-type": "text/html", "cache-control": "no-store" });
    res.write("<!doctype html><title>Slow</title><body>slow");
    const hold = setTimeout(() => res.end("</body>"), 20000);
    res.on("close", () => clearTimeout(hold));
    return;
  }
  res.writeHead(200, { "content-type": "text/html", "cache-control": "no-store" });
  const keys = path.startsWith("/offered-focus-")
    ? '<script>window.slice10Keys = ""; addEventListener("keydown", event => { window.slice10Keys += event.key });</script>'
    : "";
  res.end(`<!doctype html><title>Page ${path}</title><link rel="icon" href="data:,">${keys}<body>${path}</body>`);
});
let app;
let handlerBaseline;
const run = (body) => app.eval(body, { timeout: 20000 });
const nativeState = async () => (await run(`
  const module = expo.modules.SolaraStoreAdapter;
  const status = module.status();
  if (!status.active || status.frozen !== false) throw new Error("native workspace ownership required");
  return JSON.parse(module.snapshot());
`)).data;
const menu = (windowId, command, arg = null) =>
  run(`return expo.modules.SolaraApp.devWorkspaceMenuCommand(${jsLiteral(windowId)}, ${jsLiteral(command)}, ${jsLiteral(arg)});`);
const press = async (key, keyCode, modifiers) => {
  const result = await run(`return ac.shell.devKeyEquivalent("w1", ${jsLiteral({ key, keyCode, modifiers, focus: "window", asKey: true, wait: 30 })});`);
  assert.equal(result.error, undefined, JSON.stringify(result));
  assert.notEqual(result.handledBy, "none", `${key}: shortcut was not handled`);
  return result;
};
const clickToolbar = async (id) => {
  const point = (await run('return expo.modules.SolaraToolbar.devToolbar("w1", "a").then(JSON.parse);')).buttonPoints?.[`button:${id}`];
  assert.ok(point, `mounted toolbar button ${id}`);
  const number = await run(`
    const browser = Number(Object.entries(ac.pageState.getState().browsers).find(([, tab]) => tab === "a")?.[0] ?? 0);
    return expo.modules.SolaraCEF.devWindowNumber(browser);
  `);
  assert.ok(number > 0, "toolbar fixture has a mounted Chromium window");
  const click = point.map(Math.round).join(",");
  await run(`return expo.modules.SolaraCEF.devWindow(${jsLiteral(number)}, "fakeActiveClicks");`);
  const hit = await run(`return expo.modules.SolaraCEF.devWindow(${jsLiteral(number)}, ${jsLiteral(`hit:${click}`)});`);
  assert.match(String(hit), /ToolbarButtonView/);
  await run(`return expo.modules.SolaraCEF.devWindow(${jsLiteral(number)}, ${jsLiteral(`click:${click}`)});`);
};
const bridge = (command, windowId = "w1") =>
  run(`ac.runCommand({ command: ${jsLiteral(command)}, arg: null, windowId: ${jsLiteral(windowId)} }); return true;`);

async function until(label, accept, ms = 12000) {
  const deadline = Date.now() + ms;
  let last;
  while (Date.now() + 1000 < deadline) {
    assert.ok(app.alive, `${label}: owned instance exited`);
    last = await nativeState();
    if (await accept(last)) return last;
    await sleep(50);
  }
  evidence.push({ label, failed: true, requests: Object.fromEntries(requests), tabs: last?.tabs });
  writeFileSync(join(output, "evidence.json"), JSON.stringify(evidence, null, 2));
  throw new Error(`${label}: deadline exceeded`);
}

async function handledNatively(label) {
  if (baseline) return;
  await sleep(200);
  const stats = await run("return ac.commandHandlers.stats();");
  assert.equal(stats.enabled, false, `${label}: JS handlers unexpectedly enabled`);
  assert.equal(stats.calls, handlerBaseline.calls, `${label}: JS handler made a decision`);
  assert.equal(stats.blocked, handlerBaseline.blocked, `${label}: command fell through to disabled JS`);
}

function pass(label, details = {}) {
  evidence.push({ label, ...details });
  writeFileSync(join(output, "evidence.json"), JSON.stringify(evidence, null, 2));
  console.log(`PASS ${label}`);
}

async function step(label, trigger, accept) {
  const before = await nativeState();
  await trigger();
  const after = await until(label, (state) => accept(before, state));
  await handledNatively(label);
  pass(label);
  return { before, after };
}

const tab = (s, id) => s.tabs[id];
const loads = (path) => requests.get(path) ?? 0;
async function reloads(label, path, trigger) {
  const before = loads(path);
  await trigger();
  const deadline = Date.now() + 12000;
  while (loads(path) <= before) {
    assert.ok(Date.now() < deadline, `${label}: the page never asked the server again`);
    await sleep(50);
  }
  await handledNatively(label);
  pass(label, { requests: loads(path) - before });
}

function mountedIn(tabId, windowId) {
  return run(`
    const settings = expo.modules.SolaraSettings;
    const page = ac.webviews.get(${jsLiteral(tabId)});
    const transfer = settings.pageTransferReceipt(${jsLiteral(tabId)});
    return !!page && !!transfer && settings.pageMountReady(${jsLiteral(tabId)}, ${jsLiteral(windowId)}, page.nativeTag(), transfer);
  `);
}

async function sharedPinCommands(base) {
  await run('ac.store.getState().pinTabs(["a"], true); return true;');
  const pinWindow = await run('return ac.store.getState().createWindow({url:"about:blank"});');
  let shared;
  await until("native shared copy", state => {
    shared = Object.values(state.tabs).find(t => t.windowId === pinWindow && t.pinned && (t.pinKey ?? t.id) === (state.tabs.a.pinKey ?? "a") && !t.navigation && !t.adoptId)?.id;
    return !!shared;
  });
  await run(`ac.store.getState().activate(${jsLiteral(shared)}); return true;`);
  await until("pin moves with the physical page", async state =>
    state.tabs.a.windowId === pinWindow && await mountedIn("a", pinWindow), 30000);
  await run(`ac.store.getState().navigate("a", ${jsLiteral(`${base}/pin-history`)}); return true;`);
  await until("shared holder has back history", state => state.tabs.a.url === `${base}/pin-history` && state.live?.a?.canGoBack === true);
  await step("Back on a frozen copy moves then navigates", () => menu("w1", "back"), (_, state) =>
    state.tabs.a.windowId === "w1" && state.tabs.a.url === `${base}/a` && state.live?.a?.canGoForward === true);
  await step("Forward on a frozen copy moves then navigates", () => menu(pinWindow, "forward"), (_, state) =>
    state.tabs.a.windowId === pinWindow && state.tabs.a.url === `${base}/pin-history`);
  const historyCopy = (await nativeState()).tabs.a.pageIn ?? Object.values((await nativeState()).tabs)
    .find(t => t.windowId === "w1" && t.pageIn === "a")?.id;
  assert.ok(historyCopy, "a frozen shared copy is selected for history navigation");
  await step("history entry on a frozen copy moves its page in place", () =>
    menu("w1", "historyOffset", JSON.stringify({ tabId: historyCopy, offset: -1 })), (_, state) =>
    state.tabs.a.windowId === "w1" && state.tabs.a.url === `${base}/a`);
  await run('ac.store.getState().updateSettings({ tabLayout: "sidebar", addressBar: "sidebar" }); return true;');
  await run('return expo.modules.SolaraOmniboxBar.devDelayCommandFocus("w1", 125);');
  await press("l", 37, ["command"]);
  await press("l", 37, ["command"]);
  await step("sidebar URL editor submits through the newer native focus claim", () =>
    run(`return ac.shell.devTypeKeys("w1", ${jsLiteral(`${base}/sidebar-edited\r`)}, 20);`), (_, state) =>
    state.tabs.a.windowId === "w1" && state.tabs.a.url === `${base}/sidebar-edited`);
  const trace = () => run('return expo.modules.SolaraApp.devFocusHandoffTrace();');
  const traceStart = (await trace()).filter(line => line.includes("source paint delayed")).length;
  assert.equal(await run('return expo.modules.SolaraSettings.devDelayPinnedPagePaint("w1", 700);'), true);
  await menu(pinWindow, "back");
  await until("source cover enters its delayed paint completion", async () =>
    (await trace()).filter(line => line.includes("source paint delayed")).length > traceStart);
  await press("l", 37, ["command"]);
  await sleep(750);
  assert.equal((await nativeState()).tabs.a.windowId, "w1", "late paint must leave the newer sidebar editor's page in place");
  await step("sidebar editor still owns input after the delayed paint", () =>
    run(`return ac.shell.devTypeKeys("w1", ${jsLiteral(`${base}/sidebar-after-paint\r`)}, 20);`), (_, state) =>
    state.tabs.a.windowId === "w1" && state.tabs.a.url === `${base}/sidebar-after-paint`);
  const arrivalPaused = (paused) => run(`return expo.modules.SolaraSettings.devPausePinnedPageArrival("a", ${paused});`);
  assert.equal(await arrivalPaused(true), true);
  try {
    await menu(pinWindow, "back");
    await until("pin model move commits before history delivery", state => state.tabs.a.windowId === pinWindow);
    const url = `${base}/sidebar-after-paint`;
    const page = await app.page(t => t.url === url);
    const document = () => run('return expo.modules.SolaraSettings.pageCommandReceipt("a");');
    await page.eval("window.slice10Document = true; true");
    const beforeReload = await document();
    await page.eval("setTimeout(() => location.reload(), 0); true");
    await until("same URL commits a different document while history is waiting", async state => {
      return state.tabs.a.url === url && state.live.a?.isLoading === false && (await document()) !== beforeReload
        && (await page.eval("window.slice10Document === undefined")) === true;
    }, 2900);
    await arrivalPaused(false);
    await sleep(250);
    assert.equal((await nativeState()).tabs.a.url, url);
    await handledNatively("history waits for the captured document");
    pass("history waits for the captured document");
  } finally {
    await arrivalPaused(false);
  }
  await run('ac.store.getState().updateSettings({ tabLayout: "top" }); return true;');
  const requestsBeforePinRestore = loads("/a");
  await run(`ac.store.getState().navigate("a", ${jsLiteral(`${base}/a`)}); return true;`);
  await until("pin history fixture restored", state =>
    loads("/a") > requestsBeforePinRestore && state.tabs.a.url === `${base}/a` && state.live?.a?.isLoading === false);
  await reloads("shared pin reload is native", "/a", () => menu("w1", "reload"));
  await until("pin reload arrives back in the invoking window", state => state.tabs.a.windowId === "w1");
  await run(`ac.store.getState().navigate("a", ${jsLiteral(`${base}/pin-away`)}); return true;`);
  await until("pin navigated away", state => state.tabs.a.url === `${base}/pin-away`);
  await menu("w1", "returnToPinnedUrl");
  await until("native pin home", state => state.tabs.a.url === `${base}/a`);
  await handledNatively("shared pin home");
  await run('ac.store.getState().pinTabs(["a"], false); return true;');
}

async function sharedPinNewTabPresentation(base) {
  const blank = await run('return ac.store.getState().newTab("w1");');
  await until("visible first New Tab", async () =>
    await run(`return ac.pageState.getState().pages[${jsLiteral(blank)}]?.wasNewTab === true;`));
  const url = `${base}/first-in-new-tab`;
  await run(`ac.store.getState().navigate(${jsLiteral(blank)}, ${jsLiteral(url)}); return true;`);
  await until("first page has New Tab behind it", async state =>
    state.tabs[blank].url === url && state.live[blank]?.isLoading === false &&
    await run(`return ac.pageState.getState().pages[${jsLiteral(blank)}]?.backToNewTab === true;`));
  await run(`ac.store.getState().pinTabs([${jsLiteral(blank)}], true); return true;`);
  const target = await run('return ac.store.getState().createWindow({url:"about:blank"});');
  let copy;
  await until("shared New Tab holder copy", state => {
    copy = Object.values(state.tabs).find(t => t.windowId === target && t.pinned &&
      (t.pinKey ?? t.id) === (state.tabs[blank].pinKey ?? blank) && !t.navigation && !t.adoptId)?.id;
    return !!copy;
  });
  await run(`ac.store.getState().activate(${jsLiteral(copy)}); return true;`);
  await until("shared New Tab holder in the other window", async state =>
    state.tabs[blank].windowId === target && (baseline || await mountedIn(blank, target)), 30000);
  await step("Back-to-New-Tab presents on the shared holder", () => menu("w1", "back"), (_, state) =>
    state.tabs[blank].windowId === target && state.tabs[blank].url === "");
  await step("Forward clears the New Tab presentation on the same holder", () => menu("w1", "forward"), (_, state) =>
    state.tabs[blank].windowId === target && state.tabs[blank].url === url);
  if (!baseline) {
    const frozen = Object.values((await nativeState()).tabs).find(t => t.windowId === "w1" && t.pageIn === blank)?.id;
    assert.ok(frozen);
    const before = loads("/first-in-new-tab");
    await step("native reload waits for the physically moved page", () =>
      menu("w1", "reload", JSON.stringify({ tabId: frozen })), async (_, state) =>
        state.tabs[blank].windowId === "w1" && state.tabs[blank].url === url &&
        loads("/first-in-new-tab") > before && await mountedIn(blank, "w1"));
  }
  await run(`ac.store.getState().pinTabs([${jsLiteral(blank)}], false); return true;`);
}

async function closeWarningKeepsItsDocument(base) {
  const url = `${base}/close-warning-child`;
  const window = await run(`return ac.store.getState().createWindow({incognito:true,url:${jsLiteral(`${base}/close-warning-opener`)}});`);
  const opener = (await nativeState()).windows[window].tabIds.at(-1);
  const child = await run(`return ac.store.getState().newTab(${jsLiteral(window)}, {url:${jsLiteral(url)}, openerId:${jsLiteral(opener)}});`);
  await until("linked tab has an opener and no back entry", state =>
    state.tabs[child]?.openerId === opener && state.live[child]?.isLoading === false &&
    state.live[child]?.canGoBack === false && loads("/close-warning-child") > 0);
  await run(`ac.store.getState().updateTab(${jsLiteral(opener)}, {unloaded:true});
    ac.store.getState().updateSettings({warnBeforeClosingWindow:true,warnBeforeClosingLastTab:true}); return true;`);
  const warning = (action) => run(`return expo.modules.SolaraSettings.devCloseWarning(${jsLiteral(window)}, ${jsLiteral(action)});`);
  await warning("hold");
  try {
    await menu(window, "back");
    await until("Back opens the child close warning", async () => typeof await warning("read") === "string");
    const page = await app.page(t => t.url === url);
    const document = () => run(`return expo.modules.SolaraSettings.pageCommandReceipt(${jsLiteral(child)});`);
    const before = await document();
    await page.eval("setTimeout(() => location.reload(), 0); true");
    await until("linked tab commits a different document under the warning", async state =>
      state.tabs[child]?.url === url && state.live[child]?.isLoading === false && (await document()) !== before);
    assert.equal(typeof await warning("confirm"), "string");
    await sleep(350);
    assert.equal((await nativeState()).tabs[child]?.url, url);
    await handledNatively("close warning refuses a replaced document");
    pass("close warning refuses a replaced document");
    await warning("hold");
    await menu(window, "back");
    await until("Back opens a new warning for the current document", async () => typeof await warning("read") === "string");
    const currentDocument = await document();
    await page.eval('history.pushState({slice10: true}, "", location.href); true', { userGesture: true });
    await until("current child acquires same-document Back history", state =>
      state.tabs[child]?.url === url && state.live[child]?.canGoBack === true);
    assert.equal(await document(), currentDocument);
    assert.equal(typeof await warning("confirm"), "string");
    await until("confirmation goes Back instead of closing the child", state =>
      state.tabs[child]?.url === url && state.live[child]?.canGoBack === false && state.live[child]?.canGoForward === true);
    await handledNatively("close warning rechecks the child's Back history");
    pass("close warning rechecks the child's Back history");
    await warning("hold");
    await menu(window, "back");
    await until("Back opens a warning after same-document Back", async () => typeof await warning("read") === "string");
    assert.equal(typeof await warning("confirm"), "string");
    await until("confirmed current child closes", state => !state.tabs[child]);
    await handledNatively("close warning accepts the current document");
    pass("close warning accepts the current document");
  } finally {
    await warning("clear");
  }
}

async function adoptedPageFocus(base, delivery) {
  const path = `/offered-focus-${delivery}`;
  const url = base + path;
  const probe = (action, value = "") =>
    run(`return expo.modules.SolaraCEF.devRevealProbe(${jsLiteral(action)}, "a", ${jsLiteral(value)});`);
  const source = await app.page(t => t.url === `${base}/a`);
  const window = await run(`
    const core = expo.modules.SolaraCEF;
    const browser = Number(Object.entries(ac.pageState.getState().browsers).find(([, tab]) => tab === "a")?.[0] ?? 0);
    return core.devWindowNumber(browser);
  `);
  assert.ok(window > 0);
  const act = action => run(`return expo.modules.SolaraCEF.devWindow(${window}, ${jsLiteral(action)});`);
  const renderer = /RenderWidgetHostViewCocoa/;
  const holdFrame = delivery === "frame" || delivery === "backstop";
  const prepare = holdFrame ? "prepareAdoptedOffer" : "prepareOffer";
  const offer = delivery === "normal" ? null : (await probe(prepare, url)).offer;
  if (delivery !== "normal") {
    assert.ok(offer);
    await until("offered renderer loads before adoption", async () => loads(path) > 0 && !(await probe("status")).loading);
  }
  await run(`
    void ac.shell.devKeyEquivalent("w1", {
      key: ${jsLiteral("\u0000")}, keyCode: 0, modifiers: [], focus: "page", asKey: true, dry: true, wait: 10000
    });
    return true;
  `);
  try {
    assert.match(await act("responder"), renderer);
    await run(`
      globalThis.slice10UncoveredAt = null;
      const expires = Date.now() + 9000;
      const core = expo.modules.SolaraCEF;
      async function sample() {
        try {
          const data = ac.store.getState();
          const w = data.windows.w1;
          const tab = w.activeTabIds[w.profileId];
          const browser = Number(Object.entries(ac.pageState.getState().browsers).find(([, id]) => id === tab)?.[0] ?? 0);
          if (tab !== "a" && browser && await core.devWindowNumber(browser) === ${window}
            && /RenderWidgetHostViewCocoa/.test(await core.devWindow(${window}, "hit:550,400"))) {
            globalThis.slice10UncoveredAt = Date.now();
            return;
          }
          if (Date.now() < expires) setTimeout(sample, 25);
        } catch {}
      }
      void sample();
      return true;
    `);
    const started = Date.now();
    if (offer) {
      await run(`ac.store.getState().newTab("w1", { url: ${jsLiteral(url)}, adoptId: ${jsLiteral(offer)} }); return true;`);
    } else {
      await source.eval(`!!window.open(${jsLiteral(url)}, "_blank")`, { userGesture: true });
    }
    await until("offered page is selected", state => {
      const selected = state.windows.w1.activeTabIds[state.windows.w1.profileId];
      return state.tabs[selected]?.url === url && !!state.tabs[selected].adoptId;
    }, 5500);
    const incoming = await app.page(t => t.url === url, { timeout: 5000 });
    if (holdFrame) {
      await until("adopted frame is withheld with cover present", async () => {
        const state = await probe("status");
        return state.covering && state.reply;
      }, 4800);
      assert.doesNotMatch(await act("hit:550,400"), renderer);
      if (delivery === "frame") {
        await sleep(Math.max(0, started + 1250 - Date.now()));
        const result = await probe("release");
        assert.equal(result.covering, false, "the current adopted frame must clear the cover");
      }
    }
    const deadline = started + 7600;
    let uncoveredMs;
    let focusedMs;
    while (Date.now() < deadline) {
      const at = await run("return globalThis.slice10UncoveredAt;");
      if (at) uncoveredMs = at - started;
      if (uncoveredMs !== undefined && renderer.test(await act("responder"))) {
        await act("type:x");
        if (await incoming.eval('window.slice10Keys.includes("x")')) {
          focusedMs = Date.now() - started;
          break;
        }
      }
      await sleep(35);
    }
    const timing = { delivery, uncoveredMs: uncoveredMs ?? null, focusedMs: focusedMs ?? null };
    console.log(JSON.stringify(timing));
    assert.ok(uncoveredMs !== undefined, "the adopted page must uncover");
    if (delivery === "backstop") assert.ok(uncoveredMs >= 4500, "withheld frame keeps the cover until the backstop");
    else if (!baseline) assert.ok(uncoveredMs < 2000, "normal adopted frame must release the cover promptly");
    if (!baseline) assert.ok(focusedMs !== undefined, "the selected adopted page must receive a key after uncovering");
    pass(baseline ? "main adopted page timing" : "adopted page restores focus after " + delivery, timing);
  } finally {
    if (offer) await probe("clear");
  }
}

async function batteryNegotiation(mode) {
  const readChrome = () => run('return expo.modules.SolaraCEF.engineCall("ac_battery_saver", "", "{}").then(JSON.parse);');
  const system = await run('return expo.modules.SolaraCEF.systemState();');
  const native = (input = null) => run(`return expo.modules.SolaraStoreAdapter.devBatterySaver(${jsLiteral(input && JSON.stringify(input))}).then(JSON.parse);`);
  const setting = (batterySaverWhen) => run(`ac.store.getState().updateSettings({ batterySaverWhen: ${jsLiteral(batterySaverWhen)} }); return true;`);
  const expect = async (label, enabled, chrome = true, nativeStatus = true) => {
    let observed;
    const expectedMode = chrome ? (enabled ? "on" : "off") : "default";
    await until(label, async () => {
      const engine = await readChrome();
      const saver = nativeStatus ? await nativeLast() : null;
      observed = { engine, saver };
      return (!chrome || engine.state === (enabled ? 3 : 0)) &&
        (!nativeStatus || (saver.enabled === enabled && saver.chromeOwns === chrome && saver.mode === expectedMode && !saver.negotiating));
    });
    pass(label, observed);
  };
  let input = null;
  const nativeLast = () => native(input);
  if (mode === "main") {
    await setting("never");
    await expect("real power source with Battery Saver set to Never", false, true, false);
    await setting("unplugged");
    await expect("real power source with Battery Saver set to When unplugged", system.onBattery || system.lowPowerMode, true, false);
    pass("VM system power state", system);
    return;
  }
  if (mode === "real") {
    await setting("never");
    await expect("real power source with Battery Saver set to Never", false);
    await setting("unplugged");
    await expect("real power source with Battery Saver set to When unplugged", system.onBattery || system.lowPowerMode);
    pass("VM system power state", system);
    return;
  }
  try {
    input = { onBattery: true, batteryLevel: 0.21, lowPowerMode: false };
    await native(input);
    await setting("lowBattery");
    if (mode === "fallback") {
      await expect("fallback sampler requests Chrome's default above 20%", false, false);
      input.batteryLevel = 0.2;
      await expect("fallback sampler takes responsibility at 20%", true, false);
      input.onBattery = false;
      await expect("fallback sampler disables on AC", false, false);
      return;
    }
    await expect("simulated 21% leaves Chrome Battery Saver off", false);
    input.batteryLevel = 0.2;
    await expect("simulated 20% enables Chrome Battery Saver", true);
    input.batteryLevel = 0.21;
    await expect("simulated 21% retains Battery Saver after reaching 20%", true);
    input.onBattery = false;
    await expect("simulated AC power clears the low battery latch", false);
    input.lowPowerMode = true;
    await expect("simulated Low Power Mode enables Chrome Battery Saver", true);
    await setting("never");
    await expect("Never disables Battery Saver during simulated Low Power Mode", false);
  } finally {
    await native(null);
  }
}

async function revealPaintBoundaries(base, mode) {
  const probe = (action, id = "a", value = "") =>
    run(`return expo.modules.SolaraCEF.devRevealProbe(${jsLiteral(action)}, ${jsLiteral(id)}, ${jsLiteral(value)});`);
  if (mode === "inline") {
    await run('ac.store.getState().activate("b"); return true;');
    await until("incoming inline page is ready", state => state.live.b?.isLoading === false && loads("/b") > 0);
    await run('ac.store.getState().activate("a"); return true;');
    await sleep(500);
    await probe("armInline", "b");
    try {
      await run('ac.store.getState().activate("b"); return true;');
      await until("inline reveal reaches AppKit hit testing and page focus", async () => (await probe("status", "b")).input);
      assert.deepEqual((await probe("status", "b")).input, { hitIncoming: false, focusedIncoming: false });
      await until("incoming inline renderer acknowledges its frame", async () => (await probe("status", "b")).reply);
      await sleep(350);
      const held = await probe("status", "b");
      assert.equal(held.covering, true, "inline reveal must retain the outgoing view while the acknowledgement is withheld");
      assert.equal((await probe("release", "b")).covering, false, "the matching acknowledgement releases the outgoing view");
      pass("inline cover holds past the old deadline and releases on the incoming frame acknowledgement");
    } finally {
      await probe("clear", "b");
    }
    return;
  }

  for (const adopted of [false, true]) {
    const label = adopted ? "adopted" : "unadopted";
    const url = `${base}/offered-paint-${label}`;
    await run('ac.store.getState().activate("a"); return true;');
    await sleep(400);
    const { offer } = await probe(adopted ? "prepareAdoptedOffer" : "prepareOffer", "a", url);
    assert.ok(offer, "Chrome supplied an offered renderer");
    try {
      await until(`${label} offer loads`, async () => loads(`/offered-paint-${label}`) > 0 && !(await probe("status")).loading);
      const page = await app.page(t => t.url === url);
      if (adopted) {
        await run(`ac.store.getState().newTab("w1", { url: ${jsLiteral(url)}, adoptId: ${jsLiteral(offer)} }); return true;`);
      } else {
        assert.equal((await probe("startOffer")).covering, true);
      }
      await until(`${label} offer returns a positive frame`, async () => (await probe("status")).reply);
      await page.eval("window.slice10FrameDocument = true; true");
      await page.eval("setTimeout(() => location.reload(), 0); true");
      await until(`${label} offer commits a different document on the same renderer`, async () =>
        loads(`/offered-paint-${label}`) > 1 && (await page.eval("window.slice10FrameDocument === undefined")) === true, 3500);
      const result = await probe("release");
      assert.equal(result.covering, true, `${label} old document cannot dismiss the outgoing cover`);
      assert.equal(result.promoted, false, `${label} old document cannot promote its page`);
      pass(`offered frame receipt rejects a delayed positive reply for an older ${label} document`);
    } finally {
      await probe("clear");
    }
  }
}

driver: try {
  await new Promise((done, reject) => { server.once("error", reject); server.listen(0, "127.0.0.1", done); });
  const base = `http://127.0.0.1:${server.address().port}`;
  const other = `http://localhost:${server.address().port}`;
  app = await launch(appPath, {
    data: join(output, "data"), fresh: true, onboarded: true, probe: true, keepData: true,
    env: {
      SOLARA_NATIVE_WINDOW_LAYOUT: process.env.SOLARA_NATIVE_WINDOW_LAYOUT ?? "1",
      SOLARA_TAB_POOL: process.env.SOLARA_TAB_POOL,
      SOLARA_SWITCHES: process.env.SOLARA_SWITCHES,
      SOLARA_TRACE_VISIBILITY: process.env.SOLARA_TRACE_VISIBILITY,
    },
    session: session({
      ...(earlyClaim ? { launchTab: { id: "a", url: `${base}/a`, profile: "" } } : {}),
      windows: [{ id: "w1", frame: [80, 80, 1100, 800], activeTabIds: { default: "a" } }],
      tabs: [
        { id: "a", url: `${base}/a`, title: "A" },
        ...((revealMode === "offered" || offeredFocus) ? [] : [{ id: "b", url: `${other}/b`, title: "B" }]),
      ],
      settings: { tabLayout: "top", sleepInactiveTabs: false, warnBeforeClosingWindow: false, warnBeforeClosingLastTab: false },
    }),
    ready: "return !!ac.commandHandlers && !!ac.runCommand && !!ac.shell.devKeyEquivalent && !!globalThis.acPerf && !!expo.modules.SolaraApp.devWorkspaceMenuCommand && !!ac.store.getState().windows.w1;",
  });
  const probe = await menu("w1", "noSuchCommand");
  assert.equal(probe?.debug, true, "devWorkspaceMenuCommand did nothing: this driver needs a Debug build (the hook is compiled out of Release)");
  const deadline = Date.now() + 15000;
  while (loads("/a") < 1) {
    assert.ok(Date.now() < deadline, "the first page never loaded");
    await sleep(100);
  }
  await sleep(500);
  handlerBaseline = await run(`const stats = ac.commandHandlers.stats(); ac.commandHandlers.setEnabled(${jsLiteral(baseline)}); return stats;`);

  pass("native layout capability", { layout: await run('return expo.modules.SolaraWindowShell.nativeLayout("w1");') });
  if (earlyClaim) {
    await until("the early renderer is ready in the selected tab", state => state.live.a?.isLoading === false);
    assert.equal(loads("/a"), 1, "mounting the early page must reuse the launched document");
    pass("early launch mounts the same renderer with one navigation", { loads: loads("/a") });
    console.log(`${evidence.length}/${evidence.length} passed`);
    break driver;
  }
  if (batteryMode) {
    await batteryNegotiation(batteryMode);
    console.log(`${evidence.length}/${evidence.length} passed`);
    break driver;
  }
  if (revealMode) {
    if (offeredFocus) {
      await adoptedPageFocus(base, process.argv.find(arg => arg.startsWith("--delivery="))?.split("=")[1] ?? "normal");
    } else {
      await revealPaintBoundaries(base, revealMode);
    }
    console.log(`${evidence.length}/${evidence.length} passed`);
    break driver;
  }
  if (closeWarningOnly) {
    await closeWarningKeepsItsDocument(base);
    console.log(`${evidence.length}/${evidence.length} passed`);
    break driver;
  }
  if (historyPresentationOnly) {
    await sharedPinNewTabPresentation(base);
    console.log(`${evidence.length}/${evidence.length} passed`);
    break driver;
  }
  if (slice10Only) {
    await sharedPinCommands(base);
    await sharedPinNewTabPresentation(base);
    await closeWarningKeepsItsDocument(base);
    console.log(`${evidence.length}/${evidence.length} passed`);
    break driver;
  }
  if (!baseline) {
    await run('return expo.modules.SolaraToolbar.devBlockToolbarFallbacks(["reload", "back", "forward", "splitMenu"]);');
    await until("toolbar fixture selected", s => s.windows.w1.activeTabIds[s.windows.w1.profileId] === "a" && !s.live?.a?.isLoading);
    await reloads("toolbar reload with its JS fallback disabled", "/a", () => clickToolbar("reload"));
    await run(`ac.store.getState().navigate("a", ${jsLiteral(`${base}/toolbar-history`)}); return true;`);
    await until("toolbar history committed", s => s.tabs.a.url === `${base}/toolbar-history` && s.live?.a?.canGoBack === true && !s.live?.a?.isLoading);
    await step("toolbar back with its JS fallback disabled", () => clickToolbar("back"), (_, s) => s.tabs.a.url === `${base}/a`);
    await step("toolbar forward with its JS fallback disabled", () => clickToolbar("forward"), (_, s) => s.tabs.a.url === `${base}/toolbar-history`);
    await step("toolbar back restores the fixture", () => clickToolbar("back"), (_, s) => s.tabs.a.url === `${base}/a` && !s.live?.a?.isLoading);
    await step("forward from the command bridge stays native", () => bridge("forward"), (_, s) => s.tabs.a.url === `${base}/toolbar-history`);
    await step("back from the browser menu stays native", () => menu("w1", "back"), (_, s) => s.tabs.a.url === `${base}/a` && !s.live?.a?.isLoading);
    const splitId = await run('const store = ac.store.getState(); const id = store.createSplit(["a", "b"]); store.activate("b"); return id;');
    const split = await until("inactive split toolbar mounted", async s => s.splits[splitId]?.tabIds.join() === "a,b"
      && s.windows.w1.activeTabIds[s.windows.w1.profileId] === "b"
      && (await run('return expo.modules.SolaraToolbar.devToolbar("w1", "a").then(JSON.parse);')).buttonPoints?.["button:splitMenu"]);
    await run('return expo.modules.SolaraShell.devContextMenu("arm", "flip");');
    await step("inactive toolbar activates once and flips its split with JS disabled", () => clickToolbar("splitMenu"), (_, s) =>
      s.windows.w1.activeTabIds[s.windows.w1.profileId] === "a" && s.splits[splitId]?.tabIds.join() === [...split.splits[splitId].tabIds].reverse().join());
    await run(`ac.store.getState().separateSplit(${jsLiteral(splitId)}); return true;`);
  }
  if (!baseline) {
    const probe = (action) => run(`return expo.modules.SolaraSettings.devLinkCommands(${jsLiteral(action)});`);
    await probe("begin");
    try {
      await menu("w1", "copyUrl");
      assert.deepEqual(await probe("read"), [`${base}/a`]);
      await bridge("copyUrlAsMarkdown");
      assert.equal((await probe("read")).at(-1), `[Page /a](${base}/a)`);
      await press("C", 8, ["command", "shift"]);
      assert.equal((await probe("read")).at(-1), `${base}/a`);
      const page = await app.page("/a");
      await page.eval("getSelection().selectAllChildren(document.body); true");
      const beforeRendererCopy = (await probe("read")).length;
      await run('return expo.modules.SolaraTabPool.devPageEvent("a", "onCommand", { command: "copyLinkToHighlight" });');
      await until("renderer copy link to highlight", async () => {
        const copied = await probe("read");
        return copied.length === beforeRendererCopy + 1 && copied.at(-1)?.includes("#:~:text=");
      });
      await menu("w1", "copyUrl");
      await until("quote offer then native toast action", async () => {
        await probe("quote");
        return (await probe("read")).at(-1)?.includes("#:~:text=");
      });
      await menu("w1", "copyUrl");
      await until("quote offer receipt", async () => (await probe("offer")).length > 0);
      const captured = (await probe("read")).length;
      await run(`ac.store.getState().navigate("a", ${jsLiteral(`${base}/a?new-document`)}); return true;`);
      await until("quote source navigated", s => s.tabs.a.url === `${base}/a?new-document`);
      await probe("quote");
      assert.equal((await probe("read")).length, captured, "stale quote action copied from a newer document");
      await run(`ac.store.getState().navigate("a", ${jsLiteral(`${base}/a`)}); return true;`);
      await until("copy fixture restored", s => s.tabs.a.url === `${base}/a`);
      await page.eval("getSelection().removeAllRanges(); true");
      const count = (await probe("read")).length;
      await menu("w1", "copyQuoteLink");
      await handledNatively("copy, Markdown, shortcut, quote toast and empty quote");
      assert.equal((await probe("read")).length, count);
      pass("native copy and quote effects use scoped clipboard capture");
    } finally { await probe("end"); }
  }
  const bookmark = await run(`return ac.bookmarks.addBookmark({ profileId: "default", title: "Command bookmark", url: ${jsLiteral(`${base}/bookmark`)} });`);
  const folder = await run('return ac.bookmarks.addBookmarkFolder({ profileId: "default", title: "Command folder" });');
  const bookmarkRows = () => run('return expo.modules.SolaraApp.devMenuItems("Bookmarks", null);');
  await until("native Bookmarks menu refresh", async () => {
    const rows = await bookmarkRows();
    const bar = rows.find(row => row.title === "Bookmarks Bar")?.items ?? [];
    return rows.some(row => row.title === "Command bookmark")
      && bar.some(row => row.title === "Command bookmark")
      && bar.some(row => row.title === "Command folder");
  });
  pass("Bookmarked pages and folders appear in the native menu");
  async function openBookmarkIn(windowId, tabId) {
    const before = await nativeState();
    if (!baseline) {
      await run('return expo.modules.SolaraSettings.devLinkCommands("begin");');
      try { await menu(windowId, "copyUrl"); assert.deepEqual(await run('return expo.modules.SolaraSettings.devLinkCommands("read");'), before.tabs[tabId].url ? [before.tabs[tabId].url] : []); await handledNatively("copy routed native target"); }
      finally { await run('return expo.modules.SolaraSettings.devLinkCommands("end");'); }
    }
    await menu(windowId, "openBookmark", bookmark);
    await until("bookmark URL on routed native tab", (s) => s.tabs[tabId]?.url === `${base}/bookmark`);
    await handledNatively("openBookmark");
    const after = await nativeState();
    for (const [id, t] of Object.entries(before.tabs)) {
      if (id !== tabId) assert.equal(after.tabs[id]?.url, t.url, `bookmark changed unrelated tab ${id}`);
    }
    for (const id of [folder, "deleted-bookmark-id"]) {
      await menu(windowId, "openBookmark", id);
      await handledNatively("invalid bookmark consumed");
      assert.equal((await nativeState()).tabs[tabId]?.url, `${base}/bookmark`);
    }
    pass("bookmark menu target and consumed no-ops", { windowId, tabId });
  }
  await openBookmarkIn("w1", "a");
  const fixtureLoads = loads("/a");
  await run(`ac.store.getState().navigate("a", ${jsLiteral(`${base}/a`)}); return true;`);
  await until("bookmark leaves page ready for existing checks", async (s) =>
    loads("/a") > fixtureLoads && s.tabs.a.url === `${base}/a` && s.live?.a?.isLoading === false &&
    await run(`return ac.webviews.get("a").navigationEntries().then(entries =>
      entries.some(entry => entry.current && entry.url === ${jsLiteral(`${base}/a`)}));`));
  if (!baseline) await sharedPinCommands(base);
  if (!baseline) {
    const engineUrl = `${base}/engine-consent`;
    const engineTab = await run(`return ac.store.getState().newTab("w1", { url: ${jsLiteral(engineUrl)}, snapshot: { engine: "chromium" } });`);
    let page;
    try {
      const ready = await until("clean Chromium consent fixture", state => state.tabs[engineTab]?.url === engineUrl
        && state.tabs[engineTab]?.engine === "chromium" && state.windows.w1.activeTabIds[state.windows.w1.profileId] === engineTab
        && state.live?.[engineTab]?.isLoading === false);
      assert.equal(ready.tabs[engineTab].pinned, false);
      assert.equal(ready.tabs[engineTab].pageIn, undefined);
      assert.deepEqual(Object.values(ready.tabs).filter(t => t.url === engineUrl).map(t => t.id), [engineTab]);
      page = await app.page(t => t.url === engineUrl);
      assert.equal((await app.targets()).filter(t => t.type === "page" && t.url === engineUrl).length, 1);
      await page.eval("document.body.innerHTML += '<input id=engine-consent value=original>'; document.querySelector('#engine-consent').value='unsaved'; true");
      assert.equal(await page.eval("document.querySelector('#engine-consent').value"), "unsaved");
      const before = await nativeState();
      assert.equal(before.tabs[engineTab].engine, "chromium", "consent must start on Chromium");
      assert.equal(before.windows.w1.activeTabIds[before.windows.w1.profileId], engineTab, "menu must toggle the edited tab");
      pass("engine consent fixture", { tabId: engineTab, url: engineUrl, engine: before.tabs[engineTab].engine, priorEngine: before.tabs.a.engine });
      const confirmations = await run('return expo.modules.SolaraSettings.devEngineCommands("cancel");');
      await menu("w1", "togglePageEngine");
      await handledNatively("engine consent dispatch");
      const cancelled = await until("native engine consent cancellation", async () => (await run('return expo.modules.SolaraSettings.devEngineCommands("cancel");')) > confirmations);
      assert.equal(cancelled.tabs[engineTab].engine, "chromium");
      assert.deepEqual(cancelled.tabs[engineTab].navigation, before.tabs[engineTab].navigation);
      assert.equal(await page.eval("document.querySelector('#engine-consent').value"), "unsaved");
      await handledNatively("engine cancellation keeps the original document");
      await run('return expo.modules.SolaraSettings.devEngineCommands("confirm");');
      await menu("w1", "togglePageEngine");
      await until("native engine replacement", state => state.tabs[engineTab].engine === "webkit");
      await bridge("togglePageEngine");
      await until("native engine return", state => state.tabs[engineTab].engine === "chromium");
      await handledNatively("engine switch menu and bridge");
      const alternateOrigin = base.replace("127.0.0.1", "localhost");
      const alternate = `${alternateOrigin}/engine-rule`;
      await run(`ac.store.getState().updateSettings({ websiteEngines: { [${jsLiteral(alternateOrigin)}]: "webkit" } }); return true;`);
      await until("the native website rule is set", state => state.settings.websiteEngines?.[alternateOrigin] === "webkit");
      await until("the Chromium page returns", async state =>
        state.tabs[engineTab]?.url === engineUrl && !!(await app.pageTarget(engineUrl)));
      page.close();
      page = await app.page(t => t.url === engineUrl);
      await page.call((url) => { setTimeout(() => { location.href = url; }, 0); }, [alternate]);
      await until("cross-site rule follows in Swift", async state => state.tabs[engineTab]?.engine === "webkit" && state.tabs[engineTab]?.url === alternate
        && await run(`return expo.modules.SolaraSettings.engineBackAvailable(${jsLiteral(engineTab)});`));
      assert.equal(await run(`return expo.modules.SolaraSettings.engineCommand(${jsLiteral(engineTab)}, "back", "{}");`), true);
      await until("Back restores the source engine and page", state => state.tabs[engineTab]?.engine === "chromium" && state.tabs[engineTab]?.url === engineUrl);
      await handledNatively("cross-site engine rule and Back");
      pass("cross-site engine rule and Back run in Swift");
    } catch (error) {
      evidence.push({ label: "engine consent diagnostics", error: String(error), tabId: engineTab, state: await nativeState(),
        trace: (await run('return expo.modules.SolaraApp.devFocusHandoffTrace();')).filter(line => /engine/.test(line)) });
      writeFileSync(join(output, "evidence.json"), JSON.stringify(evidence, null, 2));
      throw error;
    } finally {
      await run('return expo.modules.SolaraSettings.devEngineCommands("end");');
      page?.close();
      await run(`ac.store.getState().closeTab(${jsLiteral(engineTab)}); ac.store.getState().activate("a"); return true;`);
      await until("original page active after engine fixture", state => !state.tabs[engineTab] && state.windows.w1.activeTabIds[state.windows.w1.profileId] === "a");
    }
  }
  await reloads("reload asks the page again", "/a", () => menu("w1", "reload"));
  await reloads("forceReload asks the page again", "/a", () => menu("w1", "forceReload"));
  await reloads("a real ⌘R reloads through the menu", "/a", () => press("r", 15, ["command"]));
  await reloads("reload through the JS bridge", "/a", () => bridge("reload"));
  await step("zoomIn zooms the active page", () => menu("w1", "zoomIn"), (_, s) => tab(s, "a").zoom > 1);
  assert.ok(Math.abs(tab(await nativeState(), "b").zoom - 1) < 0.001, "the background tab on another host keeps its zoom");
  await step("zoomOut zooms it back", () => menu("w1", "zoomOut"), (_, s) => Math.abs(tab(s, "a").zoom - 1) < 0.001);
  await step("zoomIn again", () => menu("w1", "zoomIn"), (_, s) => tab(s, "a").zoom > 1);
  await step("zoomReset resets it", () => menu("w1", "zoomReset"), (_, s) => Math.abs(tab(s, "a").zoom - 1) < 0.001);

  await step("toggleMute mutes the site", () => menu("w1", "toggleMute"), (_, s) => tab(s, "a").muted === true);
  await step("toggleMute unmutes it", () => menu("w1", "toggleMute"), (_, s) => tab(s, "a").muted === false);

  await step("viewSource opens the page's source beside it", () => menu("w1", "viewSource"),
    (b, s) => Object.values(s.tabs).some((t) => !b.tabs[t.id] && t.url === `view-source:${base}/a` && t.openerId === "a"));

  await run('ac.store.getState().activate("a"); return true;');
  await until("the first page is active again", (s) => s.windows.w1.activeTabIds[s.windows.w1.profileId] === "a");
  await menu("w1", "emailPageLocation");
  const external = await run("return expo.modules.SolaraSettings.devPageCommands();");
  assert.equal(external.debug, true, "devPageCommands needs a Debug build");
  assert.equal(external.lastExternal, `mailto:?subject=${encodeURIComponent("Page /a")}&body=${encodeURIComponent(`${base}/a`)}`, "the mail draft Swift would open");
  await handledNatively("emailPageLocation builds the mail draft natively (a hidden instance opens no mail app)");
  pass("emailPageLocation builds the mail draft natively (a hidden instance opens no mail app)");

  const small = await run(`return ac.store.getState().createWindow({ url: ${jsLiteral(`${other}/c`)}, small: true });`);
  await until("Little Solara window", (s) => s.windows[small]?.kind === "small");
  const smallTab = (s) => s.windows[small].activeTabIds[s.windows[small].profileId];
  const loaded = Date.now() + 15000;
  while (loads("/c") < 1) {
    assert.ok(Date.now() < loaded, "Little Solara's page never loaded");
    await sleep(100);
  }
  await sleep(500);
  const mainZoom = tab(await nativeState(), "a").zoom;
  await step("zoomIn in Little Solara zooms its own page", () => menu(small, "zoomIn"), (_, s) => tab(s, smallTab(s)).zoom > 1);
  await sleep(500);
  assert.equal(tab(await nativeState(), "a").zoom, mainZoom, "the main window's page, on another host, keeps its zoom");
  await step("zoomReset in Little Solara", () => menu(small, "zoomReset"), (_, s) => Math.abs(tab(s, smallTab(s)).zoom - 1) < 0.001);
  const mainLoads = loads("/a");
  await reloads("reload in Little Solara reloads its own page", "/c", () => menu(small, "reload"));
  await sleep(500);
  assert.equal(loads("/a"), mainLoads, "the main window's page is not reloaded");

  await openBookmarkIn(small, smallTab(await nativeState()));
  const blank = await run('return ac.store.getState().newTab("w1", {});');
  await openBookmarkIn("w1", blank);
  await run('ac.store.getState().activate("a"); return true;');
  await run(`ac.runCommand({ command: "openBookmark", arg: ${jsLiteral(bookmark)}, windowId: "w1" }); return true;`);
  await until("bookmark direct bridge", (s) => s.tabs.a.url === `${base}/bookmark`);
  await handledNatively("bookmark direct bridge");
  await run(`ac.store.getState().openPeek("a", ${jsLiteral(`${base}/peek`)}); return true;`);
  const peek = await until("bookmark Peek ready", (s) => !!s.peeks?.w1?.tabId);
  if (!baseline) {
    const peekId = peek.peeks.w1.tabId;
    const probe = (action) => run(`return expo.modules.SolaraSettings.devLinkCommands(${jsLiteral(action)});`);
    const rendererCopy = () => run(`return expo.modules.SolaraTabPool.devPageEvent(${jsLiteral(peekId)}, "onCommand", { command: "copyLinkToHighlight" });`);
    const peekPage = await app.page("/peek");
    await peekPage.eval("getSelection().selectAllChildren(document.body); true");
    await probe("begin");
    try {
      assert.equal(await rendererCopy(), true);
      await until("renderer copy from a visible Peek", async () => (await probe("read"))[0]?.startsWith(`${base}/peek#:~:text=`));
      pass("renderer copy link to highlight targets the visible Peek");

      await probe("holdQuoteResult");
      assert.equal(await rendererCopy(), true);
      await until("Peek renderer returned the quote", async () => (await probe("quoteResult"))[0] === "ready");
      await run('ac.store.getState().closePeek("w1"); return true;');
      await until("the quote source retired", (s) => !s.peeks.w1 && !s.tabs[peekId]);
      const replacementPeekId = await run(`return ac.store.getState().openPeek("a", ${jsLiteral(`${base}/peek`)});`);
      assert.notEqual(replacementPeekId, peekId);
      await until("another Peek is visible at the same URL", (s) => s.peeks.w1?.tabId === replacementPeekId);
      const beforeDelivery = await probe("read");
      assert.equal(beforeDelivery.length, 1);
      assert.deepEqual(await probe("deliverQuoteResult"), beforeDelivery);
      pass("a pending renderer quote from a retired Peek cannot write to the clipboard");
    } finally { await probe("end"); }
  }
  await openBookmarkIn("w1", (await nativeState()).peeks.w1.tabId);
  await run('ac.store.getState().closePeek("w1"); return true;');
  const privateWindow = await run('return ac.store.getState().createWindow({ incognito: true, profileId: "default", url: "about:blank" });');
  const privateState = await until("private bookmark window", (s) => !!s.windows[privateWindow]);
  await openBookmarkIn(privateWindow, privateState.windows[privateWindow].activeTabIds[privateState.windows[privateWindow].profileId]);
  await run(`ac.store.getState().navigate("a", ${jsLiteral(`${base}/slow`)}); return true;`);
  await until("the slow page is loading", (s) => s.live?.a?.isLoading === true);
  await step("stop ends the load", () => menu("w1", "stop"), (_, s) => s.live?.a?.isLoading === false);

  const services = (action, urls = []) => run(`return expo.modules.SolaraSettings.devBrowserServiceCommands(${jsLiteral(action)}, ${jsLiteral(urls)});`);
  async function pick(windowId, urls, trigger = () => menu(windowId, "openFile"), mutate = null) {
    if (baseline) {
      await run(`globalThis.filePickerOriginal = expo.modules.SolaraShell.pickFiles; expo.modules.SolaraShell.pickFiles = () => new Promise(resolve => { globalThis.finishFilePicker = resolve; }); return true;`);
    } else await services("begin");
    try {
      await trigger();
      if (baseline) await until("baseline picker pending", async () => await run("return typeof finishFilePicker === 'function';"));
      if (!baseline) assert.deepEqual(await services("read"), ["picker"]);
      if (mutate) await mutate();
      if (baseline) await run(`finishFilePicker(${jsLiteral(urls)}); return true;`);
      else await services("complete", urls);
      await handledNatively("Open File picker completion");
    } finally {
      if (baseline) await run(`expo.modules.SolaraShell.pickFiles = filePickerOriginal; delete globalThis.finishFilePicker; delete globalThis.filePickerOriginal; return true;`);
      else await services("end");
    }
  }
  await run('ac.store.getState().activate("a"); return true;');
  const cancelBefore = await nativeState();
  await pick("w1", []);
  assert.deepEqual((await nativeState()).windows.w1.tabIds, cancelBefore.windows.w1.tabIds);
  pass("file picker cancellation creates no tabs");
  const files = ["file:///solara-fixture-one.html", "file:///solara-fixture-two.html"];
  await pick("w1", files, () => press("o", 31, ["command"]));
  await until("two files with last active", s => s.tabs[s.windows.w1.activeTabIds[s.windows.w1.profileId]]?.url === files[1]);
  assert.equal(Object.values((await nativeState()).tabs).filter(t => files.includes(t.url)).length, 2);
  pass("Open File shortcut opens all files and activates last");
  await run('ac.store.getState().activate("a"); return true;');
  const staleURL = "file:///solara-stale-picker.html";
  await pick("w1", [staleURL], () => bridge("openFile"), () => run('ac.store.getState().activate("b"); return true;'));
  if (baseline) await until("baseline picker retargets after active tab change", s => Object.values(s.tabs).some(t => t.url === staleURL));
  else assert.ok(!Object.values((await nativeState()).tabs).some(t => t.url === staleURL));
  pass("picker active-target race", { baselineRetargets: baseline });
  const promotedSmallTab = smallTab(await nativeState());
  await menu(small, "openFile");
  await until("Open File expands Little Solara without picker", s => !s.windows[small] && s.tabs[promotedSmallTab]?.windowId !== small);
  await handledNatively("Little Solara Open File");
  await run('ac.store.getState().activate("a"); return true;');
  await run(`ac.store.getState().openPeek("a", ${jsLiteral(`${base}/service-peek`)}); return true;`);
  const servicePeek = (await until("service Peek", s => !!s.peeks.w1)).peeks.w1.tabId;
  await menu("w1", "openFile");
  await until("Open File promotes Peek without picker", s => !s.peeks.w1 && s.windows.w1.activeTabIds[s.windows.w1.profileId] === servicePeek);
  await handledNatively("Peek Open File");
  await until("autofill source ready", async () => !!(await run(`return JSON.parse(expo.modules.SolaraStoreAdapter.pageFacts(${jsLiteral(servicePeek)}) || "null")?.ready;`)));
  if (!baseline) {
    await services("begin");
    try {
      await services("shown");
      await menu("w1", "autofill");
      assert.deepEqual(await services("read"), ["field"]);
      await services("refused");
      await menu("w1", "autofill", "passwords");
      assert.deepEqual((await services("read")).slice(-2), ["passwords", "settings:passwords:default"]);
      await menu(privateWindow, "autofill");
      assert.equal((await services("read")).at(-1), "settings:autofill:default");
      await handledNatively("autofill shown/refused and private Settings profile");
      pass("native autofill modes, successful suggestion suppresses Settings, private refusal uses original profile");
    } finally { await services("end"); }
  } else {
    await run(`globalThis.autofillOriginals = [expo.modules.SolaraChromeUI.showAutofillSuggestions, expo.modules.SolaraSettings.navigate, expo.modules.SolaraShell.openWindow];
      globalThis.autofillCalls = []; globalThis.autofillShown = true;
      expo.modules.SolaraChromeUI.showAutofillSuggestions = (id, passwords) => { autofillCalls.push(passwords ? "passwords" : "field"); return Promise.resolve(autofillShown); };
      expo.modules.SolaraSettings.navigate = (pane, profile) => { autofillCalls.push("settings:" + pane + ":" + profile); return Promise.resolve(); };
      expo.modules.SolaraShell.openWindow = () => Promise.resolve(); return true;`);
    try {
      await menu("w1", "autofill");
      await until("baseline autofill shown", async () => (await run("return autofillCalls;")).length === 1);
      assert.deepEqual(await run("return autofillCalls;"), ["field"]);
      await run("autofillShown = false; return true;");
      await menu("w1", "autofill", "passwords");
      await until("baseline passwords Settings", async () => (await run("return autofillCalls;")).at(-1) === "settings:passwords:default");
      assert.deepEqual((await run("return autofillCalls;")).slice(-2), ["passwords", "settings:passwords:default"]);
      await menu(privateWindow, "autofill");
      await until("baseline private Settings", async () => (await run("return autofillCalls;")).at(-1) === "settings:autofill:null");
      assert.equal((await run("return autofillCalls;")).at(-1), "settings:autofill:null");
      pass("baseline autofill success/refusal and private default Settings profile");
    } finally {
      await run(`expo.modules.SolaraChromeUI.showAutofillSuggestions = autofillOriginals[0]; expo.modules.SolaraSettings.navigate = autofillOriginals[1]; expo.modules.SolaraShell.openWindow = autofillOriginals[2]; delete globalThis.autofillOriginals; delete globalThis.autofillCalls; delete globalThis.autofillShown; return true;`);
    }
  }
  const pickerWindow = await run(`return ac.store.getState().createWindow({ url: ${jsLiteral(`${base}/picker-window`)} });`);
  await until("second picker window", s => !!s.windows[pickerWindow]);
  const mainTabs = (await nativeState()).windows.w1.tabIds;
  await pick(pickerWindow, ["file:///solara-second-window.html"]);
  await until("picker stays in invoking window", s => Object.values(s.tabs).some(t => t.windowId === pickerWindow && t.url === "file:///solara-second-window.html"));
  assert.deepEqual((await nativeState()).windows.w1.tabIds, mainTabs);
  const closedURL = "file:///solara-closed-picker.html";
  await pick(pickerWindow, [closedURL], () => menu(pickerWindow, "openFile"), async () => {
    await menu(pickerWindow, "closeWindow");
    await until("picker invoking window closed", s => !s.windows[pickerWindow]);
  });
  if (baseline) await until("baseline closed picker reroutes", s => Object.values(s.tabs).some(t => t.url === closedURL));
  else assert.ok(!Object.values((await nativeState()).tabs).some(t => t.url === closedURL));
  pass("picker second-window isolation and closed-window receipt");
  for (const id of [...(await nativeState()).windowOrder]) await run(`ac.store.getState().closeWindow(${jsLiteral(id)}); return true;`);
  await until("no browser windows", s => s.windowOrder.length === 0);
  const noWindowFiles = ["file:///solara-no-window-one.html", "file:///solara-no-window-two.html"];
  await pick(null, noWindowFiles, () => bridge("openFile", null));
  const created = await until("no-window picker creates window", s => s.windowOrder.length === 1);
  const createdWindow = created.windowOrder[0];
  const expected = baseline ? noWindowFiles[0] : noWindowFiles[1];
  assert.equal(created.tabs[created.windows[createdWindow].activeTabIds[created.windows[createdWindow].profileId]]?.url, expected);
  assert.equal(Object.values(created.tabs).filter(t => noWindowFiles.includes(t.url)).length, baseline ? 1 : 2);
  pass("no-window multiple-file behavior", { expectedFiles: baseline ? 1 : 2 });

  writeFileSync(join(output, "result.json"), JSON.stringify({ passed: true, checks: evidence.map((e) => e.label) }, null, 2));
  console.log(`${evidence.length}/${evidence.length} passed`);
} finally {
  if (app) await app.quit();
  server.closeAllConnections();
  await new Promise((done) => server.listening ? server.close(done) : done());
}
