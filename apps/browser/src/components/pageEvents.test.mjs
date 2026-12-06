import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { test } from "node:test";
import vm from "node:vm";

const require = createRequire(import.meta.url);
const ts = require("typescript");

const read = (path) => readFileSync(new URL(path, import.meta.url), "utf8");
const source = read("./pageEvents.ts");
const webViewSource = read("../../../../packages/solaracore/src/WebView.tsx");
const pageStateSource = read("./layout/pageState.ts");
const answersSource = read("./layout/nativePaneOverlays.ts");
const holdSource = read("../lib/nativeEvents.ts");
const pooledSource = read("./pooledPages.ts");
const settle = () => new Promise((resolve) => setImmediate(resolve));
const navigation = (url = "https://a.test/", more = {}) => ({ url, title: url, isLoading: false, canGoBack: true, canGoForward: false, themeColor: null, ...more });


function harness({ owned = true, pooled = false, quitting = false, engine = "chromium" } = {}) {
  const calls = [];
  const page = { wasNewTab: true, backToNewTab: false, popups: [], status: "" };
  const state = { profiles: { p: {} }, peeks: {}, tabs: { t: { id: "t", url: "https://a.test/", title: "A", profileId: "p", windowId: "w", muted: true, navigation: { seq: 1, url: "https://a.test/" } }, other: { profileId: "p" } }, live: { t: { isLoading: false, canGoBack: true, discarded: false } }, windows: { w: { id: "w", profileId: "p", tabIds: ["t", "other"], activeTabIds: { p: "t" } } } };
  for (const name of ["updateTab", "updateLive", "navigated", "closeTab", "activate", "setFind", "faviconChanged"]) state[name] = (...args) => {
    calls.push({ name, args });
    if (name === "updateTab") replaceTab(args[1]);
    if (name === "updateLive") Object.assign(state.live.t, args[1]);
    if (name === "navigated") { Object.assign(state.tabs.t, args[1]); Object.assign(state.live.t, args[2]); }
  };
  const identity = { tabId: "t", sessionGeneration: "G", registrationGeneration: 1 };
  let authority = identity;
  let navigationEventSeq = 1;
  const current = (candidate, eventSeq) => candidate.tabId === authority.tabId && candidate.sessionGeneration === authority.sessionGeneration &&
    candidate.registrationGeneration === authority.registrationGeneration && (eventSeq === undefined || eventSeq === navigationEventSeq);
  const storeAPI = { isPageCurrent: current };
  const globals = {};
  const modules = {};
  const spy = (name) => (...args) => calls.push({ name, args });
  const noop = () => {};
  const sideEffects = new Proxy({}, { get: (_, name) => spy(String(name)) });
  const webviews = new Map([["t", { loadUrl: spy("jsLoad"), setMuted: spy("setMuted") }]]);
  const useBrowser = Object.assign((selector) => selector(state), { getState: () => state });
  useBrowser.subscribe = (listener) => subscribers.push(listener);
  const navigationHandlers = {};
  const pageState = {
    pageOf: () => page,
    patchPage: (_id, patch) => { calls.push({ name: "patchPage", args: [patch] }); Object.assign(page, patch); },
    usePage: (_id, selector) => selector(page),
    setBrowserId: spy("browserId"), setPopover: spy("popover"), usePages: { getState: () => ({ popover: {} }) },
  };

  const subscribers = [];
  const replaceTab = (patch) => {
    const previous = { ...state, tabs: { ...state.tabs } };
    state.tabs.t = { ...state.tabs.t, ...patch };
    for (const listener of subscribers) listener(state, previous);
  };
  const nativeAnswers = [];
  const route = (registration, method, args) => {
    if (["resolvePasswordPrompt", "answerPasswordOffer", "resolveAutofillPrompt", "answerAutofillOffer"].includes(method)) nativeAnswers.push({ registration, method, args });
    if (method === "answerPasswordOffer" || method === "answerAutofillOffer") return "rejected";
  };
  const mocks = {
    "@solara/core": { toAppUrl: (url) => url.replace(/^chrome:/, "solara:"), toEngineUrl: (url) => url },
    "expo-modules-core": { requireNativeViewManager: () => noop, requireOptionalNativeModule: () => ({ isPageCurrent: (tabId, sessionGeneration, registrationGeneration, eventSeq) => current({ tabId, sessionGeneration, registrationGeneration }, eventSeq) }) },
    react: { forwardRef: (fn) => fn, useState: (value) => [value, noop] },
    "react/jsx-runtime": { jsx: (type, props) => ({ type, props }) },
    "react-native": {},
    "@solara/store": storeAPI,
    "@solara/settings": { nativeWorkspaceCommand: () => false, nativeEngineBackAvailable: () => false, publishSettingsTopic: noop },
    "../settings/nativeSettings": { addNativeSettingsHandlers: (handlers) => Object.assign(navigationHandlers, handlers) },
    "../../lib/webviews": { webviews },
    "./pageState": pageState,
    "../layout/pageState": pageState,
    "./promptGuard": { usePromptInputGuard: () => (answer) => answer },
    "../store/nativeStore": { nativeOwnsWorkspace: () => owned },
    "../store/browser": { useBrowser },
    "../store/replicaMode": { replicaDetached: false },
    "../store/workspaceReads": { readWorkspaceTab: (id) => state.tabs[id] },
    "../store/model": { activeTabId: () => "t", engineProfile: (id) => id, isIncognitoProfile: () => false, navigationTo: (url) => ({ seq: 2, url }) },
    "../store/peek": { peekTabId: () => null },
    zustand: { create: () => (initializer) => {
      const store = require("zustand/vanilla").createStore(initializer);
      return Object.assign((selector) => selector(store.getState()), store);
    } },
    "../store/splits": { splitOf: () => undefined },
    "../lib/native": { isQuitting: () => quitting },
    "../lib/launchLook": { restoredThemeColor: (_id, _url, color) => color },
    "../lib/earlyNavigate": { takeStartedNavigation: () => false },
    "../lib/pageHandoff": { handoffLoaded: () => false },
    "../lib/webviews": { noteIssued: spy("noteIssued"), notePooledPage: spy("notePooledPage"), webviewRef: (id) => (handle) => {
      if (handle) webviews.set(id, handle);
      else webviews.delete(id);
    }, webviews },
    "./webviews": { webviews },
    "./layout/pageState": pageState,
    "../../store/browser": { useBrowser },
    "../../store/replicaMode": { replicaDetached: false },
    "../../store/workspaceReads": { readWorkspaceTab: (id) => state.tabs[id] },
    "../../store/workspaceCommands": { runWorkspaceCommand: (name, ...args) => state[name](...args) },
    "../../store/openers": { backClosesToOpener: () => undefined },
    "../../store/changes": { changedIds: (next, before) => next.t === before.t ? [] : ["t"] },
  };
  function load(name, contents) {
    if (modules[name]) return modules[name];
    const module = { exports: {} };
    modules[name] = module.exports;
    const code = ts.transpileModule(contents, { compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022, jsx: ts.JsxEmit.ReactJSX } }).outputText;
    new vm.Script(code, { filename: name }).runInNewContext({ exports: module.exports, module, require: (id) => mocks[id] ?? sideEffects, queueMicrotask, globalThis: globals, console });
    return module.exports;
  }
  const webView = load("WebView", webViewSource);
  mocks["@solara/solaracore"] = { ...webView, releaseProfile: spy("releaseProfile") };
  const events = load("pageEvents", source);
  const session = events.newPageSession("t", engine, null);
  const handlers = events.pageEventHandlers(session);
  if (owned) events.observePageIdentity(session, identity);
  const props = { transferKey: "t", acceptStoreReport: (report) => events.acceptPageReport(session, report), ...handlers };
  const report = { kind: "reserved", sessionGeneration: "G", registrationGeneration: 1 };
  const emit = (name, payload, disposition = owned ? report : { kind: "fallback" }) => webView.deliverWebViewEvent(props, name, {
    ...payload, storeReport: name === "onNavigationChange" ? { eventSeq: navigationEventSeq, ...disposition } : disposition,
  });
  const nativeEvents = load("nativeEvents", holdSource);
  const held = [];
  const hold = nativeEvents.createHold({ batch: (run) => run(), schedule: (run) => held.push(run), report: (error) => { throw error; } });
  mocks["./pageEvents"] = mocks["../pageEvents"] = events;
  mocks["../lib/nativeEvents"] = nativeEvents;
  globals.__acHoldReport = hold.hold;
  const startPool = (livePages) => {
    const listeners = new Map();
    const pool = {
      addListener: (name, callback) => { listeners.set(name, callback); return { remove: () => listeners.delete(name) }; },
      livePages: livePages && (() => Promise.resolve(livePages)),
      pageCall: async (id, method, args, generation) => route(`${id}:${generation}`, method, args),
    };
    const stop = load("pooledPages", pooledSource).startPooledPages(pool);
    return { emit: (name, event) => {
      const legacy = listeners.get("onPageEvent");
      if (legacy) legacy({ ...event, name });
      else listeners.get(name)?.(name === "onNavigationChange" ? { eventSeq: navigationEventSeq, ...event } : event);
    }, stop };
  };
  calls.length = 0;
  return { calls, state, page, events, nativeAnswers, replaceTab, session, handlers, webView, props, identity, report, emit,
    hold, startPool, webviews, setAuthority: (value) => { authority = value; }, setQuitting: (value) => { quitting = value; },
    admitNavigation: (eventSeq) => { navigationEventSeq = eventSeq; } };
}

