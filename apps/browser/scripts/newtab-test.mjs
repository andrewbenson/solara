#!/usr/bin/env node
import { pageProbe } from "../../../scripts/lib/page-probe.mjs";
import assert from "node:assert/strict";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { isDeepStrictEqual } from "node:util";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const HELP = `Checks the native New Tab hero in one hidden fixture instance.

  node apps/browser/scripts/newtab-test.mjs <Debug Solara.app> [--keep-data] [--placement=top|bottom|below-current]

Checks placeholder creation, repeat and discard, placement, first-edit settlement, initial focus with
an in-process key dispatch, per-tab text and selection after remount,
two-window/profile isolation, and Enter navigation in place. Uses loopback pages, disables remote
suggestions, and cross-checks the JS driver against the native model items, field editor and
native app snapshot. Teardown has a separate 10-second deadline. It does not verify SwiftUI row rendering or accessibility exposure. Defaults AC_UITEST_WAIT to 0; an occupied UI gate fails fast.
Requires native observationVersion 2 hooks (mounted, fieldAttached, listAway and editor state).
An explicit placement changes both settings after launch; the default exercises the launch settings.
Retains before/after Enter state and failed hero observation samples in hero-observations.json.`;
const args = process.argv.slice(2);
if (args.includes("--help") || args.includes("-h")) {
  console.log(HELP);
  process.exit(0);
}
const appArg = args.find((arg) => !arg.startsWith("--"));
const placementArgs = args.filter((arg) => arg.startsWith("--placement="));
const placement = placementArgs[0]?.slice("--placement=".length) ?? null;
const placements = new Map([["top", ["top", "top"]], ["bottom", ["bottom", "bottom"]], ["below-current", ["nextToCurrent", "bottom"]]]);
if (!appArg || placementArgs.length > 1 || (placement !== null && !placements.has(placement)) || args.some((arg) => arg.startsWith("--") && arg !== "--keep-data" && !arg.startsWith("--placement="))) {
  console.error(HELP);
  process.exit(2);
}
const appPath = resolve(appArg);
assert.ok(!appPath.startsWith("/Applications/") && !appPath.includes("/build-vista/"), "pass an isolated Debug build");
const keep = args.includes("--keep-data");
if (keep) process.env.AC_KEEP_DATA = "1";
process.env.AC_UITEST_WAIT ??= "0";
const scratch = mkdtempSync(join(tmpdir(), "ac-newtab-"));
const data = join(scratch, "data");
const rep = reporter(join(scratch, "newtab-test.log"), { name: "newtab-test" });
const observationsFile = join(scratch, "hero-observations.json");
const diagnostics = [];
const retainObservation = (entry) => {
  diagnostics.push(entry);
  writeFileSync(observationsFile, JSON.stringify(diagnostics, null, 2));
};
let app = null;
let launching = null;
let cleaning = null;
let stopping = false;
let failed = false;
let watchdog = null;
const server = createServer((req, res) => {
  const title = req.url === "/aster" ? "Fixture Aster" : req.url === "/beryl" ? "Fixture Beryl" : "Entered in place";
  res.writeHead(200, { "content-type": "text/html", "cache-control": "no-store" });
  res.end(`<!doctype html><title>${title}</title><link rel="icon" href="data:,"><body>${title}</body>`);
});
const cleanup = () => cleaning ??= (async () => {
  const deadline = setTimeout(() => {
    rep.record("cleanup deadline", { error: new Error("newtab-test cleanup exceeded 10 seconds") });
    process.exit(1);
  }, 10_000);
  try {
    const closed = server.listening ? new Promise((done) => server.close(done)) : Promise.resolve();
    server.closeAllConnections();
    try {
      const owned = app ?? await launching?.catch(() => null);
      if (owned) await owned.quit({ graceful: false });
    } finally {
      await closed;
    }
  } finally {
    clearTimeout(deadline);
    clearTimeout(watchdog);
  }
})();
const stop = async (code, reason) => {
  stopping = true;
  failed = true;
  process.exitCode = code;
  console.error(reason);
  try { await cleanup(); } catch (error) { rep.record("cleanup", { error }); }
  process.exit(code);
};
for (const [signal, code] of [["SIGINT", 130], ["SIGTERM", 143], ["SIGHUP", 129]]) {
  process.once(signal, () => void stop(code, `newtab-test received ${signal}`));
}
watchdog = setTimeout(() => void stop(1, "newtab-test exceeded 100 seconds"), 100_000);
const workspace = () => app.probe("settings.workspace", { action: "state" });
const drive = (action, args = {}) => {
  assert.ok(!stopping, "test is stopping");
  return app.probe("driver.b", { action, windowId: "w1", ...args });
};
const hero = (windowId, tabId, operation = "state", text) => drive("bar", { operation, windowId, tabId, text });
const keyPress = (press) => drive("keyPress", { press });
const inventory = async () => {
  const s = await workspace();
  return { ids: Object.keys(s.tabs).sort(), closed: s.closedTabs.map((t) => t.id) };
};
const placeholder = async (accept) => {
  const s = await workspace();
  const id = s.windows.w1.activeTabIds.default;
  return id && accept(id, s.tabs[id]) ? id : null;
};
const until = async (what, sample, accept, ms = 4500) => {
  const end = Date.now() + ms;
  let last;
  do {
    if (!app.stillOwned()) throw new Error(`instance exited while waiting for ${what}`);
    if (end - Date.now() < 1000) break;
    last = await sample(end);
    if (Date.now() < end && await accept(last, end) && Date.now() < end) return last;
    await sleep(80);
  } while (Date.now() < end);
  throw new Error(`${what}: ${JSON.stringify(last)}`);
};
const chromeTab = async (tabId) => (await drive("tabStrips")).strips.flatMap((strip) => strip.tabs).find((tab) => tab.key === tabId) ?? null;
const view = async (w, t, end) => {
  if (end - Date.now() < 1000) return null;
  const native = await hero(w, t);
  return native.mounted ? { native } : null;
};
const snapshot = (what, accept) => until(what, () => app.snapshot({}, { timeout: 1000 }), (state, end) => state.consistent && accept(state, end));
const checkedView = async (w, t, text, { focused = true, title = null, absentTitle = null } = {}) => {
  const mismatches = (state) => {
    if (!state?.native) return ["native hero missing"];
    const n = state.native;
    assert.equal(n.observationVersion, 2, "rebuild with observationVersion 2 native hooks");
    const failures = [];
    if (n.typed !== text) failures.push("typed");
    if (!n.mounted) failures.push("mounted");
    if (!n.fieldAttached) failures.push("field attached");
    if (n.listAway !== false) failures.push("list away");
    if (!Array.isArray(n.items)) failures.push("native items missing");
    if (n.windowId !== w || n.tabId !== t || n.profileId !== (w === "w1" ? "default" : "work") || n.variant !== "hero") failures.push("native identity");
    if (focused && n.focused !== true) failures.push("field focus");
    if (focused && n.fieldValue !== n.value) failures.push("field value");
    if (focused && !isDeepStrictEqual(n.fieldSelection, n.selection)) failures.push("field selection");
    if (!n.nativeActions) failures.push("native actions");
    if (title && (!Array.isArray(n.items) || !n.items.some((item) => item.title === title))) failures.push("expected title missing");
    if (absentTitle && Array.isArray(n.items) && n.items.some((item) => item.title === absentTitle)) failures.push("other profile title");
    return failures;
  };
  let found;
  const observations = [];
  let failures = ["no observation"];
  try {
    await until(`${w} native hero, selection and focus`, () => app.snapshot({}, { timeout: 1000 }), async (state, end) => {
      found = await view(w, t, end);
      failures = mismatches(found);
      if (!state.consistent) failures.push("snapshot inconsistent");
      const window = state.windows.find((entry) => entry.id === w);
      if (!window || window.selectedTabId !== t) failures.push(`selected tab ${window?.selectedTabId ?? "missing"}`);
      if (focused && !/NSTextView|NSTextField|FieldEditor|TextField/.test(window?.firstResponder ?? "")) failures.push(`first responder ${window?.firstResponder ?? "missing"}`);
      observations.push({ at: Date.now(), failures, hero: found, snapshot: state });
      return failures.length === 0;
    });
  } catch (error) {
    const evidence = { windowId: w, tabId: t, expected: { text, focused, title, absentTitle }, observations };
    retainObservation({ stage: "failed hero check", ...evidence });
    rep.log("hero check observations", evidence);
    rep.log("hero wait error", error);
    rep.say("Hero diagnostics:", observationsFile);
    throw new Error(`${w}/${t} native hero: ${failures.join(", ")}`, { cause: error });
  }
  return found.native;
};
const observeEnter = async (stage) => {
  const state = await workspace();
  state.heroes = await Promise.all([hero("w1", "a"), hero("w2", "b")]);
  const evidence = { stage, placement, at: Date.now(), state, snapshot: await app.snapshot({}, { timeout: 1000 }) };
  retainObservation(evidence);
  rep.log("Enter observation", evidence);
};
const editorKey = async (key, keyCode, modifiers = []) => {
  const press = await keyPress({ key, keyCode, modifiers, send: true, asKey: true, wait: 30 });
  assert.ok(!press?.error, JSON.stringify(press));
  assert.equal(press.handledBy, "sent");
  assert.match(press.firstResponder, /NSTextView|FieldEditor/);
};
const type = async (w, t, text) => {
  await hero(w, t, "clear");
  await checkedView(w, t, "");
  await hero(w, t, "type", text);
  return checkedView(w, t, text);
};
const activate = async (w, t) => {
  await pageProbe(app).activate(w, t);
  await until(`${w}/${t} mounted`, () => hero(w, t), (value) => value.mounted);
  await snapshot(`${w}/${t} selected`, (state) => state.windows.some((entry) => entry.id === w && entry.selectedTabId === t));
};
const check = async (name, body) => {
  if (!(await rep.check(name, body))) throw new Error(`stopping after ${name}`);
};

