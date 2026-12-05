import { execFileSync } from "node:child_process";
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
const promptsSource = read("./site/Prompts.tsx");
const answersSource = read("./layout/nativePaneOverlays.ts");
const holdSource = read("../lib/nativeEvents.ts");
const pooledSource = read("./pooledPages.ts");
const historySource = read("./layout/history.ts");
const lifecycleSource = read("../lib/tabLifecycle.ts");
const sleepPolicySource = read("../lib/tabSleepPolicy.ts");
const settle = () => new Promise((resolve) => setImmediate(resolve));
const navigation = (url = "https://a.test/", more = {}) => ({ url, title: url, isLoading: false, canGoBack: true, canGoForward: false, themeColor: null, ...more });

const candidate = { handlers: source, webView: webViewSource, pool: pooledSource, history: historySource, prompts: promptsSource, answers: answersSource };
const credentialTest = process.env.SOLARA_PAGE_EVENTS_BASELINE;
const usesPasswordReceipts = ({ answers }) => answers.includes("answerPasswordOffer");
const usesAutofillReceipts = ({ answers }) => answers.includes("answerAutofillOffer");

function harness({ owned = true, pooled = false, quitting = false, sources = candidate, paired = false, engine = "chromium" } = {}) {
  const calls = [];
  const page = { wasNewTab: true, newTabShown: null, backToNewTab: false, popups: [], status: "" };
  const state = { profiles: { p: {} }, peeks: {}, tabs: { t: { id: "t", url: "https://a.test/", title: "A", profileId: "p", windowId: "w", muted: true, navigation: { seq: 1, url: "https://a.test/" } }, other: { profileId: "p" } }, live: { t: { isLoading: false, canGoBack: true, discarded: false } }, windows: { w: { id: "w", profileId: "p", tabIds: ["t", "other"], activeTabIds: { p: "t" } } } };
  for (const name of ["updateTab", "updateLive", "navigated", "closeTab", "activate", "setFind", "faviconChanged"]) state[name] = (...args) => {
    calls.push({ name, args });
    if (name === "updateTab") replaceTab(args[1]);
    if (name === "updateLive") Object.assign(state.live.t, args[1]);
    if (name === "navigated") { Object.assign(state.tabs.t, args[1]); Object.assign(state.live.t, args[2]); }
  };
  const identity = { tabId: "t", sessionGeneration: "G", registrationGeneration: 1 };
  let authority = identity;
  const current = (candidate) => candidate.tabId === authority.tabId && candidate.sessionGeneration === authority.sessionGeneration && candidate.registrationGeneration === authority.registrationGeneration;
  let projectedHistory = null;
  const storeAPI = {
    isPageCurrent: current,
    nativePageHistory: () => projectedHistory,
    updatePageContext: (...args) => { calls.push({ name: "updatePageContext", args }); return true; },
  };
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

  let progressValue = 0;
  let entries = [];
  const historyCalls = [];
  const subscribers = [];
  const replaceTab = (patch) => {
    const previous = { ...state, tabs: { ...state.tabs } };
    state.tabs.t = { ...state.tabs.t, ...patch };
    for (const listener of subscribers) listener(state, previous);
  };
  let registration = "inline:G";
  const nativeAnswers = [];
  const route = (registration, method, args) => {
    if (method === "navigationEntries") return entries;
    if (["goBack", "goForward", "goToOffset"].includes(method)) historyCalls.push({ method, args });
    if (["resolvePasswordPrompt", "answerPasswordOffer", "resolveAutofillPrompt", "answerAutofillOffer"].includes(method)) nativeAnswers.push({ registration, method, args });
    if (method === "answerPasswordOffer" || method === "answerAutofillOffer") return "rejected";
  };
  const mocks = {
    "@solara/core": { toAppUrl: (url) => url.replace(/^chrome:/, "solara:"), toEngineUrl: (url) => url },
    "expo-modules-core": { requireNativeViewManager: () => noop, requireOptionalNativeModule: () => ({ isPageCurrent: (tabId, sessionGeneration, registrationGeneration) => current({ tabId, sessionGeneration, registrationGeneration }) }) },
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
    "../store/nativeStore": { nativeOwnsWorkspace: () => owned, nativeTabSleepRunning: () => false },
    "../store/browser": { useBrowser },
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
    "../../store/openers": { backClosesToOpener: () => undefined },
    "../../store/changes": { changedIds: (next, before) => next.t === before.t ? [] : ["t"] },
    "../../lib/livePage": { livePageId: (id) => id },
    "../store/pageProgress": { setPageProgress: (_id, value) => { progressValue = value; } },
  };
  function load(name, contents) {
    if (modules[name]) return modules[name];
    const module = { exports: {} };
    modules[name] = module.exports;
    const code = ts.transpileModule(contents, { compilerOptions: { module: ts.ModuleKind.CommonJS, target: ts.ScriptTarget.ES2022, jsx: ts.JsxEmit.ReactJSX } }).outputText;
    new vm.Script(code, { filename: name }).runInNewContext({ exports: module.exports, module, require: (id) => mocks[id] ?? sideEffects, queueMicrotask, globalThis: globals, console });
    return module.exports;
  }
  if (paired) {
    mocks["@solara/core"] = load("appUrls", read("../../../../packages/core/src/appUrls.ts"));
    mocks["./internalUrls"] = load("internalUrls", read("./pages/internalUrls.ts"));
    mocks["../pages/urls"] = load("urls", read("./pages/urls.ts"));
    mocks["./backAction"] = mocks["./layout/backAction"] = load("backAction", read("./layout/backAction.ts"));
  }
  const webView = load("WebView", sources.webView);
  mocks["@solara/solaracore"] = { ...webView, releaseProfile: spy("releaseProfile") };
  mocks["./tabSleepPolicy"] = load("tabSleepPolicy", sleepPolicySource);
  const lifecycle = load("tabLifecycle", lifecycleSource);
  mocks["../lib/tabLifecycle"] = lifecycle;
  let prompts;
  if (paired) {
    prompts = load("Prompts", sources.prompts ?? promptsSource);
    mocks["./site/Prompts"] = prompts;
    load("nativePaneOverlays", sources.answers ?? answersSource);
    if (!pooled) webviews.set("t", {
      ...webView.pooledWebViewHandle(async (method, args) => route(registration, method, args)),
      setMuted: noop,
      ...(usesPasswordReceipts(sources) ? {} : { resolvePasswordPrompt: (...args) => route(registration, "resolvePasswordPrompt", args) }),
      ...(usesAutofillReceipts(sources) ? {} : { resolveAutofillPrompt: (...args) => route(registration, "resolveAutofillPrompt", args) }),
    });
  }
  const events = load("pageEvents", paired
    ? sources.handlers + '\nexport const testPageKey = () => sessions.get("t")?.lastPage;'
    : sources.handlers);
  const session = events.newPageSession("t", engine, null);
  const handlers = events.pageEventHandlers(session);
  if (owned) events.observePageIdentity(session, identity);
  const props = { transferKey: "t", acceptStoreReport: (report) => events.acceptPageReport(session, report), ...handlers };
  const report = { kind: "reserved", sessionGeneration: "G", registrationGeneration: 1 };
  const emit = (name, payload, disposition = owned ? report : { kind: "fallback" }) => webView.deliverWebViewEvent(props, name, { ...payload, storeReport: disposition });
  const nativeEvents = load("nativeEvents", holdSource);
  const held = [];
  const hold = nativeEvents.createHold({ batch: (run) => run(), schedule: (run) => held.push(run), report: (error) => { throw error; } });
  mocks["./pageEvents"] = mocks["../pageEvents"] = events;
  const history = paired ? load("history", sources.history) : null;
  mocks["../lib/nativeEvents"] = nativeEvents;
  globals.__acHoldReport = hold.hold;
  const startPool = (livePages) => {
    const listeners = new Map();
    const pool = {
      addListener: (name, callback) => { listeners.set(name, callback); return { remove: () => listeners.delete(name) }; },
      livePages: livePages && (() => Promise.resolve(livePages)),
      pageCall: async (id, method, args, generation) => route(`${id}:${generation}`, method, args),
    };
    const stop = load("pooledPages", sources.pool).startPooledPages(pool);
    return { emit: (name, event) => {
      const legacy = listeners.get("onPageEvent");
      if (legacy) legacy({ ...event, name });
      else listeners.get(name)?.(event);
    }, stop };
  };
  calls.length = 0;
  return { calls, state, page, events, prompts, nativeAnswers, history, historyCalls, replaceTab,
    progress: () => progressValue, setEntries: (value) => { entries = value; }, answers: navigationHandlers,
    projectHistory: (entry) => { projectedHistory = { newTabShown: entry, backToNewTab: true, historyKnown: true }; },
    setInlineRegistration: (id) => { registration = id; }, session, handlers, webView, props, identity, report, emit, hold, startPool, lifecycle, webviews, setAuthority: (value) => { authority = value; }, setQuitting: (value) => { quitting = value; } };
}