const semantics = (calls) => calls.filter(({ name }) => ["updateTab", "updateLive", "navigated", "closeTab"].includes(name));

test("RN reservation leaves navigation and favicons with the native page", () => {
  const h = harness();
  h.emit("onNavigationChange", navigation());
  h.emit("onMedia", { playing: true, muted: false });
  h.emit("onReady", { browserId: 12, tabId: 34 });
  h.emit("onFavicon", { url: "icon", urls: [] });
  h.emit("onStatus", { text: "status" });
  assert.deepEqual(semantics(h.calls), []);
  for (const name of ["setMuted", "browserId"]) assert.ok(h.calls.some((call) => call.name === name), name);
  assert.equal(h.calls.filter(({ name }) => name === "faviconChanged").length, 0);
  assert.equal(h.page.status, "status");
});

test("credential offers have no JS handler, page state or answer route on any host", () => {
  for (const owned of [false, true]) {
    const h = harness({ owned });
    assert.equal("onPasswordPrompt" in h.handlers, false);
    assert.equal("onAutofillPrompt" in h.handlers, false);
    h.emit("onPasswordPrompt", { origin: "https://login.test/", state: "save", receipt: "R1", presentation: "1" });
    h.emit("onAutofillPrompt", { receipt: "A1", presentation: "1", kind: "saveAddress" });
    assert.deepEqual(h.calls.filter(({ name }) => name === "patchPage"), []);
  }
  const credential = /onPasswordPrompt|onAutofillPrompt|answerPasswordOffer|answerAutofillOffer|pane\.password|pane\.autofill|passwordPrompt|autofillPrompt|PasswordPrompt|AutofillPrompt/;
  for (const [name, text] of Object.entries({ pageEvents: source, webView: webViewSource, pooledPages: pooledSource, answers: answersSource, pageState: pageStateSource }))
    assert.doesNotMatch(text, credential, `${name} still carries a credential path`);
  const handle = harness({ pooled: true }).webView.pooledWebViewHandle(async () => "applied");
  assert.equal(handle.answerPasswordOffer, undefined);
  assert.equal(handle.answerAutofillOffer, undefined);
});