try {
  await new Promise((done, reject) => { server.once("error", reject); server.listen(0, "127.0.0.1", done); });
  const base = `http://127.0.0.1:${server.address().port}`;
  const fixture = session({
    profiles: ["Personal", "Work"],
    windows: [
      { id: "w1", profileId: "default", frame: [80, 80, 1100, 800], activeTabIds: { default: "a" } },
      { id: "w2", profileId: "work", frame: [100, 100, 1100, 800], activeTabIds: { work: "b" } },
    ],
    tabs: [
      { id: "a", windowId: "w1", url: "", title: "" },
      { id: "c", windowId: "w1", url: "", title: "" },
      { id: "pa", windowId: "w1", url: `${base}/aster`, title: "Fixture Aster" },
      { id: "b", windowId: "w2", url: "", title: "" },
      { id: "pb", windowId: "w2", url: `${base}/beryl`, title: "Fixture Beryl" },
    ],
    settings: { newTabOpens: "page", addressBar: "toolbar", commandBarPlacement: "field", searchSuggestions: false, warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
  });
  launching = launch(appPath, { data, fresh: true, onboarded: true, probe: true, session: fixture, files: { "bench-offline": "" },
    env: { SOLARA_NATIVE_SHELL: "1", SOLARA_NATIVE_NEWTAB: "1", SOLARA_NATIVE_OMNIBOX: "1" },
    ready: false, startTimeout: 20_000 });
  app = await launching;
  assert.ok(!stopping, "launch interrupted");
  await pageProbe(app).waitForWindows("w1", "w2");
  if (placement !== null) {
    const [newTabPosition, newTabButtonPosition] = placements.get(placement);
    const settings = { newTabPosition, newTabButtonPosition };
    await drive("newTabPlacement", settings);
    await until("explicit placement applied after launch", workspace, (s) => Object.entries(settings).every(([k, v]) => s.settings[k] === v));
  }

  await check("Cmd-T opens a fresh hero with its native field focused", async () => {
    await pageProbe(app).activate("w1", "pa");
    await snapshot("page selected before Cmd-T", (state) => state.windows.some((w) => w.id === "w1" && w.selectedTabId === "pa"));
    const ids = (await inventory()).ids;
    const press = await keyPress({ key: "t", keyCode: 17, modifiers: ["command"] });
    assert.ok(!press?.error, JSON.stringify(press));
    const opened = await until("fresh tab selected", () => placeholder((id, tab) => !ids.includes(id) && tab?.url === ""), Boolean);
    await checkedView("w1", opened, "");
    assert.equal((await workspace()).tabs[opened]?.newTabPlaceholder, true, "Cmd-T selects an untouched placeholder");
    const live = await until("the untouched placeholder is a real Chrome tab", () => chromeTab(opened), (tab) => !!tab?.browser);
    const order = (await workspace()).windows.w1.tabIds;
    const position = (await workspace()).settings.newTabPosition;
    if (position === "top") assert.equal(order[0], opened, "placeholder keeps the top insertion slot");
    else if (position === "nextToCurrent") assert.equal(order[order.indexOf("pa") + 1], opened, "placeholder follows the current tab");
    else assert.equal(order.at(-1), opened, "placeholder keeps the bottom insertion slot");
    await drive("typeKeys", { text: "opened by command" });
    await checkedView("w1", opened, "opened by command");
    assert.notEqual((await workspace()).tabs[opened]?.newTabPlaceholder, true, "typing settles the same tab before navigation");
    assert.equal((await chromeTab(opened))?.browser, live.browser, "typing retains the same Chrome tab");
    assert.equal((await inventory()).ids.length, ids.length + 1);
    await pageProbe(app).closeTab("w1", opened);
    await pageProbe(app).activate("w1", "a");
    await checkedView("w1", "a", "");
    return { opened, keyRoute: press.handledBy };
  });

  await check("switching away discards an untouched placeholder without adding a reopen entry", async () => {
    await pageProbe(app).activate("w1", "pa");
    const before = await inventory();
    const opened = (await drive("placeholder")).id;
    await checkedView("w1", opened, "");
    await until("the discard fixture has a real Chrome tab", () => chromeTab(opened), (tab) => !!tab?.browser);
    await pageProbe(app).activate("w1", "pa");
    await snapshot("untouched placeholder discarded", (state) => !state.tabs.some((tab) => tab.id === opened) && state.windows.some((window) => window.id === "w1" && window.selectedTabId === "pa"));
    const after = await inventory();
    assert.deepEqual(after, before);
    await until("discard closes the real Chrome tab", () => chromeTab(opened), (tab) => tab === null);
    await activate("w1", "a");
    return { discarded: opened, closed: after.closed };
  });

  await check("a repeated Cmd-T settles the old empty tab and selects a fresh placeholder", async () => {
    await pageProbe(app).activate("w1", "pa");
    const first = (await drive("placeholder")).id;
    await checkedView("w1", first, "");
    await keyPress({ key: "t", keyCode: 17, modifiers: ["command"] });
    const second = await until("second placeholder selected", () => placeholder((id, tab) => id !== first && tab?.newTabPlaceholder === true), Boolean);
    await checkedView("w1", second, "");
    const retained = (await workspace()).tabs[first];
    assert.ok(retained, "the first empty tab stays in the list");
    assert.equal(retained.url, "");
    assert.notEqual(retained.newTabPlaceholder, true);
    await pageProbe(app).activate("w1", "pa");
    await snapshot("only the fresh untouched placeholder discarded", (state) => state.tabs.some((tab) => tab.id === first) && !state.tabs.some((tab) => tab.id === second));
    await pageProbe(app).closeTab("w1", first);
    await pageProbe(app).activate("w1", "a");
    await checkedView("w1", "a", "");
    return { settled: first, discarded: second };
  });

  await check("opening New Tab focuses the native field and receives local key events", async () => {
    await checkedView("w1", "a", "");
    await checkedView("w2", "b", "");
    await drive("typeKeys", { text: "draft alpha" });
    const state = await checkedView("w1", "a", "draft alpha");
    assert.equal(state.completion, "");
    return { typed: state.typed, selection: state.selection };
  });

  await check("each New Tab saves its own text and selection across a real unmount and remount", async () => {
    const original = await hero("w1", "a", "selectAll");
    await editorKey("\uf702", 123, ["function"]);
    await editorKey("\uf703", 124, ["function"]);
    await editorKey("\uf703", 124, ["function"]);
    for (let i = 0; i < 5; i++) await editorKey("\uf703", 124, ["shift", "function"]);
    const before = await checkedView("w1", "a", "draft alpha");
    assert.deepEqual(before.selection, { start: 2, end: 7 });
    assert.deepEqual(before.fieldSelection, { start: 2, end: 7 });
    await activate("w1", "c");
    await until("a's hero unmounted", () => hero("w1", "a"), (value) => !value.mounted);
    await checkedView("w1", "c", "");
    await type("w1", "c", "draft gamma");
    await activate("w1", "a");
    const restored = await checkedView("w1", "a", "draft alpha");
    assert.deepEqual(restored.selection, { start: 2, end: 7 });
    assert.deepEqual(restored.fieldSelection, { start: 2, end: 7 });
    assert.ok(original.viewId && restored.viewId);
    assert.notEqual(restored.viewId, original.viewId, "new native view after remount");
    await activate("w1", "c");
    await checkedView("w1", "c", "draft gamma");
    return { a: restored.typed, c: "draft gamma", selection: restored.selection };
  });

  await check("two windows retain independent native hero edits", async () => {
    await type("w2", "b", "draft beta");
    await checkedView("w1", "c", "draft gamma");
    await checkedView("w2", "b", "draft beta");
    await activate("w1", "a");
    await checkedView("w1", "a", "draft alpha");
    await checkedView("w2", "b", "draft beta");
    const state = await snapshot("two profile windows", (value) => value.windows.some((w) => w.id === "w1" && w.profileId === "default") && value.windows.some((w) => w.id === "w2" && w.profileId === "work"));
    return state.windows.map(({ id, profileId, selectedTabId }) => ({ id, profileId, selectedTabId }));
  });

  await check("profile A and B result items remain isolated in the mounted native models", async () => {
    await type("w1", "a", "Fixture");
    const a = await checkedView("w1", "a", "Fixture", { title: "Fixture Aster", absentTitle: "Fixture Beryl" });
    assert.ok(a.items.some((item) => item.tabId === "pa"), "A offers its own open tab");
    assert.ok(a.items.every((item) => item.tabId !== "pb"), "B's open tab never reaches A");
    await type("w2", "b", "Fixture");
    const b = await checkedView("w2", "b", "Fixture", { title: "Fixture Beryl", absentTitle: "Fixture Aster" });
    assert.ok(b.items.some((item) => item.tabId === "pb"), "B offers its own open tab");
    assert.ok(b.items.every((item) => item.tabId !== "pa"), "A's open tab never reaches B");
    await checkedView("w1", "a", "Fixture", { title: "Fixture Aster", absentTitle: "Fixture Beryl" });
    return { a: a.items, b: b.items };
  });

  await check("Enter from the hero navigates its existing tab in place", async () => {
    const destination = `${base}/entered`;
    await type("w1", "a", destination);
    const before = (await inventory()).ids;
    await observeEnter("before");
    await keyPress({ key: "\r", keyCode: 36, modifiers: [], send: true, asKey: true, wait: 30 });
    await until("same tab navigated", workspace, (s) => s.tabs.a?.url === destination && s.windows.w1.activeTabIds.default === "a");
    assert.deepEqual((await inventory()).ids, before);
    await snapshot("native in-place navigation", (state) => state.tabs.some((t) => t.id === "a" && t.url === destination && t.profileId === "default") && state.windows.some((w) => w.id === "w1" && w.selectedTabId === "a" && w.tabIds.length === 3));
    await observeEnter("after in-place navigation");
    await checkedView("w2", "b", "Fixture", { title: "Fixture Beryl", absentTitle: "Fixture Aster" });
    const windows = (await app.snapshot({})).windows.filter(({ id }) => id === "w1" || id === "w2");
    assert.equal(windows.length, 2);
    const numbers = windows.map(({ chromeWindowNumber }) => chromeWindowNumber);
    assert.ok(numbers.every(Number.isInteger));
    assert.equal(new Set(numbers).size, 2);
    return { tabId: "a", url: destination, tabCount: before.length };
  });
} catch (error) {
  failed = true;
  rep.record("newtab-test aborted", { error });
} finally {
  try { await cleanup(); } catch (error) { failed = true; rep.record("cleanup", { error }); }
  if (!keep && !stopping && !failed && !rep.failed.length) rmSync(data, { recursive: true, force: true });
}
const passed = rep.summary();
process.exit(stopping ? process.exitCode || 1 : passed && !failed ? 0 : 1);