const semantics = (calls) => calls.filter(({ name }) => ["updateTab", "updateLive", "navigated", "closeTab"].includes(name));

test("RN reservation leaves navigation and favicons with the native page", () => {
  const h = harness();
  h.emit("onNavigationChange", navigation());
  h.emit("onMedia", { playing: true, muted: false });
  h.emit("onReady", { browserId: 12, tabId: 34 });
  h.emit("onFavicon", { url: "icon", urls: [] });
  h.emit("onStatus", { text: "status" });
  h.emit("onPasswordPrompt", { origin: "https://a.test/" });
  assert.deepEqual(semantics(h.calls), []);
  for (const name of ["setMuted", "browserId"]) assert.ok(h.calls.some((call) => call.name === name), name);
  assert.equal(h.calls.filter(({ name }) => name === "faviconChanged").length, 0);
  assert.equal(h.page.status, "status");
});

test("credential offers use the same JS adapter for owned and fallback pages", () => {
  for (const owned of [false, true]) {
    const h = harness({ owned });
    h.emit("onPasswordPrompt", { origin: "https://login.test/", state: "save" });
    h.emit("onAutofillPrompt", { id: 1, receipt: "A1", presentation: "1", kind: "saveAddress" });
    const offers = h.calls.filter(({ name }) => name === "showPasswordPrompt" || name === "showAutofillPrompt");
    assert.equal(offers.length, 2);
  }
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
    ["onPasswordPrompt", { origin: "https://old.test/" }],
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
  h.emit("onPasswordPrompt", { origin: "https://new.test/" }, freshReport);
  h.emit("onMedia", { playing: true, muted: false }, freshReport);
  h.emit("onDiscarded", { url: "https://new.test/" }, freshReport);
  assert.equal(h.page.status, "");
  assert.equal(h.calls.filter(({ name }) => name === "browserId").length, 1);
  assert.equal(h.calls.filter(({ name }) => name === "faviconChanged").length, 0);
  assert.equal(h.calls.filter(({ name }) => name === "showPasswordPrompt").length, 1);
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

test("native clear uses the same overlay revision across navigation", () => {
  const h = harness();
  h.page.newTabShown = { url: "https://a.test/", title: "A" };
  const shown = h.events.publishPageContext("t");
  h.state.tabs.t.navigation = { seq: 2, url: "https://a.test/" };
  h.handlers.onPageIssue({ ...h.identity, clearNewTabShown: true, contextRevision: shown.contextRevision, navigation: h.state.tabs.t.navigation });
  assert.equal(h.page.newTabShown, null);
});

test("pooled New Tab same URL ignores delayed context props", () => {
  const h = harness({ pooled: true });
  const oldProps = h.events.currentPageContext("t");
  h.page.newTabShown = { url: "https://a.test/", title: "A" };
  const shown = h.events.publishPageContext("t");
  assert.ok(shown.contextRevision > oldProps.contextRevision);
  assert.equal(shown.navigationSeq, oldProps.navigationSeq);
  assert.equal(h.calls.at(-1).args[1].newTabShownUrl, "https://a.test/");
  h.page.newTabShown = null;
  const hidden = h.events.publishPageContext("t");
  assert.ok(hidden.contextRevision > shown.contextRevision);
  assert.equal(hidden.newTabShownUrl, null);
});

test("delayed native clear A preserves newer overlay B in the same session", () => {
  const h = harness();
  h.page.newTabShown = { url: "https://a.test/", title: "A" };
  const consumed = h.events.publishPageContext("t");
  const issue = { ...h.identity, accepted: true, clearNewTabShown: true, contextRevision: consumed.contextRevision, navigation: { ...h.state.tabs.t.navigation } };
  h.hold.hold(() => h.emit("onPageIssue", issue));
  h.page.newTabShown = { url: "https://b.test/", title: "B" };
  const newer = h.events.publishPageContext("t");
  h.hold.flush();
  assert.equal(h.page.newTabShown.url, "https://b.test/");
  h.handlers.onPageIssue({ ...issue, contextRevision: newer.contextRevision });
  assert.equal(h.page.newTabShown, null);
});

test("native clear requires consumed context and exact navigation", () => {
  for (const navigation of [null, { seq: 2, url: "https://a.test/" }, { seq: 1, url: "https://other.test/" }, { seq: 1, url: "https://a.test/", userInitiated: true }]) {
    const h = harness();
    h.page.newTabShown = { url: "https://a.test/", title: "A" };
    const context = h.events.publishPageContext("t");
    h.handlers.onPageIssue({ ...h.identity, clearNewTabShown: true, contextRevision: context.contextRevision, navigation });
    assert.equal(h.page.newTabShown.url, "https://a.test/");
    h.handlers.onPageIssue({ ...h.identity, clearNewTabShown: true });
    assert.equal(h.page.newTabShown.url, "https://a.test/");
  }
});

test("native clear matches a null navigation without clearing a reopened overlay", () => {
  const h = harness({ pooled: true });
  const pool = h.startPool();
  pool.emit("onPageCreated", { ...h.identity, contextRevision: 0, payload: { engine: "chromium", seq: 1 } });
  h.state.tabs.t.navigation = null;
  h.page.newTabShown = { url: "https://a.test/", title: "A" };
  const consumed = h.events.publishPageContext("t");
  const issue = { ...h.identity, clearNewTabShown: true, contextRevision: consumed.contextRevision, navigation: null };
  pool.emit("onPageIssue", { ...h.identity, payload: issue });
  assert.equal(h.page.newTabShown, null);
  h.events.publishPageContext("t");
  h.page.newTabShown = { url: "https://a.test/", title: "A reopened" };
  pool.emit("onPageIssue", { ...h.identity, payload: issue });
  assert.equal(h.page.newTabShown.title, "A reopened");
  pool.stop();
});

test("sleeping consumers follow native live facts and retain JS fallback", () => {
  const native = harness();
  native.lifecycle.noteDiscarded("t");
  assert.equal(native.lifecycle.useIsSleeping("t"), false);
  native.state.live.t.discarded = true;
  assert.equal(native.lifecycle.useIsSleeping("t"), true);
  native.state.live.t.discarded = false;
  assert.equal(native.lifecycle.useIsSleeping("t"), false);
  const fallback = harness({ owned: false });
  fallback.state.live.t.discarded = true;
  assert.equal(fallback.lifecycle.useIsSleeping("t"), false);
  fallback.lifecycle.noteDiscarded("t");
  assert.equal(fallback.lifecycle.useIsSleeping("t"), true);
});

test("native ready leaves profile release and discarded facts with Swift", () => {
  const h = harness();
  h.state.live.t.discarded = true;
  h.lifecycle.noteDiscarded("t");
  h.emit("onReady", { browserId: 12 });
  assert.equal(h.state.live.t.discarded, true);
  assert.equal(h.lifecycle.useLifecycle.getState().discarded.t, true);
  assert.deepEqual(semantics(h.calls), []);
  h.webviews.clear();
  h.state.windows = {};
  h.lifecycle.releaseUnusedProfiles();
  assert.equal(h.calls.filter(({ name }) => name === "releaseProfile").length, 0);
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

test("pooled reload seeds the native context revision clock", async () => {
  const h = harness({ pooled: true });
  const pool = h.startPool([{ ...h.identity, engine: "chromium", contextRevision: 40 }]);
  await settle();
  const context = h.events.publishPageContext("t");
  assert.equal(context.contextRevision, 41);
  assert.equal(h.calls.at(-1).args[1].contextRevision, 41);
  pool.stop();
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
test("credential answer errors expose only a fixed diagnostic", async () => {
  const { webView } = harness({ pooled: true });
  const marker = "solara-canary-answer";
  const warning = [];
  const warn = console.warn;
  console.warn = (...args) => warning.push(args);
  try {
    const handle = webView.pooledWebViewHandle(async () => {
      throw Object.assign(new Error(marker), { code: marker, nested: { edit: marker } });
    });
    const error = await handle.answerPasswordOffer({ receipt: marker, presentation: marker }, "save", { username: marker, password: marker }).catch((error) => error);
    const autofillError = await handle.answerAutofillOffer({ receipt: marker, presentation: marker }, "accept").catch((error) => error);
    for (const refused of [error, autofillError]) {
      assert.equal([refused?.message, refused?.stack, JSON.stringify(refused)].some((part) => part?.includes(marker)), false,
        "credential marker escaped into the rejected promise");
      assert.equal(refused?.message, "Credential answer failed");
    }
    assert.equal(JSON.stringify(warning).includes(marker), false, "credential marker escaped into the console");
    assert.equal(warning.length, 2);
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


test("fallback discard clears the compatibility Forward overlay", () => {
  const h = harness({ owned: false });
  h.page.newTabShown = { url: "https://a.test/", title: "Discarded", favicon: null };
  h.emit("onDiscarded", { url: "https://a.test/" });
  assert.equal(h.page.newTabShown, null);
});


test("named pooled credential delivery reaches the adapter and rejects a retired registration", () => {
  const h = harness({ pooled: true });
  const pool = h.startPool();
  const create = (identity) => pool.emit("onPageCreated", { ...identity, payload: { engine: "chromium", seq: 1 } });
  const emit = (identity, id) => {
    pool.emit("onPasswordPrompt", { ...identity, payload: { origin: "https://login.test/", state: "save" } });
    pool.emit("onAutofillPrompt", { ...identity, payload: { id, receipt: `A${id}`, presentation: String(id), kind: "saveAddress" } });
  };
  const seen = () => h.calls.filter(({ name }) => name === "showPasswordPrompt" || name === "showAutofillPrompt");
  create(h.identity);
  emit(h.identity, 1);
  h.hold.flush();
  assert.equal(seen().length, 2);
  pool.emit("onPageGone", { ...h.identity, payload: {} });
  const replacement = { ...h.identity, sessionGeneration: "replacement", registrationGeneration: 2 };
  h.setAuthority(replacement);
  create(replacement);
  pool.emit("onPageGone", { ...h.identity, payload: {} });
  emit(h.identity, 2);
  emit(replacement, 3);
  h.hold.flush();
  assert.equal(seen().length, 4);
  assert.equal(seen().at(-1).args[1].id, 3);
  pool.stop();
});

test("named pooled load errors settle pending credential context before the next report", () => {
  const h = harness({ pooled: true });
  const pool = h.startPool();
  const emit = (name, payload) => pool.emit(name, { ...h.identity, payload });
  emit("onPageCreated", { engine: "chromium", seq: 1 });
  emit("onNavigationChange", navigation("https://b.test/"));
  h.hold.flush();
  h.page.passwordPrompt = { state: "save", origin: "https://b.test/" };
  emit("onDiscarded", { url: "https://b.test/" });
  emit("onLoadError", { url: "https://b.test/", code: -1004, text: "fixture" });
  emit("onNavigationChange", navigation("", { committedInitial: true }));
  h.hold.flush();
  assert.equal(h.page.passwordPrompt, null);
  pool.stop();
});

function baselinePageSources(revision) {
  const root = new URL("../../../../", import.meta.url);
  const fromGit = (file) => execFileSync("git", ["show", `${revision}:${file}`], { cwd: root, encoding: "utf8" });
  return {
    handlers: fromGit("apps/browser/src/components/pageEvents.ts"),
    pool: fromGit("apps/browser/src/components/pooledPages.ts"),
    history: fromGit("apps/browser/src/components/layout/history.ts"),
    webView: fromGit("packages/solaracore/src/WebView.tsx"),
    prompts: fromGit("apps/browser/src/components/site/Prompts.tsx"),
    answers: fromGit("apps/browser/src/components/layout/nativePaneOverlays.ts"),
  };
}

const passwordRoute = ({ registration, method, args }) => {
  if (method === "resolvePasswordPrompt")
    return { registration, password: args[0], username: (typeof args[1] === "object" ? args[1]?.username : args[1]) ?? null };
  if (method === "answerPasswordOffer")
    return typeof args[0] === "object" ? { registration, password: args[1], username: args[2]?.username ?? null } : { registration, password: args[2], username: args[3] ?? null };
  if (method === "resolveAutofillPrompt") return { registration, autofill: args[1] };
  if (method === "answerAutofillOffer") return { registration, autofill: typeof args[0] === "object" ? args[1] : args[2] };
  return { registration, method, args };
};

async function credentialTrace(sources, pooled, script, replay = false, engine = "chromium") {
  const h = harness({ sources, pooled, paired: true, engine });
  const receipts = usesPasswordReceipts(sources);
  const autofillReceipts = usesAutofillReceipts(sources);
  const identity = h.identity;
  const next = { ...identity, sessionGeneration: "H", registrationGeneration: 2 };
  const a = "https://a.test/";
  const b = "https://b.test/";
  const c = "https://c.test/";
  const created = { engine, seq: 1 };
  const pool = pooled ? h.startPool(replay ? [{ ...identity, ...created, contextRevision: 0,
    ready: { browserId: 1 }, navigation: navigation(b) }] : undefined) : null;
  let current = identity;
  let inline = h.session;
  let emitInline = h.emit;
  const emit = (name, payload, id = current) => {
    if (pool) pool.emit(name, { ...id, contextRevision: 0, payload });
    else emitInline(name, payload, { ...id, kind: "reserved" });
  };
  if (pool && !replay) emit("onPageCreated", created);
  else if (pool) await settle();
  const inspect = (step) => {
    const { passwordPrompt, autofillPrompt } = h.page;
    return structuredClone({
      step, kept: h.page.newTabShown, backToNewTab: h.page.backToNewTab, historyKnown: h.page.historyKnown ?? false,
      url: h.state.tabs.t.url, progress: h.progress(), historyCalls: h.historyCalls,
      password: passwordPrompt ?? null, autofill: autofillPrompt ?? null,
      key: (pooled ? h.events.testPageKey() : inline.lastPage) ?? null, routes: h.nativeAnswers.map(passwordRoute),
    });
  };
  const answers = () => {
    const password = h.prompts.PasswordPrompt({ tabId: "t" });
    const autofill = h.prompts.AutofillPrompt({ tabId: "t" });
    return {
      password: () => pooled
        ? receipts ? h.answers["pane.password"]("w", "t", "save", "fixture", "R1", "1") : h.answers["pane.password"]("w", "t", "save", "fixture", `${b}|fixture|save`)
        : password?.props.children.props.onButton("save"),
      mismatchedPassword: () => receipts ? h.answers["pane.password"]("w", "t", "dismiss", "", "R0", "9")
        : h.answers["pane.password"]("w", "t", "dismiss", "", `${c}|old|save`),
      autofill: () => pooled ? autofillReceipts ? h.answers["pane.autofill"]("w", "t", "accept", "A7", "7") : h.answers["pane.autofill"]("w", "t", 7, "accept")
        : autofill?.props.children.props.onButton("accept"),
    };
  };
  const flush = () => h.hold.flush();
  function replace(retireFirst) {
    h.setAuthority(next);
    if (pool) {
      if (retireFirst) emit("onPageGone", {}, identity);
      emit("onPageCreated", created, next);
      if (!retireFirst) emit("onPageGone", {}, identity);
    } else {
      const props = h.props;
      const accepted = h.events.acceptPageReport;
      if (retireFirst) {
        h.events.releasePageSession(inline);
        inline = h.events.newPageSession("t", engine, null);
      }
      const session = inline;
      h.setInlineRegistration("inline:H");
      emitInline = (name, payload, disposition) => h.webView.deliverWebViewEvent({
        ...props, ...h.events.pageEventHandlers(session), acceptStoreReport: (report) => accepted(session, report),
      }, name, { ...payload, storeReport: disposition });
      emit("onPageCreated", { ...next, generation: "H" }, next);
    }
    current = next;
  }
  const keep = () => {
    Object.assign(h.state.tabs.t, { url: "", title: "", favicon: null, navigation: null });
    h.page.newTabShown = { url: a, title: "A", favicon: null };
    h.projectHistory(h.page.newTabShown);
  };
  const nav = (url, more) => emit("onNavigationChange", navigation(url, more));
  const offer = () => {
    emit("onPasswordPrompt", { state: "save", origin: b, username: "fixture", passwordLength: 8, receipt: "R1", presentation: "1" });
    emit("onAutofillPrompt", { id: 7, receipt: "A7", presentation: "7", kind: "saveCard", lines: ["Fixture card"], origin: b });
    flush();
  };
  if (!replay) nav(b);
  flush();
  offer();
  const trace = [inspect("initial offer")];
  const mark = (step) => trace.push(inspect(step));
  const deferReport = (report) => {
    if (pooled) report();
    else h.hold.hold(report);
  };
  const markAfter = async (step) => {
    await settle();
    mark(step);
  };
  await script({ h, a, b, c, emit, nav, replace, keep, offer, answers, flush, mark, markAfter, deferReport });
  pool?.stop();
  return trace;
}

const pageSequences = {
  "internal Back and Forward": async ({ h, mark }) => {
    h.replaceTab({ url: "", title: "", navigation: null });
    h.replaceTab({ url: "solara://settings/", title: "Settings", navigation: { seq: 2, url: "solara://settings/" } });
    h.state.live.t.canGoBack = false;
    h.history.goBack("t");
    mark("internal Back");
    assert.equal(h.page.newTabShown?.url, "solara://settings/");
    h.history.goForward("t");
    mark("internal Forward");
    assert.equal(h.state.tabs.t.url, "solara://settings/");
  },
  "renderer history New Tab, first follow and Forward": async ({ h, b, nav, emit, flush, mark }) => {
    h.page.backToNewTab = true;
    h.setEntries([{ url: "chrome://version/", title: "A", current: false }, { url: b, title: "B", current: true }]);
    await h.history.goToHistoryItem("t", { offset: "newTab" });
    assert.equal(h.page.newTabShown?.url, "solara://version/");
    mark("canonical kept history entry");
    nav("chrome://version/");
    flush();
    mark("kept report");
    h.replaceTab({ windowId: "new-window" });
    emit("onPageIssue", { accepted: false, clearNewTabShown: false, contextRevision: 0, navigation: null });
    flush();
    mark("after host move and issue");
    h.history.goForward("t");
    mark("Forward");
    assert.equal(h.state.tabs.t.url, "solara://version/");
  },
  "physical-load progress across move, reissue and discard": async ({ h, b, emit, flush, mark, nav }) => {
    emit("onProgress", { progress: 0.42 });
    flush();
    assert.equal(h.progress(), 0.42);
    mark("before move");
    h.replaceTab({ windowId: "new-window", navigation: { seq: 2, url: b } });
    mark("move retains sample");
    emit("onProgress", { progress: 0.64 });
    flush();
    assert.equal(h.progress(), 0.64);
    mark("same physical load");
    h.replaceTab({ navigation: { seq: 3, url: b } });
    emit("onProgress", { progress: 0.2 });
    flush();
    mark("same-URL request");
    emit("onDiscarded", { url: b });
    flush();
    assert.equal(h.progress(), 0);
    mark("discard");
    nav(b, { isLoading: true });
    emit("onProgress", { progress: 0.5 });
    flush();
    mark("retry");
  },

  "settled kept URL": async ({ a, nav, keep, flush, mark, answers, markAfter }) => {
    keep();
    nav(a);
    flush();
    mark("kept report");
    answers().mismatchedPassword();
    await markAfter("mismatched password answer");
  },
  "later renderer report already committed": async ({ h, a, c, nav, keep, deferReport, flush, mark, markAfter, answers }) => {
    keep();
    deferReport(() => nav(a));
    h.state.tabs.t.url = c;
    h.projectHistory(null);
    flush();
    mark("kept report after native C");
    answers().mismatchedPassword();
    await markAfter("delayed mismatched password answer");
    nav(c);
    flush();
    mark("later report delivered");
  },
  "Forward clicked before held report": async ({ h, a, b, nav, keep, deferReport, flush, mark, markAfter, answers }) => {
    keep();
    deferReport(() => nav(a));
    Object.assign(h.state.tabs.t, { url: b });
    h.projectHistory(null);
    flush();
    mark("report after Forward click, before the JS reply");
    h.page.newTabShown = null;
    answers().mismatchedPassword();
    await markAfter("delayed mismatched password answer");
  },
  "creation before old retirement": async ({ h, a, c, nav, keep, replace, flush, mark, answers, markAfter }) => {
    const delayed = answers();
    keep();
    replace(false);
    nav(a);
    flush();
    mark("replacement reports A");
    h.projectHistory(null);
    nav(c);
    flush();
    mark("replacement reports C");
    delayed.password();
    delayed.autofill();
    await markAfter("answers after replacement");
  },
  "retirement before creation": async ({ a, c, nav, keep, replace, flush, mark, answers, markAfter }) => {
    const delayed = answers();
    keep();
    replace(true);
    nav(a);
    nav(c);
    flush();
    mark("replacement reports A and C");
    delayed.password();
    delayed.autofill();
    await markAfter("answers after retirement");
  },
  "held offers, profile change and quit cancellation": async ({ h, emit, replace, flush, mark, markAfter, answers }) => {
    const delayed = answers();
    const previous = h.identity;
    h.hold.hold(() => emit("onPasswordPrompt", { state: "update", origin: "https://old.test/", username: "old", receipt: "R0", presentation: "9" }, previous));
    h.hold.hold(() => emit("onAutofillPrompt", { id: 8, receipt: "A8", presentation: "8", kind: "saveAddress", lines: [] }, previous));
    replace(false);
    h.state.tabs.t.profileId = "p-next";
    h.setQuitting(true);
    flush();
    mark("old offers during quit");
    h.setQuitting(false);
    delayed.password();
    delayed.autofill();
    await markAfter("answers after cancelled quit");
  },
  "fragment, error, download, discard and recovery": async ({ b, nav, emit, offer, flush, mark }) => {
    nav(`${b}#section`);
    for (const [name, payload] of [
      ["onProgress", { progress: 0.4 }],
      ["onStatus", { text: "fixture" }],
      ["onUnresponsive", {}], ["onResponsive", {}], ["onCrashed", {}],
      ["onDiscarded", { url: b }],
      ["onLoadError", { url: b, code: -1004, text: "fixture" }],
      ["onDownloadNavigation", { url: "https://b.test/file", committedUrl: "about:blank", skipped: false }],
      ["onNavigationChange", navigation("", { committedInitial: true })],
    ]) {
      emit(name, payload);
      flush();
      mark(name);
    }
    offer();
    emit("onAutofillPrompt", { id: 6, receipt: "A6", closed: true });
    flush();
    mark("stale close ID");
    emit("onAutofillPrompt", { id: 7, receipt: "A7", closed: true });
    emit("onPasswordPrompt", { state: "saved" });
    flush();
    mark("matching close ID and password saved");
  },
  "WebKit error-page retry": async ({ h, b, nav, emit, flush, mark }) => {
    h.state.tabs.t.engine = "webkit";
    emit("onLoadError", { url: b, code: -1004, text: "fixture" });
    flush();
    mark("WebKit error");
    nav(b, { isLoading: true });
    emit("onProgress", { progress: 0.5 });
    flush();
    assert.equal(h.progress(), 0.5);
    mark("WebKit retry");
  },
  "canonical history and adoption": async ({ h, nav, emit, keep, flush, mark }) => {
    keep();
    h.page.newTabShown.url = "solara://version/";
    nav("chrome://version/");
    flush();
    mark("canonical kept URL");
    Object.assign(h.state.tabs.t, { windowId: "new-window", adoptId: "tab:fixture", navigation: null });
    emit("onProgress", { progress: 0.3 });
    flush();
    mark("progress on adopted page");
    nav("https://a.test/", { isLoading: true });
    h.state.tabs.t.navigation = { seq: 2, url: "https://a.test/" };
    delete h.state.tabs.t.adoptId;
    emit("onProgress", { progress: 0.7 });
    flush();
    mark("renderer navigation across adoption and movement");
  },
  "live-page replay and current answers": async ({ mark, answers, markAfter }) => {
    mark("replayed renderer URL");
    const current = answers();
    current.password();
    current.autofill();
    await markAfter("current answers");
  },
};

for (const [label, script] of Object.entries(pageSequences)) {
  test(`page presentation and credential parity with main: ${label}`, { skip: !credentialTest }, async () => {
    const main = baselinePageSources(credentialTest);
    const engine = label === "WebKit error-page retry" ? "webkit" : "chromium";
    for (const pooled of [true, false]) {
      const replay = pooled && label === "live-page replay and current answers";
      const before = await credentialTrace(main, pooled, script, replay, engine);
      const after = await credentialTrace(candidate, pooled, script, replay, engine);
      assert.equal(before[0].password?.username, "fixture");
      assert.equal(before[0].autofill?.id, 7);
      assert.equal(before[0].key, "https://b.test/");
      if (label === "live-page replay and current answers") assert.equal(before.at(-1).routes.length, 2);
      if (label === "later renderer report already committed") assert.equal(before[2].routes.length, 0);
      assert.deepEqual(after, before, pooled ? "pooled event and answer route" : "inline event and answer route");
    }
  });
}

test("an autofill close clears only its own offer and a mismatched receipt never reaches the engine", async () => {
  for (const pooled of [true, false]) {
    const h = harness({ pooled, paired: true });
    const pool = pooled ? h.startPool() : null;
    const emit = (name, payload) => pool ? pool.emit(name, { ...h.identity, contextRevision: 0, payload }) : h.emit(name, payload, { ...h.identity, kind: "reserved" });
    if (pool) emit("onPageCreated", { engine: "chromium", seq: 1 });
    emit("onNavigationChange", navigation("https://b.test/"));
    emit("onAutofillPrompt", { receipt: "A1", presentation: "1", kind: "saveAddress", lines: [] });
    h.hold.flush();
    await settle();
    assert.equal(h.page.autofillPrompt?.receipt, "A1");
    emit("onAutofillPrompt", { receipt: "A0", closed: true });
    h.hold.flush();
    await settle();
    assert.equal(h.page.autofillPrompt?.receipt, "A1", "another offer's close cleared the current one");
    assert.equal(await h.answers["pane.autofill"]("w", "t", "accept", "A0", "9"), "rejected");
    assert.equal(await h.answers["pane.autofill"]("w", "t", "accept", "", ""), "rejected");
    await settle();
    assert.deepEqual(h.nativeAnswers, [], "a mismatched receipt reached the engine");
    assert.equal(h.page.autofillPrompt?.receipt, "A1");
    emit("onAutofillPrompt", { id: 2, kind: "saveAddress", lines: [] });
    h.hold.flush();
    await settle();
    assert.equal(h.page.autofillPrompt?.receipt, "A1", "an offer without a receipt replaced the current one");
    emit("onAutofillPrompt", { receipt: "A1", closed: true });
    h.hold.flush();
    await settle();
    assert.equal(h.page.autofillPrompt, null);
    pool?.stop();
  }
});

test("a password retirement clears only its own offer and a mismatched receipt never reaches the engine", async () => {
  for (const pooled of [true, false]) {
    const h = harness({ pooled, paired: true });
    const pool = pooled ? h.startPool() : null;
    const emit = (name, payload) => pool ? pool.emit(name, { ...h.identity, contextRevision: 0, payload }) : h.emit(name, payload, { ...h.identity, kind: "reserved" });
    if (pool) emit("onPageCreated", { engine: "chromium", seq: 1 });
    emit("onNavigationChange", navigation("https://b.test/"));
    emit("onPasswordPrompt", { state: "save", origin: "https://b.test/", username: "fixture", receipt: "R1", presentation: "1" });
    h.hold.flush();
    await settle();
    assert.equal(h.page.passwordPrompt?.receipt, "R1");
    emit("onPasswordPrompt", { state: "retired", receipt: "R0" });
    h.hold.flush();
    await settle();
    assert.equal(h.page.passwordPrompt?.receipt, "R1", "another offer's retirement cleared the current one");
    assert.equal(await h.answers["pane.password"]("w", "t", "save", "fixture", "R0", "9"), "rejected");
    assert.equal(await h.answers["pane.password"]("w", "t", "save", "fixture", "", ""), "rejected");
    await settle();
    assert.deepEqual(h.nativeAnswers, [], "a mismatched receipt reached the engine");
    assert.equal(h.page.passwordPrompt?.receipt, "R1");
    emit("onPasswordPrompt", { state: "save", origin: "https://b.test/", username: "fixture" });
    h.hold.flush();
    await settle();
    assert.equal(h.page.passwordPrompt, null, "an offer without a receipt was shown");
    emit("onPasswordPrompt", { state: "save", origin: "https://b.test/", username: "fixture", receipt: "R2", presentation: "2" });
    emit("onPasswordPrompt", { state: "retired", receipt: "R2" });
    h.hold.flush();
    await settle();
    assert.equal(h.page.passwordPrompt, null);
    pool?.stop();
  }
});