test("RN navigation leaves loads to the native host", async () => {
  const h = harness();
  h.events.followNavigation(h.session, h.state.tabs.t.navigation);
  await settle();
  h.emit("onNavigationChange", navigation("https://b.test/"));
  h.emit("onNavigationChange", navigation("https://c.test/"));
  assert.equal(h.calls.filter(({ name }) => name === "nativeLoad").length, 0);
  assert.equal(h.calls.filter(({ name }) => name === "jsLoad").length, 0);
});

test("pooled native facts issue no JS load or semantic writes", async () => {
  const h = harness({ pooled: true });
  h.events.followNavigation(h.session, h.state.tabs.t.navigation);
  const pool = h.startPool();
  pool.emit("onPageCreated", { ...h.identity, payload: { engine: "chromium", seq: 1 } });
  for (const [name, payload] of [["onNavigationChange", navigation()], ["onMedia", { playing: true }], ["onDownloadNavigation", { url: "https://a.test/file", committedUrl: "https://a.test/", skipped: false }], ["onDiscarded", { url: "https://a.test/" }]]) {
    pool.emit(name, { ...h.identity, payload });
  }
  h.hold.flush();
  await settle();
  pool.stop();
  assert.deepEqual(semantics(h.calls), []);
  assert.equal(h.calls.filter(({ name }) => ["jsLoad", "finish", "pageReport"].includes(name)).length, 0);
  assert.equal(h.page.backToNewTab, false);
  assert.equal(h.state.live.t.discarded, false);
});

