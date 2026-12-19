#!/usr/bin/env node
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { createServer as createTcpServer } from "node:net";
import { tmpdir } from "node:os";
import { fileURLToPath } from "node:url";
import { futureFixtureDelta, misnamedFixtureBatch } from "../../../packages/sync/scripts/local-sync-fixture.mjs";
import { listSyncFiles } from "../../../packages/sync/scripts/e2e-files.mjs";
import { seedCommitted } from "../../../packages/sync/scripts/committed-join-fixture.mjs";
import { join, resolve } from "node:path";
import { crashReportsForInstance, devtools, launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const LEGS = ["control", "defaults", "off", "unavailable", "safe", "layout", "newtab", "audit", "onboarding", "little-solara", "settings", "primary-window", "sync", "calibrate"];
const DEFAULT_LEGS = ["control", "defaults", "off", "unavailable", "safe", "layout", "newtab", "audit", "onboarding", "little-solara", "settings"];
const HELP = `usage: node apps/browser/scripts/rn-off-test.mjs <Debug Solara.app> [leg…] [--list] [--json <file>] [--shots <dir>] [--omnibox-only]

Solara launched with React Native off by default, read only through native probes. The Settings leg
also uses a React Native control to exercise the existing JavaScript CSV entry points.
Each launch is hidden, with its own data folder, and points React Native's bundle location (SOLARA_JS_LOCATION) at a
listener this script owns, so any request React Native makes for its bundle or the packager's status is counted.

  control  SOLARA_REACT_NATIVE=1: React Native starts and asks the listener for its bundle at least once, so the zero the
           off leg asserts proves something
  defaults  the requested layout opens with React Native unset and no contact with the bundle listener
  off      with SOLARA_REACT_NATIVE unset, React Native never starts (storeUnavailable.state's reactNativeStarted, the
           "[launch] React Native is off" line), native launch has started the tab pool, set the engine, Chrome UI,
           extension and downloads handlers, started the updater, Settings' services, the sidebar drag bridge and
           pairing (storeUnavailable.state's nativeSetup) and declared every hosted kind, a window
           opens, its tab loads a page from a local server (the server
           sees the request, Chrome lists the target and the store hosts it), ⌘, opens Settings, and shortcuts create
           a tab, a browser window and a private window. Native counts stay zero through Quit and the bundle listener
           sees no requests. Quit ends the process within 15 s with no crash report or teardown
           watchdog line (the exit status of an \`open\`ed process can't be read, so exit 0 is not observed directly)
  unavailable  a failed store open leaves React Native off even when explicitly enabled
  safe     opt in to React Native, then verify Safe Mode keeps it off and opens native Settings
  layout   native probes check sidebar rows and a click, card placement, split panes, a frozen shared page and a permission prompt
  newtab   ⌘T shows a focused native New Tab hero and its extras, and the hero can navigate
  audit    the features React Native off still lacks, one check each, pressed through the Debug probe input.key and
           read from state.snapshot; --json writes every result for the work list
  onboarding  finish a fresh setup, resume a committed join, show the safe-mode notice and deliver an external URL
  little-solara  open an outside link in Little Solara, use its native chrome, expand and close
  settings  run Settings actions with React Native off and on, with a password CSV round trip across both
  primary-window  native layout: a second window of a synced profile adds the sync button beside the profile name,
           shown while the pointer is over the header; a linked window shows its own, and each opens a menu of the
           Window menu's sync commands. The rail has none. Closing, Don't Sync and turning off sync remove it live.
           --shots writes primary header captures (light/dark, hovered/resting) and linked header captures (hovered).
  sync     not run by default: two Macs with React Native off sync through one scratch folder (A turns sync on, B
           joins with A's recovery phrase, a profile rename on each reaches the other), then a third with React Native
           on, its JS from Metro on METRO_PORT, joins, swaps renames with A and keeps syncing while its JS thread is
           blocked for 25 s: Swift drives sync without JS either way
  calibrate  not run by default: the same window, tab, Settings and audit checks with React Native on, its JS from
           Metro on METRO_PORT, and no expected failures; every check must pass there, or it can't tell when a later
           slice fixes its feature

--omnibox-only runs the command panel check alone in audit or calibrate.

A check that fails today for a known reason is an expected failure (XFAIL, with its reason in EXPECTED) and keeps the
run green; one that then passes fails the run with "drop the xfail", so the list only ever shrinks. The layout leg checks that retired interface overrides leave the native layout in place.`;

const args = process.argv.slice(2);
if (args.includes("--list")) {
  console.log(LEGS.join("\n"));
  process.exit(0);
}
const jsonAt = args.indexOf("--json");
const jsonFile = jsonAt >= 0 ? resolve(args[jsonAt + 1] ?? "") : null;
const shotsAt = args.indexOf("--shots");
if (shotsAt >= 0) assert.ok(args[shotsAt + 1] && !args[shotsAt + 1].startsWith("--"), "--shots needs a directory");
const shots = shotsAt >= 0 ? resolve(args[shotsAt + 1]) : null;
const positional = args.filter((a, i) => !a.startsWith("--") &&
  (jsonAt < 0 || i !== jsonAt + 1) && (shotsAt < 0 || i !== shotsAt + 1));
if (args.includes("--help") || !positional.length) {
  console.log(HELP);
  process.exit(args.includes("--help") ? 0 : 2);
}
const [appArg, ...picked] = positional;
const appPath = resolve(appArg);
assert.ok(!appPath.startsWith("/Applications/") && !appPath.includes("/build-vista/"), "use an isolated Debug app");
for (const leg of picked) assert.ok(LEGS.includes(leg), `unknown leg ${leg} (--list)`);
const legs = picked.length ? picked : DEFAULT_LEGS;
const omniboxOnly = args.includes("--omnibox-only");
const layout = "native";
const scratch = mkdtempSync(join(tmpdir(), "ac-rn-off-"));
const downloadsDir = join(scratch, "downloads");
mkdirSync(downloadsDir);
const rep = reporter(join(scratch, "rn-off-test.log"), { name: `rn-off-test (${layout} layout)` });
const q = JSON.stringify;

const EXPECTED = {};
const outcomes = [];

let calibrating = false;
const check = async (checkName, fn) => {
  const name = calibrating ? `calibrate:${checkName}` : checkName;
  const reason = calibrating ? undefined : EXPECTED[checkName];
  let error = null;
  let evidence;
  const t0 = Date.now();
  try {
    evidence = await fn();
  } catch (e) {
    error = e;
  }
  const first = (e) => String(e?.message ?? e).split("\n")[0].slice(0, 300);
  outcomes.push({ name, layout, ok: !error, expectedFailure: reason ?? null, error: error ? first(error) : null, evidence: evidence ?? null });
  if (reason && error) {
    rep.say(`XFAIL ${name}: ${reason} (${first(error)})`);
    return false;
  }
  if (reason && !error) {
    rep.record(name, { ms: Date.now() - t0, error: new Error(`passed, but EXPECTED lists it (${reason}): drop the xfail`) });
    return true;
  }
  rep.record(name, { ms: Date.now() - t0, error, evidence });
  return !error;
};

const listenMetro = async () => {
  const seen = [];
  const server = createTcpServer((socket) => {
    seen.push(Date.now());
    socket.on("error", () => {});
    socket.once("data", (d) => seen.push(String(d).split("\r\n")[0]));
    socket.end("HTTP/1.1 503 Service Unavailable\r\ncontent-length: 0\r\nconnection: close\r\n\r\n");
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  return { port: server.address().port, requests: () => seen.filter((x) => typeof x === "string"), connections: () => seen.filter((x) => typeof x === "number").length, close: () => server.close() };
};
const listenPages = async () => {
  const hits = [];
  const server = createServer((req, res) => {
    hits.push(req.url);
    if (req.url.startsWith("/download")) {
      res.writeHead(200, { "content-type": "text/plain", "content-disposition": 'attachment; filename="rn-off.txt"' });
      return res.end("rn-off download");
    }
    const name = req.url.slice(1).replace(/[^a-z0-9-]/gi, "") || "page";
    res.writeHead(200, { "content-type": "text/html" });
    res.end(`<!doctype html><title>${name}</title><p id="ready" tabindex="0">${name}</p><a href="/linked">link</a>`);
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  return { url: (name) => `http://127.0.0.1:${server.address().port}/${name}`, hits, close: () => server.close() };
};
const tcpPeers = (pid) => {
  try {
    return execFileSync("lsof", ["-nP", "-a", "-p", String(pid), "-iTCP"], { encoding: "utf8", timeout: 10000 }).split("\n").slice(1).filter(Boolean);
  } catch (error) {
    if (error.status !== 1 || error.stderr?.length) throw error;
    return [];
  }
};

const until = async (what, read, accept, ms = auditing ? 8000 : 20000) => {
  let last;
  for (const end = Date.now() + ms; Date.now() < end; await sleep(200)) {
    try {
      last = await read();
      if (accept(last)) return last;
    } catch (e) {
      if (/exited/.test(e.message)) throw e;
      last = e.message;
    }
  }
  throw new Error(`${what} within ${ms / 1000} s; last: ${q(last).slice(0, 300)}`);
};

const running = new Set();
let auditing = false;
const start = async (name, { off, metro, pages, onboarded = true, tabs = 1, env = {}, fresh = true, fixture, files, urls, settings = {} }) => {
  const saved = fixture ?? (fresh && tabs ? session({
    tabs: Array.from({ length: tabs }, (_, i) => ({ id: `t${i + 1}`, url: pages.url(`${name}-${i + 1}`), title: `${name}-${i + 1}` })),
    settings: {
      showSelectionSearch: true,
      ...settings,
      developerMode: { default: { on: [], off: ["127.0.0.1"], reload: "reload" } },
    },
  }) : undefined);
  const app = await launch(appPath, {
    data: join(scratch, name), fresh, onboarded, ready: false, session: saved, files, urls, js: `localhost:${metro.port}`,
    env: { SOLARA_REACT_NATIVE: off ? null : "1", SOLARA_DOWNLOADS_DIR: downloadsDir, SOLARA_OMNIBOX_TIMING: process.env.SOLARA_OMNIBOX_TIMING, ...env },
  });
  running.add(app);
  rep.log(`launched pid ${app.pid} for ${name}${off ? " with React Native off" : ""}, bundle location localhost:${metro.port}`);
  return app;
};
const stop = async (app) => {
  running.delete(app);
  return app.quit();
};
const storeOpened = (app) => until("the native store opened", () => app.probe("storeUnavailable.state", {}, { timeout: 5000 }), (s) => s.storeOpened || s.shown, 60000);
const enableSwiftFixture = async (app) => {
  const { result, error } = await until("Swift sync admits the fixture installation",
    () => app.probe("sync.enable", {}, { timeout: 30000 }).then((result) => ({ result }), (error) => ({ error })),
    ({ result, error }) => error || result.failure !== "Sync storage is unavailable.", 30000);
  if (error) throw error;
  return result;
};
const noReactNative = { factories: 0, roots: 0, bridges: 0, hosts: 0, bundleRequests: 0, localBundleRequests: 0, scriptLoads: 0 };
const assertNoReactNative = (state) => {
  assert.equal(state.reactNativeStarted, false);
  assert.deepEqual(state.reactNative, noReactNative);
  return state.reactNative;
};
const assertQuitCounts = (app) => {
  const match = app.output().match(/\[react-native-probe\] quit (\{[^\n]+\})/);
  assert.ok(match, "native React Native counts were recorded at quit");
  assert.deepEqual(JSON.parse(match[1]), noReactNative);
};
const snapshot = (app, args = {}) => app.snapshot(args, { timeout: 10000 });
const browserWindow = (snap) => snap.windows?.find((w) => w.id === "w1");
const safeModeWindow = (state) => state.windows?.find((window) => window.kind === "browser" && window.visible);
const safeModeToast = (state) => safeModeWindow(state)?.overlays?.find((overlay) =>
  overlay.kind === "toast" && overlay.title === "Solara started in safe mode" && overlay.appear >= 0.99);
const press = (app, key, keyCode, modifiers = ["command"], how = {}) => app.probe("input.key", { windowId: "w1", key, modifiers, keyCode, ...how }, { timeout: 10000 });
const inPage = { focus: "page", send: true };
const sendKey = { responder: true };

if (legs.includes("control")) {
  const metro = await listenMetro();
  const pages = await listenPages();
  try {
    const app = await start("control", { off: false, metro, pages });
    try {
      await check("control-react-native-starts", async () => {
        const state = await storeOpened(app);
        assert.equal(state.reactNativeStarted, true, "React Native starts when explicitly enabled");
        await until("React Native asked the listener for its bundle", async () => metro.connections(), (n) => n > 0, 30000);
        const counts = (await until("React Native created a root and a runtime", () => app.probe("storeUnavailable.state", {}),
          (s) => s.reactNative?.roots > 0 && s.reactNative.bridges + s.reactNative.hosts > 0)).reactNative;
        assert.equal(counts.factories, 1);
        assert.ok(counts.bundleRequests > 0);
        if (counts.bridges > 0) assert.ok(counts.scriptLoads > 0);
        return { ...counts, connections: metro.connections(), requests: metro.requests().slice(0, 4) };
      });
    } finally {
      await stop(app).catch((e) => rep.log(`couldn't quit the control: ${e.message}`));
    }
  } finally {
    metro.close();
    pages.close();
  }
}

if (legs.includes("defaults")) {
  const metro = await listenMetro();
  const pages = await listenPages();
  let app;
  try {
    await check("default-launch-without-react-native", async () => {
      app = await start("defaults", { off: true, metro, pages });
      assertNoReactNative(await storeOpened(app));
      const win = await until(`the default window is visible with ${layout} layout`, () => snapshot(app),
        (state) => browserWindow(state)?.visible && browserWindow(state)?.shell?.contract?.nativeLayout === (layout === "native"), 8000);
      const quit = await stop(app);
      assert.equal(quit.how, "quit");
      assertQuitCounts(app);
      assert.equal(metro.connections(), 0);
      return { nativeLayout: browserWindow(win).shell.contract.nativeLayout, ...noReactNative };
    });
  } finally {
    if (app && running.has(app)) await stop(app);
    metro.close();
    pages.close();
  }
}

if (legs.includes("unavailable")) {
  const metro = await listenMetro();
  const pages = await listenPages();
  try {
    await check("off-store-unavailable", async () => {
      const app = await start("unavailable", { off: true, metro, pages, tabs: 0, env: {
        SOLARA_TEST_STORE_OPEN_FAIL: "openFailed", SOLARA_REACT_NATIVE: "1",
      } });
      try {
        const state = await until("the native recovery window is shown with React Native off",
          () => app.probe("storeUnavailable.state", {}, { timeout: 3000 }), (s) => s.shown, 8000);
        assert.equal(state.chromeWindows, 0);
        assertNoReactNative(state);
      } finally {
        const quit = await stop(app);
        assert.equal(quit.how, "quit");
      }
      assertQuitCounts(app);
      assert.equal(metro.connections(), 0);
      return noReactNative;
    });
  } finally {
    metro.close();
    pages.close();
  }
}

if (legs.includes("safe")) {
  const metro = await listenMetro();
  const pages = await listenPages();
  const suite = `solara-rn-off-safe-${process.pid}-${Date.now()}`;
  try {
    await check("off-safe-mode", async () => {
      const app = await start("safe", { off: true, metro, pages, env: {
        SOLARA_LAUNCH_SWITCHES_DEFAULTS: suite, SOLARA_LAUNCH_SWITCHES_OPTION: "1", SOLARA_REACT_NATIVE: "1",
      } });
      try {
        const state = await storeOpened(app);
        assert.equal(state.safeMode, true);
        assert.equal(state.engineSafeMode, true);
        assertNoReactNative(state);
        await until("a Safe Mode browser window", () => snapshot(app),
          (s) => s.windows?.some((w) => w.kind === "browser" && w.visible));
        const win = (await snapshot(app)).windows.find((w) => w.kind === "browser" && w.visible);
        await app.probe("input.key", { windowId: win.id, key: ",", keyCode: 43, modifiers: ["command"] });
        await until("native Settings in Safe Mode", () => snapshot(app),
          (s) => s.windows?.some((w) => w.id === "settings" && w.visible && w.settings));
        assertNoReactNative(await storeOpened(app));
      } finally {
        const quit = await stop(app);
        assert.equal(quit.how, "quit");
      }
      assertQuitCounts(app);
      assert.equal(metro.connections(), 0);
      return noReactNative;
    });
  } finally {
    metro.close();
    pages.close();
    try { execFileSync("defaults", ["delete", suite], { timeout: 5000, stdio: "ignore" }); } catch {}
  }
}

let pageName = "off";
if (legs.includes("off") || legs.includes("audit")) {
  await runLaunch("off");
  auditing = false;
}
if (legs.includes("onboarding")) await runOnboarding();
if (legs.includes("little-solara")) await runLittleSolara();
if (legs.includes("newtab")) await runNewTab();
if (legs.includes("settings")) await runSettingsActions();
if (legs.includes("primary-window")) await runPrimaryWindowMark();
if (legs.includes("sync")) await runNativeSync();
if (legs.includes("layout")) await runLayout();
if (legs.includes("calibrate")) {
  calibrating = true;
  await runLaunch("calibrate");
}

async function runLittleSolara() {
  const metro = await listenMetro();
  const pages = await listenPages();
  const settings = { openLinksInLittleSolara: true, warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false };
  const launchLink = (name) => start(name, { off: true, metro, pages, settings, urls: [pages.url(name)] });
  const small = (snap) => snap.windows?.find((w) => w.kind === "small");
  const bar = (win) => win?.media?.["littleSolara.bar"]?.[0]?.frames;
  const visibleSmall = (app) => until("Little Solara is visible", () => snapshot(app), (s) => small(s)?.visible);
  const click = (app, windowId, x, y) => app.probe("input.click", { windowId, x, y, asKey: true }, { timeout: 5000 });
  const clickControl = (app, win, control) => {
    const [x, y, width, height] = bar(win)[control];
    return click(app, win.id, x + width / 2, y + height / 2);
  };
  let app;
  try {
    const name = "little-link";
    app = await launchLink(name);
    const launchState = await storeOpened(app);
    await check("little-solara-link-loads", async () => {
      assert.equal(launchState.reactNativeStarted, false);
      const url = pages.url(name);
      const read = async () => {
        const state = await snapshot(app);
        const win = small(state);
        const tab = state.tabs.find((t) => t.id === win?.selectedTabId);
        return { win: win && { id: win.id, visible: win.visible, frame: win.frame }, tab };
      };
      const { win, tab } = await until("the linked page loaded in Little Solara", read, ({ win, tab }) =>
        win?.visible && tab?.url === url && tab.title === name && tab.live, 15000);
      assert.ok(pages.hits.includes(`/${name}`));
      assert.equal(tab.windowId, win.id);
      const page = await app.page((target) => target.url === pages.url(name), { timeout: 5000 });
      try {
        const [title, width, height] = await page.eval("[document.title, innerWidth, innerHeight]");
        assert.equal(title, name);
        assert.deepEqual([width, height], [win.frame.width - 12, win.frame.height - 44]);
        return { id: win.id, tabId: tab.id, frame: win.frame, viewport: [width, height] };
      } finally {
        page.close();
      }
    });
    await check("little-solara-chrome", async () => {
      const state = await until("the bar exposes its three controls", () => snapshot(app), (s) => {
        const frames = bar(small(s));
        return frames?.field && frames?.copy && frames?.open;
      });
      const win = small(state);
      assert.deepEqual(bar(win).open, [win.contentFrame.width - 34, 5, 28, 28]);
      await clickControl(app, win, "field");
      await until("the address field opens the panel", () => snapshot(app), (s) => small(s)?.panelOpen);
      await click(app, win.id, win.contentFrame.width / 2, win.contentFrame.height - 40);
      await until("clicking the page dismisses the panel", () => snapshot(app), (s) => small(s)?.panelOpen === false);
      return { frames: bar(win) };
    });
    await check("little-solara-expands-page", async () => {
      const win = small(await visibleSmall(app));
      const page = await app.page((target) => target.url === pages.url(name), { timeout: 5000 });
      try {
        await page.eval("globalThis.littleSolaraReceipt = document.title");
        await clickControl(app, win, "open");
        const moved = await until("the same tab moves into the main window", () => snapshot(app), (s) =>
          !s.windows.some((w) => w.id === win.id) && browserWindow(s)?.selectedTabId === win.selectedTabId &&
          s.tabs.some((t) => t.id === win.selectedTabId && t.windowId === "w1" && t.live));
        assert.equal(await page.eval("globalThis.littleSolaraReceipt"), name);
        return { tabId: win.selectedTabId, window: browserWindow(moved).id };
      } finally {
        page.close();
      }
    });
    await stop(app);
    app = await launchLink("little-close");
    await storeOpened(app);
    await check("little-solara-close", async () => {
      const win = small(await visibleSmall(app));
      await press(app, "w", 13, ["command"], { ...inPage, windowId: win.id });
      const closed = await until("Close removes the small window", () => snapshot(app), (s) =>
        !s.windows.some((w) => w.id === win.id) && !s.tabs.some((t) => t.id === win.selectedTabId));
      assert.ok(browserWindow(closed)?.visible);
      return { id: win.id };
    });
  } finally {
    if (app) await stop(app).catch(() => {});
    metro.close();
    pages.close();
  }
}

async function runOnboarding() {
  const pages = await listenPages();
  const metro = await listenMetro();
  const defaults = { off: true, metro, pages };
  const onboardingEnv = {
    SOLARA_SYNC_DEFAULT_FOLDER: join(scratch, "onboarding-sync"),
    SOLARA_SYNC_REDESIGN: "0", SOLARA_TEST_REAUTH: "granted",
  };
  const forcedOnboardingEnv = { ...onboardingEnv, SOLARA_ONBOARDING: "1" };
  mkdirSync(onboardingEnv.SOLARA_SYNC_DEFAULT_FOLDER);
  try {
    await check("onboarding-fresh-finish", async () => {
      const app = await start("onboarding-fresh", { ...defaults, onboarded: false, tabs: 0, env: forcedOnboardingEnv });
      try {
        assert.equal((await storeOpened(app)).reactNativeStarted, false);
        const first = await until("a first launch shows onboarding", async () => (await snapshot(app)).onboarding,
          (s) => s?.state?.active === true && s.state.visible === true && s.probeSyncRoute === "setup");
        assert.equal(first.state.step, "intro");
        await app.probe("onboarding.next");
        await sleep(600);
        const click = async (label) => {
          const { frame } = await until(`the ${label} control is on screen`, () => app.probe("onboarding.control", { label }),
            (control) => control.found);
          const result = await app.probe("input.click", { windowId: first.state.windowId, x: frame[0] + frame[2] / 2, y: frame[1] + frame[3] / 2 });
          assert.equal(result.delivered, true, `the window receives the ${label} click`);
        };
        await click("Starting fresh");
        await until("Starting fresh is selected", async () => JSON.parse(readFileSync(join(app.data, "onboarding.json"))).source,
          (source) => source === "fresh");
        await click("Continue");
        const layout = await until("the Continue button advances onboarding", async () => (await snapshot(app)).onboarding.state,
          (state) => state.step === "layout");
        const steps = [];
        for (let state = layout; state.active && steps.length < 40;) {
          steps.push(state.step);
          state = await app.probe("onboarding.next");
        }
        assert.ok(steps.includes("outro"), "the flow reaches the outro");
        await until("onboarding disappears after finishing", () => snapshot(app), (s) => s.onboarding?.state?.active === false);
        const saved = await until("onboarding completion is saved", async () => JSON.parse(readFileSync(join(app.data, "onboarding.json"))),
          (doc) => doc.completedAt > 0 && doc.step === "outro");
        assert.equal(saved.source, "fresh");
        return { step: saved.step, source: saved.source, completed: true };
      } finally {
        await stop(app);
      }
    });
    await check("onboarding-resumed-join", async () => {
      const trusted = await start("onboarding-trusted", { ...defaults, env: onboardingEnv });
      const joiningData = join(scratch, "onboarding-joining");
      mkdirSync(joiningData, { mode: 0o700 });
      writeFileSync(join(joiningData, ".solara-probe-scratch"), "", { mode: 0o600 });
      try {
        await storeOpened(trusted);
        await until("the trusted fixture's Swift installation service is ready", () => trusted.probe("sync.status"),
          (state) => state.engine === "swift" && state.status === "off");
        const enabled = await enableSwiftFixture(trusted);
        assert.equal(enabled.enabled, true, `the trusted fixture creates a Swift installation (${enabled.failure})`);
        await until("the trusted fixture publishes its initial profile", () => trusted.probe("sync.drive", { action: "state" }),
          (state) => state.enabled === true && state.status === "updated" && state.lastSyncedAt > 0, 45000);
        seedCommitted(joiningData, onboardingEnv.SOLARA_SYNC_DEFAULT_FOLDER, trusted.data);
      } finally {
        await stop(trusted);
      }
      const app = await start("onboarding-joining", {
        ...defaults, fresh: false, onboarded: false, tabs: 0, env: forcedOnboardingEnv,
        files: { "onboarding.json": { version: 1, startedAt: 1, completedAt: null, step: "source" } },
      });
      try {
        assert.equal((await storeOpened(app)).reactNativeStarted, false);
        const joined = await until("the committed join resumes in onboarding", async () => {
          const { state, probeSyncRoute } = (await snapshot(app)).onboarding;
          return { active: state.active, route: probeSyncRoute };
        }, (s) => s.active === true && s.route === "joined", 60000);
        await app.probe("onboarding.sync", { action: "continueBrowser" });
        await until("the joined flow enters the browser", () => snapshot(app), (s) => s.onboarding?.state?.active === false);
        const completed = await until("joined browser entry is durable", async () => JSON.parse(readFileSync(join(app.data, "onboarding.json"))),
          (doc) => doc.joinedEnteredBrowser === true && doc.completedAt > 0);
        return { route: joined.route, entered: completed.joinedEnteredBrowser };
      } finally {
        await stop(app);
      }
    });
    await check("safe-mode-notice", async () => {
      const app = await start("onboarding-safe-mode", { ...defaults, onboarded: false, env: { SOLARA_TEST_FAILED_LAUNCHES: "1", SOLARA_ONBOARDING: "1" } });
      try {
        const state = await storeOpened(app);
        assert.equal(state.safeModeReason, "failedLaunches");
        assert.equal(state.reactNativeStarted, false);
        const visible = await until("the safe-mode notice is visible", () => snapshot(app), safeModeToast);
        assert.equal(visible.onboarding.state.active, false);
        assert.equal(existsSync(join(app.data, "onboarding.json")), false);
        return { visible: true, reason: state.safeModeReason };
      } finally {
        await stop(app);
      }
    });
    await check("external-link-profile", async () => {
      const url = pages.url("external-link");
      const workspace = session({
        profiles: ["Personal", "Work"], windows: [{ profileId: "work" }],
        tabs: [{ id: "t1", url: pages.url("work-start") }], settings: { openLinksInLittleSolara: false },
      });
      const app = await start("onboarding-external-link", { ...defaults, fixture: workspace, urls: [url] });
      try {
        assert.equal((await storeOpened(app)).reactNativeStarted, false);
        const opened = await until("the launch URL opens in the Work profile", () => snapshot(app),
          (s) => s.tabs?.some((tab) => tab.url === url && tab.profileId === "work"));
        await until("the external page loads", async () => pages.hits, (hits) => hits.includes("/external-link"));
        const binary = join(scratch, "gurl");
        execFileSync("swiftc", [fileURLToPath(new URL("../../../.claude/skills/release/scripts/gurl.swift", import.meta.url)), "-o", binary], { timeout: 30000 });
        const next = pages.url("external-running");
        execFileSync(binary, [String(app.pid), next], { timeout: 15000 });
        await until("the running app opens the external URL in Work", () => snapshot(app),
          (s) => s.tabs?.some((tab) => tab.url === next && tab.profileId === "work"));
        return { profileId: opened.tabs.find((tab) => tab.url === url).profileId };
      } finally {
        await stop(app);
      }
    });
    assert.equal(metro.connections(), 0, "onboarding and external links never started React Native");
  } finally {
    pages.close();
    metro.close();
  }
}

async function runPrimaryWindowMark() {
  const pages = await listenPages();
  const metro = { port: Number(process.env.METRO_PORT ?? 8081) };
  const folder = join(scratch, "primary-window-sync");
  const tooltip = "These tabs sync with your other Macs";
  mkdirSync(folder);
  let app;
  try {
    await check("primary-window-sync-button-follows-open-windows", async () => {
      app = await start("primary-window", {
        off: true, metro, pages, tabs: 3,
        env: { SOLARA_NATIVE_SYNC: "1", SOLARA_SYNC_DEFAULT_FOLDER: folder, SOLARA_SYNC_REDESIGN: "0", SOLARA_TEST_REAUTH: "granted" },
        settings: { tabLayout: "sidebar", shareTabsAcrossWindows: false, sidebarIconsOnly: false, appearance: "light",
          warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
      });
      await storeOpened(app);
      await until("the Swift session is ready to create an installation", () => app.probe("sync.status"),
        (status) => status.engine === "swift" && status.status === "off");
      const enabled = await enableSwiftFixture(app);
      assert.equal(enabled.enabled, true, `sync enabled on the fixture profile (${enabled.failure})`);
      await until("the initial sync cycle settles", () => app.probe("sync.drive", { action: "state" }),
        (s) => s.status === "updated" && s.lastSyncedAt > 0, 60000);

      const ordinaryWindows = (s) => s.windows.filter((w) => w.kind === "browser" && !w.incognito);
      const linkedTooltip = /^Synced as “.+” with your other Macs$/;
      const mark = (shown, count, mode, appearance) => until(
        `the ${appearance} ${mode} header sync button is ${shown ? "present" : "absent"} with ${count} ordinary window(s)`,
        async () => {
          const s = await snapshot(app);
          const sidebar = browserWindow(s)?.sidebarShell;
          const chrome = sidebar?.chrome ? { indicator: sidebar.chrome.indicator, headerDownloads: sidebar.chrome.headerDownloads } : null;
          return { chrome, sync: sidebar?.primarySyncMark ?? null,
            windows: ordinaryWindows(s).map(({ id, profileId }) => ({ id, profileId })) };
        },
        ({ windows, sync, chrome }) => windows.length === count && windows.every((w) => w.profileId === "default") &&
          chrome !== null && (shown
            ? sync !== null && sync.tooltip === tooltip && sync.accessibilityLabel === tooltip && sync.accessibilityElement === true &&
              chrome.indicator !== null &&
              (chrome.headerDownloads === null || Math.abs(sync.rect[0] + sync.rect[2] + 2 - chrome.headerDownloads[0]) < 0.5)
            : sync === null), 20000);
      const linkedMark = (windowId, shown) => until(`the linked window's header sync button is ${shown ? "present" : "absent"}`,
        async () => {
          const s = await snapshot(app);
          return s.windows.find((w) => w.id === windowId)?.sidebarShell?.primarySyncMark ?? null;
        },
        (sync) => shown
          ? sync !== null && linkedTooltip.test(sync.tooltip) && sync.accessibilityLabel === sync.tooltip && sync.accessibilityElement === true
          : sync === null, 30000);
      const column = async (windowId) => (await app.probe("driver.b", { action: "sidebarColumn", windowId })).value;
      const pointer = (windowId, x, y) => app.probe("driver.b", { action: "pointer", windowId, x, y });
      const trailingSlot = (value) => value.chrome.headerDownloads
        ? value.chrome.headerDownloads[0] - 2 - 34 : value.frame[2] - 7 - 34;
      const reveal = async (hovered, appearance, windowId = "w1", downloads = false, inSlot = true) => {
        const frame = (await column(windowId)).frame;
        if (hovered) await pointer(windowId, frame[0] + 30, frame[1] + 20);
        else await pointer(windowId, frame[0] + frame[2] + 200, frame[1] + 300);
        const value = await until(
          `the ${appearance} header sync button in ${windowId} is ${hovered ? "shown on hover" : "faded out"} at the trailing edge ${downloads ? "beside" : "without"} downloads`,
          () => column(windowId),
          (value) => {
            const sync = value?.chrome?.headerSync ?? null;
            return sync !== null && sync.headerHovered === hovered && sync.alpha === (hovered ? 1 : 0) &&
              sync.accessibilityElement === true && sync.accessibilityLabel === sync.tooltip &&
              (value.chrome.headerDownloads !== null) === downloads &&
              (!inSlot || Math.abs(sync.rect[0] - trailingSlot(value)) < 0.5) && sync.rect[2] === 34;
          }, 20000);
        return { ...value.chrome.headerSync, downloads: value.chrome.headerDownloads, width: value.frame[2] };
      };
      const syncMenu = (windowId, choice = null) => app.probe("driver.b", { action: "syncMenu", windowId, choice });
      const workspace = (method, ...parameters) => app.probe("sync.suite", { action: "workspace", method, parameters });
      const capture = async (name, windowId = "w1") => {
        if (!shots) return;
        mkdirSync(shots, { recursive: true });
        const image = await app.probe("view.capture", { windowId }, { timeout: 15000 });
        copyFileSync(join(app.data, image.artifact), join(shots, `${name}.png`));
      };
      const selectTile = async (windowId) => {
        const tile = await until(`the fixed pinned tile is visible in ${windowId}`, async () =>
          (await app.probe("sidebar.row", { windowId, id: "t3" })).frame, (frame) => frame?.width > 0, 20000);
        assert.equal((await app.probe("input.click", {
          windowId, x: tile.x + tile.width / 2, y: tile.y + tile.height / 2,
        })).delivered, true);
        await until(`the fixed pinned tile is selected in ${windowId}`, () => snapshot(app),
          (s) => s.windows.find((w) => w.id === windowId)?.selectedTabId === "t3", 20000);
      };

      await app.probe("sync.suite", { action: "workspace", method: "createProfile", parameters: [{ name: "Personal" }] });
      await workspace("updateProfile", "default", { name: "Work" });
      const one = await mark(false, 1, "full", "light");
      await press(app, "n", 45, ["command"], inPage);
      const two = await mark(true, 2, "full", "light");
      const second = two.windows.find((w) => w.id !== "w1");
      await workspace("newTab", second.id, { url: pages.url("linked-window") });
      await workspace("pinTabs", ["t2"], true, true);
      await workspace("pinTabs", ["t3"], true, false);
      await selectTile("w1");
      const resting = await reveal(false, "light");
      await capture("primary-sync-header-light-resting");
      const hovered = await reveal(true, "light");
      await capture("primary-sync-header-light-hovered-no-downloads");
      await reveal(false, "light");
      await workspace("updateSettings", { appearance: "dark" });
      await mark(true, 2, "full", "dark");
      await reveal(true, "dark");
      await capture("primary-sync-header-dark-hovered-no-downloads");
      await reveal(false, "dark");
      await capture("primary-sync-header-dark-resting");

      const primaryMenu = await syncMenu("w1");
      assert.deepEqual(primaryMenu.items.map(({ title, enabled }) => ({ title, enabled })),
        [{ title: tooltip, enabled: false }], "the primary's menu is only its sync line");
      await workspace("newTab", "w1", { url: pages.url("download.txt") });
      await until("the download finishes", () => snapshot(app), (s) => s.downloads?.finished > 0, 15000);
      const downloadsPanel = (s) => browserWindow(s)?.overlays?.find((o) => o.kind === "downloads");
      if (downloadsPanel(await snapshot(app))) {
        await press(app, "\u001b", 53, [], inPage);
        await until("Escape closes the panel opened by the download", () => snapshot(app), (s) => !downloadsPanel(s));
      }
      await selectTile("w1");
      const nameEnd = (value) => value.chrome.indicator[0] + value.chrome.indicator[2];
      const syncInk = (value) => value.chrome.headerSync.rect[0] + 7.5;
      const textClear = (value) => value?.chrome?.indicator && value.chrome.indicatorShowsName === true &&
        nameEnd(value) - 9 <= syncInk(value) - 4 + 0.5;
      await reveal(false, "dark", "w1", true);
      const workResting = (await column("w1")).chrome;
      const withDownloads = await reveal(true, "dark", "w1", true);
      const workHovered = (await until("Work at 190 pt cuts to stay 4 pt from the shown arrows and keeps its name",
        () => column("w1"), textClear, 20000)).chrome;
      await capture("primary-sync-header-dark-hovered-with-downloads");
      await reveal(false, "dark", "w1", true);
      await workspace("updateSettings", { appearance: "light" });
      await reveal(true, "light", "w1", true);
      await capture("primary-sync-header-light-hovered-with-downloads");
      await reveal(false, "light", "w1", true);
      await workspace("updateProfile", "default", { name: "Personal Projects and Long Research Notes" });
      const longResting = await until("a long profile name runs to the downloads button at rest", () => column("w1"),
        (value) => value?.chrome?.headerSync && value.chrome.headerDownloads && value.chrome.indicator &&
          Math.abs(nameEnd(value) + 2 - value.chrome.headerDownloads[0]) < 0.5, 20000);
      await reveal(true, "light", "w1", true);
      const longHovered = await until("a long profile name cuts 4 pt before the shown sync arrows and keeps its name", () => column("w1"),
        (value) => textClear(value) && nameEnd(value) - 9 > syncInk(value) - 4 - 1.5, 20000);
      await capture("primary-sync-header-light-hovered-long-name");
      await reveal(false, "light", "w1", true);
      await until("the long profile name gets its full width back", () => column("w1"),
        (value) => value?.chrome?.indicator && Math.abs(nameEnd(value) - nameEnd(longResting)) < 0.5, 20000);
      await workspace("setWindowSidebar", "w1", { sidebarWidth: 170 });
      const narrowResting = await until("a long name in a 170 pt sidebar shows the profile icon at rest", () => column("w1"),
        (value) => value?.frame?.[2] === 170 && value.chrome.indicator && value.chrome.indicatorShowsName === false, 20000);
      await reveal(true, "light", "w1", true, false);
      const narrowHovered = (await column("w1")).chrome;
      assert.deepEqual(narrowHovered.indicator, narrowResting.chrome.indicator, "the narrow icon form keeps its frame on hover");
      assert.equal(narrowHovered.indicatorShowsName, false, "the narrow icon form stays the icon on hover");
      const iconEnd = narrowHovered.indicator[0] + (narrowHovered.indicator[2] - 16 + 4 - 9) / 2 + 16;
      assert.ok(narrowHovered.headerSync.rect[0] + 7.5 >= iconEnd + 4 - 0.5,
        `the arrows keep 4 pt from the profile icon: ${q(narrowHovered.headerSync.rect)} after ${iconEnd}`);
      await capture("primary-sync-header-light-hovered-narrow-icon");
      await reveal(false, "light", "w1", true, false);
      await workspace("updateProfile", "default", { name: "Work" });
      await workspace("setWindowSidebar", "w1", { sidebarWidth: 240 });
      await until("the sidebar is 240 pt", () => column("w1"), (value) => value?.frame?.[2] === 240, 20000);
      await reveal(false, "light", "w1", true);
      const roomyResting = (await column("w1")).chrome;
      await reveal(true, "light", "w1", true);
      const roomyHovered = (await column("w1")).chrome;
      assert.deepEqual(roomyHovered.indicator, roomyResting.indicator, "Work in a 240 pt header keeps its width on hover");
      await capture("primary-sync-header-light-hovered-roomy");
      await reveal(false, "light", "w1", true);
      await workspace("setWindowSidebar", "w1", { sidebarWidth: 190 });
      await until("the sidebar is back at 190 pt", () => column("w1"), (value) => value?.frame?.[2] === 190, 20000);
      await workspace("updateSettings", { appearance: "dark" });
      const linked = await linkedMark(second.id, true);
      const linkedName = linked.tooltip.match(/“(.+)”/)[1];
      const linkedMenu = await syncMenu(second.id);
      assert.deepEqual(linkedMenu.items.map((row) => row.separator ? "-" : [row.title, row.enabled]),
        [[linkedName, false], "-", ["Rename…", true], ["Don’t Sync This Window", true], ["Move into Primary", true]],
        "the linked window's menu reuses the Window menu commands");
      const linkedDownloads = (await column(second.id)).chrome.headerDownloads !== null;
      await reveal(true, "dark", second.id, linkedDownloads);
      await capture("linked-sync-header-dark-hovered", second.id);
      await reveal(false, "dark", second.id, linkedDownloads);
      await workspace("updateSettings", { appearance: "light" });
      await reveal(true, "light", second.id, linkedDownloads);
      await capture("linked-sync-header-light-hovered", second.id);
      await reveal(false, "light", second.id, linkedDownloads);

      await workspace("updateSettings", { sidebarIconsOnly: true });
      const rail = await mark(false, 2, "rail", "light");
      await linkedMark(second.id, false);
      await workspace("updateSettings", { sidebarIconsOnly: false });
      await mark(true, 2, "full", "light");
      const unsynced = await syncMenu(second.id, "dontSyncWindow");
      assert.equal(unsynced.accepted, true, "Don’t Sync This Window ran from the menu");
      await linkedMark(second.id, false);
      await workspace("pinTabs", ["t2", "t3"], false);
      await workspace("closeWindow", second.id);
      const closed = await mark(false, 1, "full", "light");
      await press(app, "n", 45, ["command"], inPage);
      await mark(true, 2, "full", "light");
      const stopped = await app.probe("sync.suite", { action: "stop", deleteData: false }, { timeout: 30000 });
      assert.equal(stopped.ok, true, "sync stopped while both windows stayed open");
      const syncOff = await mark(false, 2, "full", "light");
      return { one, two, resting, hovered, withDownloads, linkedDownloads,
        work: { resting: workResting.indicator, hovered: workHovered.indicator },
        longName: { resting: longResting.chrome.indicator, hovered: longHovered.chrome.indicator, sync: longHovered.chrome.headerSync.rect },
        narrow: { resting: narrowResting.chrome.indicator, hovered: narrowHovered.indicator, sync: narrowHovered.headerSync.rect },
        roomy: { resting: roomyResting.indicator, hovered: roomyHovered.indicator },
        primaryMenu: primaryMenu.items, linkedMenu: linkedMenu.items, rail, closed, syncOff };
    });
  } finally {
    if (app) await stop(app);
    pages.close();
  }
}

async function runNativeSync() {
  const pages = await listenPages();
  const fakeMetro = await listenMetro();
  const metro = { port: Number(process.env.METRO_PORT ?? 8081) };
  const folder = join(scratch, "native-sync-folder");
  mkdirSync(folder);
  const env = { SOLARA_SYNC_DEFAULT_FOLDER: folder, SOLARA_SYNC_REDESIGN: "0", SOLARA_TEST_REAUTH: "granted" };
  const drive = (app, action, args = {}) => app.probe("sync.drive", { action, ...args }, { timeout: 60000 });
  const synced = (app, what) => until(`${what} finishes a Swift cycle`, () => drive(app, "state"),
    (s) => s.enabled === true && s.status === "updated" && s.lastSyncedAt > 0, 120000);
  const renameReaches = async (from, to, label) => {
    const name = `${label} ${Date.now()}`;
    await drive(from, "rename", { name });
    await until(`${label}'s rename arrives`, () => drive(to, "state"), (s) => s.profileName === name, 120000);
    return name;
  };
  const apps = [];
  let words;
  try {
    const [a, firstB] = await Promise.all(["sync-a", "sync-b"].map((name) => start(name, { off: true, metro: fakeMetro, pages, env })));
    let b = firstB;
    apps.push(a, b);
    await check("sync-off-off-edit-reaches-the-other-mac", async () => {
      for (const app of [a, b]) {
        assert.equal((await storeOpened(app)).reactNativeStarted, false);
        await until("the launch selects Swift sync", () => app.probe("sync.status"), (s) => s.engine === "swift", 60000);
      }
      const enabled = await a.probe("sync.enable", {}, { timeout: 60000 });
      assert.equal(enabled.enabled, true, `A turns sync on: ${q(enabled.failure)}`);
      await synced(a, "A");
      ({ words } = await drive(a, "words"));
      assert.ok(Array.isArray(words) && words.length === 24, "A shows its recovery phrase");
      const joined = await drive(b, "recover", { phrase: words.join(" ") });
      assert.equal(joined.ok, true, `B joins with A's phrase: ${q(joined.error)}`);
      await synced(b, "B");
      const fromA = await renameReaches(a, b, "Native A");
      const fromB = await renameReaches(b, a, "Native B");
      assert.equal((await drive(a, "state")).devices, 2, "A lists both Macs");
      assert.equal(fakeMetro.connections(), 0, "React Native never started");
      return { fromA, fromB };
    });
    const relaunchB = async (extra = {}) => {
      apps.splice(apps.indexOf(b), 1);
      b = await start("sync-b", { off: true, metro: fakeMetro, pages, env: { ...env, ...extra }, fresh: false });
      apps.push(b);
      assert.equal((await storeOpened(b)).reactNativeStarted, false);
      return b;
    };
    const bFiles = () => {
      const doc = JSON.parse(readFileSync(join(b.data, "sync.json"), "utf8"));
      const namespace = doc.v === 2 || doc.v === 4 ? `sync-pairing-${doc.joinTransaction}-` : "";
      return { device: doc.deviceId, namespace, path: (name) => join(b.data, namespace + name) };
    };
    const repaired = async (label) => {
      const status = await until(`${label}: B repairs its local state in Swift`, () => b.probe("sync.status"),
        (s) => s.engine === "swift" && s.swiftRepair === "repaired", 120000);
      await synced(b, "the repaired B");
      const fromA = await renameReaches(a, b, `${label} A`);
      const fromB = await renameReaches(b, a, `${label} B`);
      assert.equal(b.output().split("sync needs React Native this launch").length - 1, 0, "B never asks for React Native");
      return { status, fromA, fromB };
    };
    const damagedLeg = (label, damage, after) => check(`sync-off-${label}-is-repaired-in-swift`, async () => {
      assert.ok(words, "B joined A in the off/off check");
      await stop(b);
      const files = bFiles();
      const left = damage(files);
      await relaunchB();
      const result = await repaired(label);
      after?.(files, left);
      return result;
    });
    await damagedLeg("misnamed-batch", () => misnamedFixtureBatch(b.data, 99),
      (_, path) => assert.equal(existsSync(path), false, "the authenticated misnamed batch was removed"));
    await damagedLeg("delta-gap", () => futureFixtureDelta(b.data));
    await damagedLeg("missing-state", (files) => {
      const before = readFileSync(files.path("sync-state.nns"));
      rmSync(files.path("sync-state.nns"));
      return before;
    }, (files, before) => {
      assert.ok(!before.equals(readFileSync(files.path("sync-state.nns"))), "a new checkpoint was written");
    });
    await check("sync-off-repair-killed-midway-resumes", async () => {
      assert.ok(words, "B joined A in the off/off check");
      await stop(b);
      const damaged = [98, 99].map((seq) => misnamedFixtureBatch(b.data, seq));
      writeFileSync(join(b.data, "sync-test-arm"), "");
      const reached = join(b.data, "sync-test-reached");
      rmSync(reached, { force: true });
      await relaunchB({ SOLARA_SYNC_TEST_BOUNDARY: "repairRemoved" });
      await until("B stops after its first repair removal", async () => existsSync(reached), (hit) => hit, 120000);
      assert.equal(damaged.filter(existsSync).length, 1, "the kill lands between the two batch removals");
      b.kill("SIGKILL");
      await until("the killed B exits", async () => b.alive, (alive) => !alive, 20000);
      running.delete(b);
      rmSync(reached, { force: true });
      await relaunchB();
      const result = await repaired("killed-midway");
      assert.equal(damaged.filter(existsSync).length, 0, "the resumed repair removed the rest");
      return result;
    });
    const c = await start("sync-c", { off: false, metro, pages, env });
    apps.push(c);
    await c.ready();
    await check("sync-off-on-edit-reaches-the-other-mac", async () => {
      assert.ok(words, "A's phrase from the off/off check");
      const joined = await drive(c, "recover", { phrase: words.join(" ") });
      assert.equal(joined.ok, true, `C joins with A's phrase: ${q(joined.error)}`);
      await synced(c, "C");
      await until("A and C agree on the profile name after the join", async () => [(await drive(a, "state")).profileName, (await drive(c, "state")).profileName],
        ([fromA, fromC]) => fromA === fromC, 120000);
      return { fromA: await renameReaches(a, c, "Off to on"), fromC: await renameReaches(c, a, "On to off") };
    });
    await check("sync-on-runs-while-js-is-blocked", async () => {
      if (!(await drive(c, "state")).enabled) {
        const enabled = await c.probe("sync.enable", {}, { timeout: 60000 });
        assert.equal(enabled.enabled, true, `C turns sync on by itself: ${q(enabled.failure)}`);
      }
      await synced(c, "C");
      const before = (await drive(c, "state")).lastSyncedAt;
      const blocked = c.eval("const end = Date.now() + 25000; while (Date.now() < end) {} return true;", { timeout: 60000 }).catch(() => false);
      const during = await until("a Swift cycle completes while JS is blocked", () => drive(c, "state"), (s) => s.lastSyncedAt > before, 22000);
      assert.equal(await blocked, true, "the JS thread was blocked for the whole wait");
      return { before, during: during.lastSyncedAt };
    });
    await check("sync-on-recovers-after-a-cancelled-quit", async () => {
      const cancelled = await c.eval("return globalThis.expo.modules.SolaraApp.devWindowLifecycle('cancelQuit', false)", { timeout: 30000 });
      assert.ok(!cancelled?.error, `the quit was admitted and cancelled: ${q(cancelled?.error)}`);
      const refreshed = await until("Settings can refresh sync after the cancel", () => c.eval("return acSync.native.refreshNativeInstallation()", { timeout: 30000 }), (r) => r !== "busy", 10000);
      assert.notEqual(refreshed, "busy", "a cancelled quit leaves Settings refused");
      const before = (await drive(c, "state")).lastSyncedAt;
      const after = await until("a cycle runs after the cancelled quit", () => drive(c, "state"), (s) => s.lastSyncedAt > before, 40000);
      return { refreshed, before, after: after.lastSyncedAt };
    });
  } finally {
    for (const app of apps) await stop(app).catch((e) => rep.log(`couldn't quit ${app.data}: ${e.message}`));
    fakeMetro.close();
    pages.close();
  }
}

async function runSettingsActions() {
  const metro = { port: Number(process.env.METRO_PORT ?? 8081) };
  const pages = await listenPages();
  let control;
  let native;
  const userMarker = "settingsCSVUserFixture872";
  const passwordMarker = "settingsCSVPasswordFixture872";
  const fixture = { origin: "https://settings-fixture.example", user: `${userMarker},"é"`, password: `${passwordMarker}, "quoted"\r\nline` };
  const actionChecks = ["privacy", "autofill", "passwords", "sync", "memory"];
  const flags = { SOLARA_NATIVE_SYNC: "1", SOLARA_TEST_REAUTH: "granted" };
  const select = (app, file) => writeFileSync(join(app.data, "file-chooser.txt"), file + "\n");
  const run = async (app, mode) => {
    const folder = join(app.data, "sync-fixture");
    mkdirSync(folder);
    for (const action of actionChecks) {
      await check(`settings-${mode}-${action}`, async () => {
        if (action === "passwords") {
          writeFileSync(join(app.data, "passwords-output.csv"), "This fixture file should be replaced.\n", { mode: 0o600 });
          select(app, join(app.data, "passwords-input.csv"));
        }
        if (action === "sync") select(app, folder);
        const result = await app.probe("settings.actions", { action }, { timeout: 90000 });
        const failed = Object.keys(result).filter((key) => result[key] !== true);
        assert.ok(Object.keys(result).length && failed.length === 0, `failed checks: ${failed.join(", ")}`);
        return Object.keys(result);
      });
    }
  };
  try {
    control = await start("settings-control", { off: false, metro, pages, env: flags });
    await control.ready();
    const jsExport = join(control.data, "fixture-js.csv");
    const inputReady = await check("passwords-js-export", async () => {
      writeFileSync(jsExport, "This fixture file should be replaced.\n", { mode: 0o600 });
      select(control, jsExport);
      const ok = await control.eval(`
        const cef = globalThis.expo.modules.SolaraCEF;
        return cef.savePassword("", ${q(fixture.origin)}, ${q(fixture.user)}, ${q(fixture.password)}).then(saved => {
          if (saved?.error) return false;
          return cef.exportPasswords("").then(result => result.status === "succeeded")
            .finally(() => cef.deletePassword("", ${q(fixture.origin)}, ${q(fixture.user)}));
        });
      `, { timeout: 20000 });
      assert.equal(ok, true, "legacy JS API exported the fixture");
    });
    if (inputReady) copyFileSync(jsExport, join(control.data, "passwords-input.csv"));
    await run(control, "on");
    const fakeMetro = await listenMetro();
    try {
      await check("settings-off-retired-sync-switch", async () => {
        const folder = join(scratch, "retired-switch-sync");
        mkdirSync(folder);
        const app = await start("settings-retired-switch", {
          off: true, metro: fakeMetro, pages,
          env: { ...flags, SOLARA_NATIVE_SYNC: "0", SOLARA_SYNC_DEFAULT_FOLDER: folder },
        });
        try {
          assert.equal((await storeOpened(app)).reactNativeStarted, false);
          await until("the native driver starts", () => app.probe("sync.status"), (status) => status.engine === "swift");
          assert.equal((await enableSwiftFixture(app)).enabled, true);
          assert.equal(fakeMetro.connections(), 0);
        } finally {
          await stop(app);
        }
      });
      await check("settings-off-sync-swift-repair", async () => {
        const name = "settings-sync-repair";
        const folder = join(scratch, "repair-sync");
        mkdirSync(folder);
        const env = { ...flags, SOLARA_SYNC_REDESIGN: "0", SOLARA_SYNC_DEFAULT_FOLDER: folder };
        const seed = await start(name, { off: true, metro: fakeMetro, pages, env });
        const metadata = join(seed.data, "sync.json");
        try {
          await storeOpened(seed);
          await until("the Swift session is ready to create an installation", () => seed.probe("sync.status"),
            (status) => status.engine === "swift" && status.status === "off");
          const result = await enableSwiftFixture(seed);
          assert.equal(result.enabled, true, `the fixture creates a native sync installation (${result.failure})`);
        } finally {
          await stop(seed);
        }
        const before = JSON.parse(readFileSync(metadata, "utf8"));
        const damaged = misnamedFixtureBatch(seed.data, 99);
        const repair = await start(name, { off: true, metro: fakeMetro, pages, fresh: false, env });
        try {
          assert.equal((await storeOpened(repair)).reactNativeStarted, false);
          await until("Swift repairs the damaged state without React Native", () => repair.probe("sync.status"),
            (status) => status.engine === "swift" && status.swiftRepair === "repaired", 60000);
          assert.equal(repair.output().split("sync needs React Native this launch").length - 1, 0);
        } finally {
          await stop(repair);
        }
        const after = JSON.parse(readFileSync(metadata, "utf8"));
        assert.deepEqual([after.deviceId, after.folder, after.installation], [before.deviceId, before.folder, before.installation],
          "the repair keeps the installation");
        assert.equal(existsSync(damaged), false, "Swift discarded the authenticated misnamed batch");
        const folderBytes = () => listSyncFiles(folder).sort().map((path) => [path, readFileSync(path).toString("base64")]);
        const original = folderBytes();
        for (const [file, malformed] of [
          ["sync-state.nns", "bad authentication"],
          ["sync-journal.nns", "bad authentication"],
          ["sync-journal-b-006100700070-99.nns", "bad authentication"],
          ["sync-checkpoint.nns", "bad authentication"],
          ["sync-lifecycle.json", '{"kind":'],
          ["sync-pw-ledger.json", '{"v":1,"profiles":[]}'],
        ]) {
          const path = join(seed.data, file);
          const old = existsSync(path) ? readFileSync(path) : null;
          writeFileSync(path, malformed);
          for (let attempt = 0; attempt < 2; attempt++) {
            const refused = await start(name, { off: true, metro: fakeMetro, pages, fresh: false, env });
            try {
              await storeOpened(refused);
              await until(`native refusal for ${file}`, () => refused.probe("sync.status"),
                (status) => status.engine === "swift" && status.swiftRepair === "refused" && status.status === "unavailable", 60000);
            } finally {
              await stop(refused);
            }
            assert.equal(readFileSync(path, "utf8"), malformed);
            assert.equal(JSON.parse(readFileSync(metadata, "utf8")).deviceId, before.deviceId);
            assert.deepEqual(folderBytes(), original);
          }
          if (old) writeFileSync(path, old);
          else rmSync(path);
        }
        assert.equal(fakeMetro.connections(), 0);
      });
      native = await start("settings-native", { off: true, metro: fakeMetro, pages, env: flags });
      const state = await storeOpened(native);
      assert.equal(state.reactNativeStarted, false);
      await check("native-settings-and-history-render-bundled-site-icons", async () => {
        const icons = await native.probe("settings.ui", { action: "bundledSiteIcons" });
        assert.deepEqual(Object.keys(icons).sort(), ["drive", "github", "github-dark", "notion"]);
        for (const { settings, history } of Object.values(icons)) assert.equal(settings, history);
        assert.equal(new Set(Object.values(icons).map(({ settings }) => settings)).size, 4);
        assert.equal(fakeMetro.connections(), 0);
      });
      if (inputReady) copyFileSync(jsExport, join(native.data, "passwords-input.csv"));
      await run(native, "off");
      await check("passwords-csv-round-trip", async () => {
        const swiftExport = join(native.data, "passwords-output.csv");
        const controlExport = join(control.data, "passwords-output.csv");
        const original = readFileSync(jsExport);
        assert.ok(original.equals(readFileSync(swiftExport)), "Swift export matches the JS export byte for byte");
        assert.ok(original.equals(readFileSync(controlExport)), "React Native on produces the same bytes");
        const matched = await control.eval(`
          return globalThis.expo.modules.SolaraImportAdapter.importPasswordsCSV(${q(swiftExport)}).then(json => {
            const rows = JSON.parse(json);
            return rows.length === 1 && rows[0].url.startsWith(${q(fixture.origin)}) &&
              rows[0].username === ${q(fixture.user)} && rows[0].password === ${q(fixture.password)};
          });
        `, { timeout: 10000 });
        assert.equal(matched, true, "legacy JS API imported the Swift export");
        assert.equal(fakeMetro.connections(), 0, "native actions did not start React Native");
        for (const app of [control, native]) {
          const output = app.output();
          assert.ok(!output.includes(userMarker) && !output.includes(passwordMarker), "fixture credential contents are absent from the app log");
          const csvFiles = readdirSync(app.data).filter((name) => name.endsWith(".csv")).sort();
          const expected = ["passwords-input.csv", "passwords-output.csv"];
          if (app === control) expected.unshift("fixture-js.csv");
          assert.deepEqual(csvFiles, expected, "only the selected CSV and fixture input files remain");
        }
      });
    } finally {
      if (native) await stop(native).catch((e) => rep.log(`couldn't quit Settings native: ${e.message}`));
      fakeMetro.close();
    }
  } finally {
    if (control) await stop(control).catch((e) => rep.log(`couldn't quit Settings control: ${e.message}`));
    for (const app of [control, native].filter(Boolean)) {
      for (const leaf of ["fixture-js.csv", "passwords-input.csv", "passwords-output.csv"]) {
        rmSync(join(app.data, leaf), { force: true });
      }
    }
    pages.close();
  }
}

async function runNewTab() {
  const pages = await listenPages();
  const metro = await listenMetro();
  let app;
  try {
    app = await start("newtab", {
      off: true, metro, pages,
      fixture: session({
        windows: [{ id: "w1", activeTabIds: { default: "restored-newtab" } }],
        tabs: [{ id: "t1", url: pages.url("newtab-1"), title: "Fixture tab" }, { id: "restored-newtab" }],
        settings: { newTabOpens: "page", searchEngine: "custom", customSearchUrl: pages.url("results?q=%s"), searchSuggestions: false },
      }),
      files: {
        "onboarding.json": { version: 1, completedAt: 1, defaultBrowserTrialStartedAt: Date.now() - 8 * 86400000 },
        "release-notes.json": { version: 1, lastVersion: "1.0", pending: { version: "1.0", since: Date.now() } },
      },
    });
    const win = async () => browserWindow(await snapshot(app, { windowId: "w1" }));
    const hero = async () => (await win())?.newTab;
    const open = async () => {
      const previous = (await win())?.selectedTabId;
      await press(app, "t", 17, ["command"], inPage);
      return until("⌘T shows the native hero as first responder", async () => {
        const window = await win();
        return { tabId: window?.selectedTabId, firstResponder: window?.firstResponder, hero: window?.newTab };
      }, (view) => view.tabId !== previous && view.hero?.focused && /NSTextView|FieldEditor/.test(view.firstResponder ?? ""));
    };
    const type = async (text) => {
      for (const char of text) await press(app, char, 0, [], sendKey);
    };
    const click = ([x, y, width, height]) => app.probe("input.click", { windowId: "w1", x: x + width / 2, y: y + height / 2, asKey: true }, { timeout: 10000 });
    const restored = await check("restored-newtab-notices", async () => {
      assertNoReactNative(await storeOpened(app));
      await until("a New Tab restored at launch shows its notices", hero, (page) =>
        page?.tabId === "restored-newtab" && page.checkIn?.visible && page.personalize?.active && page.postcard?.active);
    });
    if (!restored) return;
    const ready = await check("newtab-hero", async () => {
      await press(app, "1", 18, ["command"], inPage);
      await until("the initial page loads", async () => pages.hits, (hits) => hits.includes("/newtab-1"));
      assert.equal((await win()).shell?.contract?.nativeLayout, layout === "native");
      const opened = await open();
      assert.notEqual(opened.tabId, "t1");
      assert.equal(opened.hero.markCount, 3, "all mark layers are loaded from the app bundle");
      return { tabId: opened.tabId, firstResponder: opened.firstResponder, frame: opened.hero.frame, markCount: opened.hero.markCount };
    });
    if (!ready) return;
    await check("newtab-notices", async () => {
      const shown = await until("check-in, Personalize and release postcard show on the new tab", hero,
        (page) => page?.checkIn?.visible && page.personalize?.active && page.postcard?.active);
      const postcard = shown.postcard.controls.find((control) => control.label.startsWith("What's new"));
      assert.ok(postcard?.frame?.[2] > 0, "the postcard has an open control");
      await click(postcard.frame);
      const article = await until("the release notes page opens", hero, (page) => page?.releaseNotes?.active);
      const close = article.releaseNotes.controls.find((control) => control.label === "Close release notes" && control.frame[2] < 100);
      assert.ok(close?.frame?.[2] > 0, "the release notes page has a close control");
      await click(close.frame);
      await until("closing the release notes returns focus to the hero", hero, (page) => page?.focused && !page.releaseNotes?.active);
      return { checkIn: shown.checkIn.visible, personalize: shown.personalize.active, version: article.releaseNotes.version };
    });
    await check("newtab-search", async () => {
      const tabId = (await hero()).tabId;
      const query = "fixture search";
      const searchPath = "/results?q=fixture%20search";
      await type(query);
      await until("the hero offers a search suggestion", hero,
        (page) => page?.typed === query && page.suggestions.some((row) => row.kind === "search" && row.url.endsWith(searchPath)));
      await press(app, "\r", 36, [], sendKey);
      await until("Return in the hero loads the search", async () => pages.hits, (hits) => hits.includes(searchPath));
      assert.equal((await win()).selectedTabId, tabId);
      return { tabId, query };
    });
    await check("newtab-tab-suggestion", async () => {
      await open();
      await type("newtab-1");
      const offered = await until("the hero offers the initial tab", hero,
        (page) => page?.suggestions.some((row) => row.tabId === "t1"));
      const index = offered.suggestions.findIndex((row) => row.tabId === "t1");
      for (let i = 0; i < index; i++) await press(app, "\uf701", 125, [], sendKey);
      await press(app, "\r", 36, [], sendKey);
      await until("choosing the suggestion activates the existing tab", win, (view) => view?.selectedTabId === "t1");
      return { tabId: "t1" };
    });
    await check("newtab-open-chip", async () => {
      await open();
      const { frame } = await hero();
      assert.deepEqual(await app.probe("newTab.armChip", { windowId: "w1", tabId: "t1" }), { armed: true });
      await click([frame.x + 13, frame.y + frame.height - 46, 130, 32]);
      await until("the Open a tab or file chip switches to the chosen tab", win, (view) => view?.selectedTabId === "t1");
      return { tabId: "t1" };
    });
    await check("newtab-uses-no-react-native", async () => {
      const counts = assertNoReactNative(await storeOpened(app));
      assert.equal(metro.connections(), 0);
      return counts;
    });
  } finally {
    if (app) await stop(app);
    metro.close();
    pages.close();
  }
}

async function runLaunch(mode) {
  const off = mode === "off";
  pageName = mode;
  const runsChecks = !off || legs.includes("off");
  const runsAudit = !off || legs.includes("audit");
  const metroPort = Number(process.env.METRO_PORT ?? 8081);
  const metro = off ? await listenMetro() : { port: metroPort, close() {} };
  const pages = await listenPages();
  const app = await start(mode, { off, metro, pages, tabs: 2 });
  let quitHow = null;
  try {
    if (omniboxOnly) {
      await storeOpened(app);
      await until("the active tab loads before opening the omnibox", async () => pages.hits, (hits) => hits.includes(`/${pageName}-1`), 30000);
      if (!off) {
        await until("React Native's reference address bar is mounted", () => snapshot(app),
          (s) => browserWindow(s)?.toolbarHosts?.some((bar) => bar.tabId === "t1"), 60000);
      }
      await auditOmnibox(app, pages);
      return;
    }
    if (off && runsChecks) {
      await check("react-native-off", async () => {
        const state = await storeOpened(app);
        assertNoReactNative(state);
        await until("the app logged that React Native is off", async () => app.output(), (t) => t.includes("[launch] React Native is off"), 10000);
        return { storeOpened: state.storeOpened, shown: state.shown };
      });
    }
    if (runsChecks) {
      if (!off) await storeOpened(app);
      await check("window-opens", async () => {
        const snap = await until("window w1 is visible", () => snapshot(app), (s) => browserWindow(s)?.visible === true);
        const w = browserWindow(snap);
        return { visible: w.visible, frame: w.frame, chromeWindowNumber: w.chromeWindowNumber, shell: w.shell !== null };
      });
      const setup = async (what, accept) => {
        const state = await until(`native launch set up ${what}`, () => app.probe("storeUnavailable.state", {}, { timeout: 5000 }), (s) => accept(s.nativeSetup ?? {}), 10000);
        return state.nativeSetup;
      };
      await check("native-setup-tab-pool", () => setup("the tab pool", (n) => n.tabPool === true));
      await check("native-setup-engine-events", () => setup("the engine event handlers", (n) => n.engineEvents === true && n.chromeUI === true && n.extensions === true));
      await check("native-setup-downloads", () => setup("the downloads handler", (n) => n.downloadsHandler === true));
      await check("native-setup-updater", () => setup("the updater", (n) => n.updaterStarts > 0));
      await check("native-setup-settings", () => setup("Settings' engine commands, selection tools and extension catalog", (n) => n.engineCommands === true && n.selectionTools === true && n.extensionCatalog === true));
      await check("native-setup-sidebar-drag", () => setup("the sidebar drag bridge", (n) => n.sidebarDrag === true));
      await check("native-setup-pairing", () => setup("pairing's bootstrap and store registration", (n) => n.pairing?.bootstrapped === true && n.pairing?.storeRegistered === true));
      await check("native-setup-hosted-kinds", async () => {
        const kinds = ["extensionSheet", "panePrompts", "favicon", "groupPanel", "downloadsSurface", "media.tabBadge", "media.cliPill"];
        const snap = await until("the hosted kinds are declared and registered", () => snapshot(app), (s) => kinds.every((k) => s.hostedKinds?.includes(k)), 10000);
        return { hostedKinds: snap.hostedKinds };
      });
      await check("tab-loads-a-page", async () => {
        const url = pages.url(`${pageName}-1`);
        await until("the page server saw the active tab's request", async () => pages.hits, (h) => h.includes(`/${pageName}-1`), off ? 20000 : 60000);
        const page = await app.page(`/${pageName}-1`, { timeout: 15000 });
        try {
          const title = await until("the page finished loading", () => page.eval("document.readyState === 'complete' && document.title"), (t) => t === `${pageName}-1`, 15000);
          const snap = await until("the store hosts the tab live", () => snapshot(app), (s) => s.tabs?.find((t) => t.id === "t1")?.live);
          return { title, url, live: snap.tabs.find((t) => t.id === "t1").live };
        } finally {
          page.close();
        }
      });
      await check("settings-opens", async () => {
        const pressed = await press(app, ",", 43);
        const snap = await until(`the Settings window is visible after ⌘, (handled by ${pressed.handledBy})`, () => snapshot(app), (s) => s.windows?.find((w) => w.id === "settings")?.visible === true, 10000);
        return { handledBy: pressed.handledBy, settings: Object.keys(snap.windows.find((w) => w.id === "settings").settings ?? {}).slice(0, 8) };
      });
    }
    if (runsAudit) {
      await audit(app, pages);
      await check("audit-toast", async () => {
        const safe = await start(`${mode}-safe-mode`, { off, metro, pages, tabs: 1, env: { SOLARA_TEST_FAILED_LAUNCHES: "1" } });
        try {
          await storeOpened(safe);
          const snap = await until("a launch after two failed ones shows the safe-mode toast", () => snapshot(safe), safeModeToast);
          const toast = safeModeToast(snap);
          const win = safeModeWindow(snap);
          assert.ok(toast.frame.width > 0 && toast.frame.x >= 0 && toast.frame.x + toast.frame.width <= win.frame.width && toast.frame.y >= 0 &&
            toast.frame.y + toast.frame.height <= win.frame.height, `the toast sits in the window: ${q(toast.frame)} in ${q(win.frame)}`);
          return { frame: toast.frame, title: toast.title };
        } finally {
          await stop(safe).catch(() => {});
        }
      });
      await check("audit-onboarding", async () => {
        const fresh = await start(`${mode}-onboarding`, { off, metro, pages, onboarded: false, tabs: 0, env: { SOLARA_ONBOARDING: "1" } });
        try {
          await storeOpened(fresh);
          const snap = await until("a first launch shows onboarding", () => snapshot(fresh), (s) => s.onboarding?.state?.active === true || s.hostedKinds?.includes("onboarding") && s.windows?.some((x) => x.kind === "onboarding"));
          return { onboarding: snap.onboarding };
        } finally {
          await stop(fresh).catch(() => {});
        }
      });
    }
    if (off && runsChecks) {
      await check("react-native-off-window-and-tab-commands", async () => {
        const before = await snapshot(app);
        const first = browserWindow(before);
        await press(app, "t", 17, ["command"], inPage);
        await until("a new tab in the original window", () => snapshot(app),
          (s) => browserWindow(s)?.tabIds?.length > first.tabIds.length);
        await press(app, "n", 45, ["command"], inPage);
        await until("a second browser window", () => snapshot(app),
          (s) => s.windows?.some((w) => w.id !== "w1" && w.kind === "browser" && !w.incognito && w.visible));
        await press(app, "N", 45, ["command", "shift"], inPage);
        await until("a private window", () => snapshot(app),
          (s) => s.windows?.some((w) => w.incognito && w.visible && w.tabIds?.length > 0));
        return assertNoReactNative(await storeOpened(app));
      });
    }
    if (off && runsChecks) {
      await check("no-metro-request", async () => {
        const metroPorts = new Set([8081, metro.port, Number(process.env.METRO_PORT)]);
        const peers = tcpPeers(app.pid).filter((line) => {
          const remote = line.match(/->\S+:(\d+)/);
          return remote && metroPorts.has(Number(remote[1]));
        });
        assert.deepEqual(peers, [], "no socket to Metro or the bundle listener");
        assert.equal(metro.connections(), 0, `nothing asked the bundle listener for anything: ${q(metro.requests())}`);
        return { connections: 0 };
      });
      await check("quit-within-15s", async () => {
        const pid = app.pid;
        const launchedAt = app.launchedAt;
        const t0 = Date.now();
        quitHow = await stop(app);
        assert.equal(quitHow.how, "quit", `Quit ended the process (not SIGTERM/SIGKILL): ${q(quitHow)}`);
        assert.ok(Date.now() - t0 <= 15000, `within 15 s: ${Date.now() - t0} ms`);
        assert.doesNotMatch(app.output(), /Teardown watchdog expired/, "no teardown watchdog");
        assert.deepEqual(crashReportsForInstance(app.data, pid, launchedAt), [], "no crash report");
        assertQuitCounts(app);
        assert.equal(metro.connections(), 0, "no requests through quit");
        return { ...noReactNative, ms: Date.now() - t0 };
      });
    }
  } finally {
    if (!quitHow) await stop(app).catch((e) => rep.log(`couldn't quit: ${e.message}`));
    metro.close();
    pages.close();
  }
}

async function auditOmnibox(app, pages) {
  const w = async () => browserWindow(await snapshot(app));
  await check("audit-omnibox", async () => {
    const address = pages.url("n5-navigation");
    const handled = await press(app, "l", 37, ["command"], { focus: "page" });
    assert.ok(["menu", "window"].includes(handled.handledBy), `⌘L reaches the command: ${q(handled)}`);
    const focusedPanel = async () => {
      const win = await w();
      return { panelOpen: win?.panelOpen, focused: win?.omnibox?.focused, frame: win?.omnibox?.frame,
        responder: win?.firstResponder, window: win };
    };
    const opened = (await until("⌘L shows a focused command panel", focusedPanel, (state) => state.panelOpen && state.focused, 8000)
      .catch(async (error) => {
        const trace = browserWindow(await snapshot(app, { windowId: "w1", shortcutTrace: true }))?.shortcuts;
        rep.log(`⌘L handled by ${handled.handledBy}, shortcut trace: ${q(trace)}`);
        throw error;
      })).window;
    const { frame } = opened.omnibox;
    assert.ok(frame && frame.width >= 350 && frame.height > 30, `visible command panel frame: ${q(frame)}`);
    assert.ok(frame.x >= 0 && frame.y >= 0 && frame.x + frame.width <= opened.contentFrame.width &&
      frame.y + frame.height <= opened.contentFrame.height, `panel is inside the content frame: ${q(frame)}`);
    if (!opened.shell && opened.toolbarHosts.length === 0 && !opened.sidebarAddressBar?.inWindow) {
      const { width, height } = opened.contentFrame;
      const cardWidth = width - 12;
      const preferred = cardWidth < 708 ? (cardWidth <= 636 ? cardWidth - 20 : 616) : cardWidth < 1700 ? 652 : 774;
      const panelWidth = Math.min(preferred, cardWidth - 28);
      assert.deepEqual({ x: frame.x, y: frame.y, width: frame.width },
        { x: (width - panelWidth) / 2, y: 6 + Math.round((height - 12) * 0.22), width: panelWidth },
        "a window without address chrome centres the panel over its content");
    }
    assert.notEqual(opened.firstResponder, "NSWindow");
    let capture;
    if (process.env.SOLARA_OMNIBOX_TIMING === "1") {
      const image = await app.probe("view.capture", { windowId: "w1" }, { timeout: 10000 });
      capture = join(app.data, image.artifact);
    }
    await press(app, "\u001b", 53, [], sendKey);
    const closed = await until("Escape closes the panel and returns page focus", w,
      (win) => win?.panelOpen === false && !win.omnibox?.frame && /RenderWidget|WebView/.test(win.firstResponder ?? ""), 8000);
    await press(app, "l", 37, ["command"], { focus: "page" });
    await until("⌘L can reopen the command panel", w, (win) => win?.panelOpen && win.omnibox?.focused);
    const keyCodes = { h: 4, t: 17, p: 35, ":": 41, "/": 44, ".": 47, "0": 29, "1": 18, "2": 19, "3": 20, "4": 21, "5": 23,
      "6": 22, "7": 26, "8": 28, "9": 25, n: 45, "-": 27, a: 0, v: 9, i: 34, g: 5, o: 31 };
    for (const key of address) await press(app, key, keyCodes[key], [], sendKey);
    const typed = await until("typing the URL shows a matching suggestion", w,
      (win) => win?.omnibox?.typed === address && win.omnibox.rows.some((row) => row.url === address));
    await press(app, "\r", 36, [], sendKey);
    await until("Return navigates to the typed URL", async () => pages.hits, (hits) => hits.includes("/n5-navigation"));
    await until("navigation closes the panel", w, (win) => win?.panelOpen === false);
    const animation = capture ? app.output().split("\n").filter((line) => line.includes("[omnibox-animation]")) : undefined;
    return { handledBy: handled.handledBy, frame, restoredFocus: closed.firstResponder, rows: typed.omnibox.rows, capture, animation };
  });
}

async function runLayout() {
  const metro = await listenMetro();
  const pages = await listenPages();
  const open = (name, fixture) => start(name, { off: true, metro, pages, fixture, env: {
    SOLARA_NATIVE_WINDOW_LAYOUT: "0", SOLARA_NATIVE_SHELL: "0", SOLARA_SHELL_PANES: "0", SOLARA_NATIVE_PAGES_POOL: "0",
    SOLARA_SHELL_MAIN_TOP: "0", SOLARA_NATIVE_TOP_STRIP: "0", SOLARA_NATIVE_BOOKMARKS_BAR: "0", SOLARA_TAB_POOL: "0",
  } });
  const read = async (app, options = {}) => browserWindow(await snapshot(app, options));
  const row = (app, id, windowId = "w1") => until(`visible sidebar row ${id}`, async () =>
    (await app.probe("sidebar.row", { windowId, id })).frame, (frame) => frame?.width > 0 && frame.height > 0, 8000);
  const clickRow = (app, frame, windowId = "w1") => app.probe("input.click", {
    windowId, x: frame.x + Math.min(frame.width / 2, 60), y: frame.y + frame.height / 2,
  });
  const pageIn = (app, rect) => until("Chromium receives hits inside the card",
    () => read(app, { hitPoint: [rect[0] + rect[2] / 2, rect[1] + rect[3] / 2] }),
    (win) => /RenderWidgetHostViewCocoa|WebContentsViewCocoa/.test(win?.hitView ?? ""), 8000);
  let app;
  try {
    const pageURL = (id) => pages.url(id).replace("127.0.0.1", "localhost");
    app = await open("layout-single", session({ tabs: ["t1", "t2"].map((id) => ({ id, url: pageURL(id) })) }));
    const launchState = await storeOpened(app);
    await check("layout-selected", async () => {
      const win = await read(app);
      assert.equal(launchState.reactNativeStarted, false);
      assert.equal(win?.shell?.contract?.nativeLayout, layout === "native");
      assert.ok(!win.shell.contract.slots.some(([slot]) => slot === "react"), "the shell mounted without a React root");
    });
    await check("layout-sidebar", async () => {
      await row(app, "t1");
      const frame = await row(app, "t2");
      assert.equal((await clickRow(app, frame)).delivered, true);
      await until("click selects t2", () => read(app), (win) => win?.selectedTabId === "t2", 8000);
    });
    await check("layout-page-in-card", async () => {
      const win = await until("the window has a card", () => read(app), (win) => win?.shell?.card?.[2] > 0, 8000);
      const shown = await pageIn(app, win.shell.card);
      assert.ok(shown.toolbarHosts.length > 0 || shown.sidebarAddressBar, "navigation chrome is mounted");
      return { card: win.shell.card, hit: shown.hitView };
    });
    await check("layout-pane-prompt", async () => {
      const { selectedTabId: id } = await read(app);
      const page = await app.page(pageURL(id), { timeout: 10000 });
      try {
        await until("the permission fixture is loaded", () => page.eval("document.readyState === 'complete' && document.title"),
          (title) => title === id, 8000);
        await page.eval("navigator.geolocation.getCurrentPosition(() => {}, (error) => { window.rnOffPermissionError = error.message; }); true",
          { userGesture: true });
        const prompt = (win) => win?.paneOverlays?.tabs?.[id]?.permission;
        const card = await until("the permission card is shown", async () => ({
          prompt: prompt(await read(app)),
          error: await page.eval("window.rnOffPermissionError ?? null"),
        }), ({ prompt }) => prompt?.hidden === false && prompt?.controls?.["Don't Allow"], 8000);
        return { frame: card.prompt.frame };
      } finally {
        page.close();
      }
    });
    await stop(app);
    app = await open("layout-split", session({
      tabs: ["t1", "t2"].map((id) => ({ id, url: pages.url(`split-${id}`) })),
      splits: [{ id: "split", windowId: "w1", tabIds: ["t1", "t2"], orientation: "horizontal", sizes: [0.5, 0.5] }],
    }));
    await check("layout-split", async () => {
      const leaves = (win) => win?.split?.leaves;
      const win = await until("both split pane slots are shown", () => read(app),
        (win) => ["t1", "t2"].every((id) => leaves(win)?.[id]?.window?.[2] > 0 && leaves(win)[id].hidden === false), 8000);
      for (const id of ["t1", "t2"]) await pageIn(app, leaves(win)[id].window);
      return leaves(win);
    });
    await stop(app);
    const shared = { url: pages.url("shared"), pinned: true, pinnedAsRow: true, pinKey: "holder" };
    app = await open("layout-frozen", session({
      windows: [{ id: "w1" }, { id: "w2", activeTabIds: { default: "other" } }],
      tabs: [{ ...shared, id: "holder", windowId: "w1" }, { ...shared, id: "copy", windowId: "w2", unloaded: true },
        { id: "other", windowId: "w2", url: pages.url("other") }],
      settings: { shareTabsAcrossWindows: true },
    }));
    await check("layout-frozen-page", async () => {
      const page = await app.page(pages.url("shared"), { timeout: 10000 });
      try {
        await until("the shared page has painted", () => page.eval("document.readyState === 'complete' && document.title"),
          (title) => title === "shared", 8000);
      } finally {
        page.close();
      }
      const copyRow = await row(app, "copy", "w2");
      assert.equal((await clickRow(app, copyRow, "w2")).delivered, true);
      await until("the live page moved to w2", () => snapshot(app),
        (state) => state.tabs?.some((tab) => tab.id === "holder" && tab.windowId === "w2"), 12000);
      const cover = await until("the shared tab has a native frozen cover",
        async () => (await read(app))?.paneOverlays?.tabs?.copy?.frozenPage,
        (view) => view?.copyId === "copy" && view.frame[2] > 0 && view.frame[3] > 0, 8000);
      const [x, y, width, height] = cover.frame;
      const hit = await read(app, { hitPoint: [x + width / 2, y + height / 2] });
      assert.match(hit?.hitView ?? "", /FrozenPageView/);
      return { frame: cover.frame, hasImage: cover.hasImage };
    });
    assert.equal(metro.connections(), 0, "layout legs never contacted the bundle listener");
  } finally {
    if (app && running.has(app)) await stop(app);
    metro.close();
    pages.close();
  }
}

async function audit(app, pages) {
  auditing = true;
  await storeOpened(app);
  await until("window w1 is in the store", () => snapshot(app), (s) => browserWindow(s));
  const w = async () => browserWindow(await snapshot(app));
  await check("audit-main-menu", async () => {
    const snap = await until("the main menu has Settings… on ⌘,", () => snapshot(app, { windowId: "w1", shortcutTable: ["Settings"] }), (s) => browserWindow(s)?.shortcutTable?.some((i) => i.command === "openSettings"), 8000);
    return { items: browserWindow(snap).shortcutTable };
  });
  await check("audit-sidebar", async () => {
    const win = await until("the sidebar is drawn", w, (x) => x?.sidebarShell && x.sidebarOpen);
    return { sidebarShell: Object.keys(win.sidebarShell).slice(0, 6) };
  });
  await check("audit-page-hosted", async () => {
    const snap = await until("the active tab's page is hosted in the window", () => snapshot(app, { pages: true }), (s) => s.tabs?.find((t) => t.id === "t1")?.live && browserWindow(s)?.chromeWindowNumber);
    return { live: snap.tabs.find((t) => t.id === "t1").live };
  });
  await check("audit-tab-switch", async () => {
    const pressed = await press(app, "2", 19, ["command"], inPage);
    const win = await until("⌘2 selects the second tab", w, (x) => x?.selectedTabId === "t2");
    await until("the second tab's page loads", async () => pages.hits, (h) => h.includes(`/${pageName}-2`));
    return { handledBy: pressed.handledBy, selected: win.selectedTabId };
  });
  await check("audit-new-tab", async () => {
    const before = (await w()).tabIds.length;
    const pressed = await press(app, "t", 17, ["command"], inPage);
    const win = await until("⌘T adds a tab", w, (x) => x?.tabIds.length > before);
    const snap = await snapshot(app);
    return { handledBy: pressed.handledBy, tabs: win.tabIds.length, newTabAvailable: snap.newTabAvailable, hostedKinds: snap.hostedKinds };
  });
  const overlay = (window, kind) => window?.overlays?.find((item) => item.tabId === "t1" && item.kind === kind && item.visible);
  const openControls = (kind) => app.probe("pane.controls", { windowId: "w1", kind }, { timeout: 5000 });
  const clickOutside = async (area) => {
    const clicked = await app.probe("input.click", {
      windowId: "w1", x: area.x + area.width / 2, y: area.y + area.height / 2, asKey: true,
    }, { timeout: 5000 });
    assert.match(clicked.hit ?? "", /PopoverView/, `outside click reached ${q(clicked)}`);
  };
  await check("audit-zoom", async () => {
    await press(app, "1", 18, ["command"], inPage);
    await until("tab t1 is selected", w, (x) => x?.selectedTabId === "t1");
    const pressed = await press(app, "=", 24, ["command"], inPage);
    try {
      await openControls("zoom");
      const seen = await until("⌘= zooms the page and the zoom popover is visible", () => snapshot(app), (s) =>
        s.tabs?.find((t) => t.id === "t1")?.zoom > 1 && overlay(browserWindow(s), "zoom")?.opacity === 1);
      await clickOutside(overlay(browserWindow(seen), "zoom").area);
      await until("zoom popover closes", w, (win) => !overlay(win, "zoom"));
      return { handledBy: pressed.handledBy, overlay: overlay(browserWindow(seen), "zoom") };
    } finally {
      await press(app, "0", 29, ["command"], inPage);
    }
  });
  await check("audit-find", async () => {
    const pressed = await press(app, "f", 3, ["command"], inPage);
    try {
      const win = await until("⌘F shows the Find bar", w, (win) => overlay(win, "find")?.opacity === 1);
      await press(app, "\u001b", 53, [], { send: true });
      await until("Escape closes Find", w, (win) => !overlay(win, "find"));
      return { handledBy: pressed.handledBy, overlay: overlay(win, "find") };
    } finally {
      const state = await snapshot(app);
      if (state.tabs?.find((tab) => tab.id === "t1")?.find?.open) await press(app, "\u001b", 53, [], inPage);
    }
  });
  await check("audit-site-info", async () => {
    await openControls("siteControls");
    const win = await until("Site Controls shows loaded permissions", w, (win) => overlay(win, "siteControls")?.permissions.includes("camera"));
    await clickOutside(overlay(win, "siteControls").area);
    await until("Site Controls closes", w, (win) => !overlay(win, "siteControls"));
    return { overlay: overlay(win, "siteControls") };
  });
  await check("audit-selection-search", async () => {
    const page = await app.page(`/${pageName}-1`, { timeout: 10000 });
    try {
      await page.eval(`(() => {
        const word = document.querySelector("#ready");
        word.focus({ preventScroll: true });
        const opts = { bubbles: true, button: 0 };
        document.dispatchEvent(new MouseEvent("mousedown", opts));
        const range = document.createRange();
        range.selectNodeContents(word);
        getSelection().removeAllRanges();
        getSelection().addRange(range);
        document.dispatchEvent(new MouseEvent("mouseup", opts));
        return true;
      })()`);
      const win = await until("the selection search bar appears", w, (win) => overlay(win, "selection")?.opacity === 1);
      await page.eval("getSelection().removeAllRanges(); true");
      await until("clearing the selection closes its bar", w, (win) => !overlay(win, "selection"));
      return { overlay: overlay(win, "selection") };
    } finally {
      page.close();
    }
  });
  await check("audit-history", async () => {
    const pressed = await press(app, "y", 16, ["command"], inPage);
    const snap = await until("⌘Y opens the History page in a tab", () => snapshot(app), (s) => s.tabs?.some((t) => /:\/\/history\b/.test(t.url)));
    return { handledBy: pressed.handledBy, tab: snap.tabs.find((t) => /:\/\/history\b/.test(t.url)).url };
  });
  const downloadsPanel = (win) => win?.overlays?.find((o) => o.kind === "downloads");
  const inside = (inner, outer) => inner && outer && inner.width > 0 && inner.height > 0 && inner.x >= outer.x - 0.5 && inner.y >= outer.y - 0.5 &&
    inner.x + inner.width <= outer.x + outer.width + 0.5 && inner.y + inner.height <= outer.y + outer.height + 0.5;
  const centre = (frame) => ({ x: Math.round(frame.x + frame.width / 2), y: Math.round(frame.y + frame.height / 2) });
  const clickAt = (frame) => app.probe("input.click", { windowId: "w1", ...centre(frame) }, { timeout: 5000 });
  const selectFirst = async () => {
    const win = await w();
    if (win?.selectedTabId === "t1") return;
    const digit = win.tabIds.indexOf("t1") + 1;
    assert.ok(digit > 0 && digit < 9, `t1 is among the first eight tabs: ${q(win.tabIds)}`);
    await press(app, String(digit), [18, 19, 20, 21, 23, 22, 26, 28][digit - 1], ["command"], { send: true });
    await until("tab t1 is selected", w, (x) => x?.selectedTabId === "t1");
  };
  const onPage = async (path, fn) => {
    const page = await app.page(path, { timeout: 10000 });
    try {
      return await fn(page);
    } finally {
      page.close();
    }
  };
  const t1At = (path) => until(`t1 shows ${path}`, () => snapshot(app), (s) => s.tabs?.find((t) => t.id === "t1")?.url?.endsWith(path));
  await check("audit-downloads", async () => {
    await selectFirst();
    await onPage(`/${pageName}-1`, (page) => page.eval(`location.href = "/download.txt"; true`));
    await until("the download finishes", () => snapshot(app), (s) => s.downloads?.finished > 0, 15000);
    if (downloadsPanel(await w())) {
      await press(app, "\u001b", 53, [], inPage);
      await until("Escape closes the panel opened by the download", w, (x) => !downloadsPanel(x));
    }
    const pressed = await press(app, "l", 37, ["command", "option"], inPage);
    const win = await until("⌥⌘L opens Downloads with the finished download", w, (x) => downloadsPanel(x)?.list?.height > 0);
    const panel = downloadsPanel(win);
    assert.ok(inside(panel.frame, { x: 0, y: 0, width: win.frame.width, height: win.frame.height }), `the panel sits in the window: ${q(panel.frame)} in ${q(win.frame)}`);
    await press(app, "\u001b", 53, [], inPage);
    await until("Escape closes Downloads", w, (x) => !downloadsPanel(x));
    return { handledBy: pressed.handledBy, frame: panel.frame, list: panel.list };
  });
  await check("audit-history-menu", async () => {
    await selectFirst();
    await onPage(`/${pageName}-1`, (page) => page.eval(`location.href = "/${pageName}-back"; true`));
    await t1At(`/${pageName}-back`);
    await openControls("historyBack");
    const win = await until("the back history menu shows", w, (x) => overlay(x, "history")?.opacity === 1);
    const menu = overlay(win, "history");
    assert.equal(Math.round(menu.frame.width), 300, `the menu is 300 wide: ${q(menu.frame)}`);
    assert.ok(inside(menu.frame, menu.area), `the menu sits in its pane: ${q(menu.frame)} in ${q(menu.area)}`);
    const row = menu.controls.find((c) => c.id === `${pageName}-1`);
    assert.ok(row, `the menu lists ${pageName}-1: ${q(menu.controls.map((c) => c.id))}`);
    await clickAt(row.frame);
    await t1At(`/${pageName}-1`);
    await until("choosing a row closes the menu", w, (x) => !overlay(x, "history"));
    await openControls("historyForward");
    const again = await until("the forward history menu shows", w, (x) => overlay(x, "history")?.opacity === 1);
    await clickOutside(overlay(again, "history").area);
    await until("a click outside closes it", w, (x) => !overlay(x, "history"));
    return { frame: menu.frame, area: menu.area, rows: menu.controls.map((c) => c.id) };
  });
  await check("audit-status-bubble", async () => {
    await selectFirst();
    await t1At(`/${pageName}-1`);
    const seen = await onPage(`/${pageName}-1`, async (page) => {
      const [x, y] = await page.eval(`(() => { const r = document.querySelector("a").getBoundingClientRect(); return [r.x + r.width / 2, r.y + r.height / 2]; })()`);
      await page.send("Input.dispatchMouseEvent", { type: "mouseMoved", x, y });
      const win = await until("hovering a link shows the status bubble", w, (x) => overlay(x, "statusBubble")?.text?.endsWith("/linked"));
      await page.send("Input.dispatchMouseEvent", { type: "mouseMoved", x: 400, y: 400 });
      return overlay(win, "statusBubble");
    });
    assert.ok(inside(seen.frame, seen.area), `the bubble sits in its pane: ${q(seen.frame)} in ${q(seen.area)}`);
    assert.ok(seen.area.y + seen.area.height - (seen.frame.y + seen.frame.height) < 24 && seen.frame.x - seen.area.x < 24, `the bubble sits at the pane's bottom left: ${q(seen)}`);
    await until("leaving the link hides it", w, (x) => !overlay(x, "statusBubble"));
    return { frame: seen.frame, area: seen.area, text: seen.text };
  });
  await check("audit-sad-tab", async () => {
    await selectFirst();
    const served = () => pages.hits.filter((h) => h === `/${pageName}-1`).length;
    const before = served();
    await onPage(`/${pageName}-1`, (page) => page.send("Page.crash").catch(() => {}));
    const win = await until("a crashed tab shows the sad tab", w, (x) => overlay(x, "sadTab")?.mode === "crashed");
    const sad = overlay(win, "sadTab");
    assert.ok(inside(sad.frame, { x: 0, y: 0, width: win.frame.width, height: win.frame.height }), `the sad tab sits in the window: ${q(sad.frame)}`);
    const reload = sad.controls.find((c) => c.id === "Reload");
    assert.ok(reload, `the sad tab has Reload: ${q(sad.controls)}`);
    await clickAt(reload.frame);
    await until("Reload closes the sad tab", w, (x) => !overlay(x, "sadTab"));
    await until("and reloads the page", async () => served(), (n) => n > before);
    return { frame: sad.frame, controls: sad.controls.map((c) => c.id) };
  });
  await check("audit-cli-pill", async () => {
    await selectFirst();
    await openControls("cliIndicatorOn");
    let pill;
    try {
      const win = await until("a CLI connection shows the pill on the active page", w, (x) => overlay(x, "cliPill")?.progress >= 0.99);
      pill = overlay(win, "cliPill");
      assert.ok(inside(pill.frame, pill.area), `the pill sits in its pane: ${q(pill.frame)} in ${q(pill.area)}`);
    } finally {
      await openControls("cliIndicatorOff");
    }
    await until("the pill leaves once the CLI disconnects", w, (x) => !x?.overlays?.some((item) => item.kind === "cliPill"));
    return { frame: pill.frame, area: pill.area };
  });
  await check("audit-swipe", async () => {
    await selectFirst();
    await t1At(`/${pageName}-1`);
    await onPage(`/${pageName}-1`, async (page) => {
      const [x, y] = await page.eval(`(() => { const r = document.querySelector("a").getBoundingClientRect(); return [r.x + r.width / 2, r.y + r.height / 2]; })()`);
      for (const type of ["mousePressed", "mouseReleased"]) await page.send("Input.dispatchMouseEvent", { type, x, y, button: "left", clickCount: 1 });
    });
    await t1At("/linked");
    const steps = [{ phase: "began", dx: 0, atMs: 0 }, ...Array.from({ length: 8 }, (_, i) => ({ phase: "changed", dx: 20, atMs: 16 * (i + 1) })),
      { phase: "ended", dx: 0, atMs: 1200 }].map((step) => ({ dy: 0, ...step, timestampMs: step.atMs }));
    const win0 = await w();
    const swiping = app.probe("input.swipe", { windowId: "w1", x: Math.round(win0.frame.width / 2), y: Math.round(win0.frame.height / 2), steps, ignorePreference: true }, { timeout: 8000 });
    const shown = await until("a back swipe shows the capsule", w, (x) => overlay(x, "swipe")?.confirmed === true);
    const capsule = overlay(shown, "swipe");
    const result = await swiping;
    assert.ok(result.where?.target, `the swipe reached a native target: ${q(result.where)}`);
    assert.ok(inside(capsule.frame, capsule.area), `the capsule sits in its pane: ${q(capsule.frame)} in ${q(capsule.area)}`);
    await t1At(`/${pageName}-1`);
    await until("the capsule fades once the swipe ends", w, (x) => !overlay(x, "swipe"));
    return { frame: capsule.frame, area: capsule.area, target: result.where.target };
  });
  await auditOmnibox(app, pages);
  if (jsonFile) writeFileSync(jsonFile, JSON.stringify(outcomes, null, 2));
}

for (const app of [...running]) await stop(app).catch(() => {});
if (jsonFile) writeFileSync(jsonFile, JSON.stringify(outcomes, null, 2));
const xfails = outcomes.filter((o) => o.expectedFailure && !o.ok);
if (xfails.length) rep.say(`${xfails.length} expected failure(s) (${layout} layout): ${xfails.map((o) => o.name).join(", ")}`);
process.exit(rep.summary() ? 0 : 1);