test("delayed A handler cannot revert native B", () => {
  const h = harness();
  h.state.tabs.t.url = "https://b.test/";
  h.state.tabs.t.title = "B";
  h.state.live.t.isLoading = false;
  h.hold.hold(() => h.emit("onNavigationChange", navigation("https://a.test/", { isLoading: true })));
  h.hold.flush();
  assert.equal(h.state.tabs.t.url, "https://b.test/");
  assert.equal(h.state.tabs.t.title, "B");
  assert.equal(h.state.live.t.isLoading, false);
});

test("old generation event cannot affect replacement UI", () => {
  const h = harness();
  const staleEvents = [
    ["onNavigationChange", navigation("https://old.test/")],
    ["onFavicon", { url: "old-icon", urls: [] }],
    ["onMedia", { playing: true, muted: false }],
    ["onReady", { browserId: 99 }],
    ["onStatus", { text: "old" }],
    ["onDiscarded", { url: "https://old.test/" }],
  ];
  const staleHandlers = staleEvents.map(([name, payload]) => () => h.emit(name, payload));
  for (const invokeOld of staleHandlers) h.hold.hold(invokeOld);
  h.setAuthority({ tabId: "t", sessionGeneration: "H", registrationGeneration: 2 });
  for (const invokeOld of staleHandlers) invokeOld();
  h.hold.flush();
  assert.deepEqual(h.calls, []);
  assert.equal(h.page.status, "");
  const fresh = { tabId: "t", sessionGeneration: "H", registrationGeneration: 2 };
  h.handlers.onPageCreated({ ...fresh, generation: "H" });
  h.calls.length = 0;
  const freshReport = { kind: "reserved", sessionGeneration: "H", registrationGeneration: 2 };
  h.emit("onStatus", { text: "new" }, freshReport);
  h.emit("onReady", { browserId: 12 }, freshReport);
  h.emit("onFavicon", { url: "fresh-icon", urls: [] }, freshReport);
  h.emit("onMedia", { playing: true, muted: false }, freshReport);
  h.emit("onDiscarded", { url: "https://new.test/" }, freshReport);
  assert.equal(h.page.status, "");
  assert.equal(h.calls.filter(({ name }) => name === "browserId").length, 1);
  assert.equal(h.calls.filter(({ name }) => name === "faviconChanged").length, 0);
  assert.equal(h.calls.filter(({ name }) => name === "setMuted").length, 2);
  assert.deepEqual(semantics(h.calls), []);
});

test("rejected ready and discarded envelopes drop before scalar conversion", () => {
  const h = harness();
  for (const [name, scalar] of [["onReady", "browserId"], ["onDiscarded", "url"]]) {
    const payload = { storeReport: { kind: "rejected" } };
    Object.defineProperty(payload, scalar, { get() { throw new Error("decoded rejected scalar"); } });
    assert.equal(h.webView.deliverWebViewEvent(h.props, name, payload), false);
  }
  assert.deepEqual(h.calls, []);
});

test("same-session stale registration drops before UI", () => {
  const h = harness();
  h.setAuthority({ ...h.identity, registrationGeneration: 2 });
  assert.equal(h.emit("onStatus", { text: "old registration" }), false);
  assert.equal(h.page.status, "");
});

test("fallback JS facts still work", () => {
  const h = harness({ owned: false });
  h.emit("onNavigationChange", navigation());
  h.emit("onMedia", { playing: true, muted: false });
  h.emit("onFavicon", { url: "icon", urls: [] });
  assert.ok(h.calls.some(({ name }) => name === "navigated"));
  assert.ok(h.calls.some(({ name }) => name === "updateLive"));
  assert.deepEqual(h.calls.filter(({ name }) => name === "faviconChanged").map(({ args }) => args), [["t", "icon"]]);
  h.events.followNavigation(h.session, h.state.tabs.t.navigation);
  assert.equal(h.calls.filter(({ name }) => name === "jsLoad").length, 1);
});

test("native ready leaves discarded facts with Swift", () => {
  const h = harness();
  h.state.live.t.discarded = true;
  h.emit("onReady", { browserId: 12 });
  assert.equal(h.state.live.t.discarded, true);
  assert.deepEqual(semantics(h.calls), []);
});

test("RN context prop setters do not attach before the complete prop batch", () => {
  for (const path of ["../../../../packages/solaracore/ios/CefModule.swift", "../../../../packages/solaracore/ios/WebKitModule.swift"]) {
    const contents = read(path);
    assert.match(contents, /Prop\("pageContext"\).*view\.pageContext = context \?\? \[:\]/);
    assert.match(contents, /func propsDidUpdate\(\) \{\s+propsReady = true\s+syncAttachment\(\)/);
    assert.match(contents, /context: pageContext, previous: attachment/);
    assert.ok(contents.indexOf("attachment = RNPageEventTap.attach") < contents.indexOf("RNPageEventTap.start(attachment:"));
  }
});


test("unowned native store cannot enable the native pool", () => {
  const contents = read("../../../../packages/settings/ios/TabPool/TabPoolHost.swift");
  assert.match(contents, /nonisolated static var available: Bool[^}]+NativeStoreHandle\.opened[^}]+NativeStoreHandle\.ownedWorkspaceAtLaunch/);
});

test("owned pooled events cannot fall back to missing identity", () => {
  const h = harness({ pooled: true });
  const pool = h.startPool();
  const created = { ...h.identity, payload: { engine: "chromium", seq: 1 } };
  pool.emit("onPageCreated", created);
  h.calls.length = 0;
  pool.emit("onPageCreated", { tabId: "t", payload: { engine: "chromium", seq: 1 } });
  pool.emit("onPageGone", { tabId: "t", payload: {} });
  assert.deepEqual(h.calls, []);
  pool.emit("onStatus", { ...created, payload: { text: "current" } });
  h.hold.flush();
  assert.equal(h.page.status, "current");
  pool.stop();
});

test("a held pooled presentation cannot pass to a replacement registration", () => {
  const h = harness({ pooled: true });
  const pool = h.startPool();
  const payload = { engine: "chromium", seq: 1 };
  pool.emit("onPageCreated", { ...h.identity, payload });
  pool.emit("onStatus", { ...h.identity, payload: { text: "retired" } });
  const current = { ...h.identity, sessionGeneration: "replacement", registrationGeneration: 2 };
  h.setAuthority(current);
  pool.emit("onPageCreated", { ...current, payload });
  pool.emit("onPageGone", { ...h.identity, payload: {} });
  pool.emit("onStatus", { ...current, payload: { text: "current" } });
  h.hold.flush();
  assert.equal(h.page.status, "current");
  assert.equal(h.calls.filter(({ name, args }) => name === "patchPage" && args[0].status === "retired").length, 0);
  pool.stop();
});

test("ordinary pooled page call refusals retain the command and code", async () => {
  const h = harness({ pooled: true });
  const warnings = [];
  const warn = console.warn;
  console.warn = (...args) => warnings.push(args.join(" "));
  try {
    const refusals = { showDevTools: { code: "ERR_NO_PAGE", message: "The pooled page registration is no longer current" }, evaluate: { code: "ERR_PAGE_VALUE", message: "Invalid page arguments" } };
    const handle = h.webView.pooledWebViewHandle(async (method) => {
      if (refusals[method]) throw Object.assign(new Error(refusals[method].message), refusals[method]);
      return "ok";
    });
    assert.equal(await handle.showDevTools(), undefined);
    await assert.rejects(handle.evaluate("1"), { code: "ERR_PAGE_VALUE" });
    assert.equal(await handle.executeJavaScript("1"), "ok");
    assert.deepEqual(warnings, [
      "[pool] showDevTools refused: ERR_NO_PAGE (The pooled page registration is no longer current)",
      "[pool] evaluate refused: ERR_PAGE_VALUE (Invalid page arguments)",
    ]);
  } finally {
    console.warn = warn;
  }
});
test("sleep eligibility forwards the optional pin waiver as its first boolean argument", async () => {
  const h = harness();
  const calls = [];
  const handle = h.webView.pooledWebViewHandle(async (method, args) => {
    calls.push([method, [...args]]);
    return "refused";
  });
  assert.equal(await handle.sleepIfEligible(), "refused");
  assert.equal(await handle.sleepIfEligible({ waivingPinned: true }), "refused");
  assert.deepEqual(calls, [["sleepIfEligible", [false]], ["sleepIfEligible", [true]]]);
});


test("RN applies media UI only for the current native registration", () => {
  const h = harness();
  h.emit("onMediaAccess", { camera: true }, { ...h.report, eventSeq: 7 });
  assert.equal(h.page.mediaAccess.camera, true);
  h.emit("onMediaAccess", { camera: false }, { ...h.report, registrationGeneration: 99, eventSeq: 8 });
  assert.equal(h.page.mediaAccess.camera, true);
});

test("a replacement clears old transient UI before applying an early media event", () => {
  const h = harness();
  h.emit("onFullscreen", { fullscreen: true }, h.report);
  assert.equal(h.page.fullscreen, true);
  const next = { ...h.identity, sessionGeneration: "next", registrationGeneration: 2 };
  h.setAuthority(next);
  h.emit("onMediaAccess", { camera: true }, { kind: "reserved", sessionGeneration: "next", registrationGeneration: 2, eventSeq: 1 });
  assert.equal(h.page.fullscreen, false);
  assert.equal(h.page.mediaAccess.camera, true);
  h.emit("onPageCreated", { ...next, generation: "next" }, { kind: "reserved", sessionGeneration: "next", registrationGeneration: 2 });
  assert.equal(h.page.mediaAccess.camera, true);
});

test("engine activation preserves a retained workspace before and after cancelled quit", () => {
  const h = harness({ owned: false });
  h.state.windows.w.keptOnClose = true;
  h.state.windows.w.activeTabIds.p = "other";
  for (const quitting of [false, true, false]) {
    h.setQuitting(quitting);
    for (const reason of ["page", "window"]) h.handlers.onActivateRequest({ reason });
  }
  assert.deepEqual(h.calls, []);
  assert.equal(h.state.windows.w.keptOnClose, true);
  assert.equal(h.state.windows.w.activeTabIds.p, "other");
});

test("explicit picture in picture return still reveals a retained workspace", () => {
  const h = harness({ owned: false });
  h.state.windows.w.keptOnClose = true;
  h.handlers.onActivateRequest({ reason: "pictureInPicture" });
  assert.deepEqual(h.calls, [{ name: "switchToTab", args: ["t"] }, { name: "focus", args: ["w"] }]);
});

test("engine activation still focuses ordinary and physically recovered windows", () => {
  for (const reason of ["page", "window", "pictureInPicture"]) {
    const h = harness({ owned: false });
    h.handlers.onActivateRequest({ reason });
    assert.deepEqual(h.calls, [{ name: "switchToTab", args: ["t"] }, { name: "focus", args: ["w"] }]);
  }
});

test("page activation cannot change selection or focus while quitting", () => {
  for (const retained of [false, true]) {
    const h = harness({ owned: false, quitting: true });
    h.state.windows.w.keptOnClose = retained;
    h.state.windows.w.activeTabIds.p = "other";
    for (const reason of ["page", "window", "pictureInPicture"]) h.handlers.onActivateRequest({ reason });
    assert.deepEqual(h.calls, []);
    assert.equal(h.state.windows.w.activeTabIds.p, "other");
  }
});

test("an owned page activation cannot select or focus through the compatibility handler", () => {
  const h = harness();
  for (const reason of ["page", "window", "pictureInPicture"]) {
    h.emit("onActivateRequest", { reason });
    h.emit("onActivateRequest", { reason }, { kind: "rejected" });
  }
  assert.deepEqual(h.calls, []);
});


test("navigation still clears transient pane UI on the next document", () => {
  for (const pooled of [false, true]) {
    const h = harness({ pooled });
    const pool = pooled ? h.startPool() : null;
    if (pool) pool.emit("onPageCreated", { ...h.identity, payload: { engine: "chromium", seq: 1 } });
    const report = (url) => pool
      ? pool.emit("onNavigationChange", { ...h.identity, payload: navigation(url) })
      : h.emit("onNavigationChange", navigation(url));
    report("https://a.test/");
    h.hold.flush();
    h.page.status = "old link";
    h.page.crashed = { code: 1 };
    report("https://c.test/");
    h.hold.flush();
    assert.equal(h.page.status, "");
    assert.equal(h.page.crashed, null);
    assert.ok(h.calls.some(({ name, args }) => name === "popover" && args[1] === null));
    pool?.stop();
  }
});

test("a current same-URL crash recovery clears the crash presentation on both hosts", () => {
  for (const pooled of [false, true]) {
    const h = harness({ pooled });
    const pool = pooled ? h.startPool() : null;
    if (pool) pool.emit("onPageCreated", { ...h.identity, payload: { engine: "chromium", seq: 1 } });
    const emit = (name, payload) => {
      if (pool) pool.emit(name, { ...h.identity, payload });
      else h.emit(name, payload);
      h.hold.flush();
    };
    const url = "https://a.test/";
    const crash = { status: 1, reason: "crashed", code: 1 };
    emit("onNavigationChange", navigation(url));
    emit("onCrashed", crash);
    emit("onNavigationChange", navigation(url, { rendererCrashed: true }));
    assert.equal(h.page.crashed?.code, crash.code);
    emit("onNavigationChange", navigation(url, { rendererCrashed: false }));
    assert.equal(h.page.crashed, null);
    assert.ok(h.calls.some(({ name, args }) => name === "popover" && args[1] === null));
    pool?.stop();
  }
});
for (const host of ["pooled", "inline"]) {
  test(`delayed navigation leaves newer status and popover alone (${host})`, () => {
    const h = harness({ pooled: host === "pooled" });
    const pool = host === "pooled" ? h.startPool() : null;
    pool?.emit("onPageCreated", { ...h.identity, payload: { engine: "chromium", seq: 1 } });
    function present(name, payload, sequence) {
      if (pool) pool.emit(name, { ...h.identity, eventSeq: sequence, payload });
      else h.emit(name, payload, { ...h.report, eventSeq: sequence });
    }
    h.admitNavigation(9);
    present("onNavigationChange", navigation("https://b.test/"), 9);
    h.hold.flush();
    h.admitNavigation(10);
    if (pool) present("onNavigationChange", navigation("https://a.test/"), 10);
    h.admitNavigation(11);
    h.state.tabs.t.url = "https://c.test/";
    present("onNavigationChange", navigation("https://c.test/"), 11);
    h.hold.flush();
    assert.ok(h.calls.some(({ name, args }) => name === "popover" && args[1] === null));
    present("onStatus", { text: "C status" }, 12);
    h.hold.flush();
    assert.equal(h.page.status, "C status");
    h.calls.length = 0;
    present("onNavigationChange", navigation("https://a.test/"), 10);
    h.hold.flush();
    assert.deepEqual({
      status: h.page.status,
      popoverClears: h.calls.filter(({ name, args }) => name === "popover" && args[1] === null).length,
      storeURL: h.state.tabs.t.url,
    }, { status: "C status", popoverClears: 0, storeURL: "https://c.test/" });
    pool?.stop();
  });
}
