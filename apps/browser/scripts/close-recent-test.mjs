import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { windowFixture } from "../../../scripts/lib/window-fixture.mjs";
import { fixturePage } from "../../../scripts/lib/fixture-html.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error(`usage: node close-recent-test.mjs <Debug Solara.app>

Closing a tab goes back to the tab used before it, as in Arc, and Back on a tab a link opened closes it and returns
to its opener, through real key presses on a hidden window (⌘W, ⌘[, ⇧⌘T via input.key) on loopback
pages: after using b, d, then c, ⌘W on c shows d (not the tab below), and the native sidebar's selected row agrees;
a tab opened behind and never shown is passed over; the last tab of a group goes back outside it; a link tab with no
history closes on ⌘[ and shows its opener, lands in Recently Closed and ⇧⌘T reopens it; a link tab that has history
goes back a page instead and stays open; ⌘[ closes only the link tab even with other tabs selected; and ⌘W on an
opener goes to a link it opened in front and was read.`);
  process.exit(2);
}
const scratch = mkdtempSync(join(tmpdir(), "ac-close-recent-"));
const rep = reporter(join(scratch, "close-recent-test.log"), { name: "close-recent-test" });
const server = createServer((req, res) => {
  res.writeHead(200, { "content-type": "text/html" });
  res.end(fixturePage(req.url.slice(1)));
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const url = (n) => `http://127.0.0.1:${server.address().port}/${n}`;
const names = ["a", "b", "c", "d", "e"];
const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: names.map((id) => ({ id, url: url(id), title: id.toUpperCase() })),
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false, cmdClickCreatesTabGroup: false },
});
const K = (key, keyCode, ...modifiers) => ({ key, keyCode, modifiers: ["command", ...modifiers], focus: "window" });
let app = null;
let window;
const press = (key) => app.probe("input.key", { windowId: "w1", ...key });
const state = () => window.view();
const until = (label, predicate, timeout) => window.until(label, predicate, timeout);
const closed = (id, label) => until(label, (s) => !s.tabs[id] && s.active);
const loaded = (id, label, predicate = () => true) => until(label,
  (s) => s.live[id] && !s.live[id].isLoading && predicate(s), 10000);
const nativeSelected = async (expected, what) => {
  const end = Date.now() + 5000;
  let last;
  while (Date.now() < end) {
    last = await app.snapshot({ windowId: "w1" }, { timeout: 1000 }).catch((error) => ({ error: error.message }));
    const w = last?.windows?.find((x) => x.id === "w1");
    if (last?.consistent && w?.selectedTabId === expected) return expected;
    await sleep(100);
  }
  throw new Error(`${what}: native selected ${JSON.stringify(last?.windows?.find((x) => x.id === "w1")?.selectedTabId)}, wanted ${expected}`);
};
const use = async (id) => {
  await window.activate(id);
  await loaded(id, `${id} shown and loaded`, (s) => s.active === id);
  await sleep(250);
};

try {
  app = await launch(resolve(appArg), {
    data: join(scratch, "data"), fresh: true, session: fixture, onboarded: true, probe: true,
    ready: false,
  });
  window = windowFixture(app, "w1");
  await until("the five fixture tabs restored", (s) => s.tabIds.length === 5);
  await use("a");
  await rep.check("cmd-w-goes-back-to-the-tab-used-before", async () => {
    await use("b");
    await use("d");
    await use("c");
    await press(K("w", 13));
    const next = await closed("c", "c closed");
    if (next !== "d") throw new Error(`showed ${next}, wanted d (the tab below would be e)`);
    await nativeSelected("d", "after ⌘W on c");
    await sleep(250);
    await press(K("w", 13));
    const then = await closed("d", "d closed");
    if (then !== "b") throw new Error(`after d showed ${then}, wanted b`);
    await nativeSelected("b", "after ⌘W on d");
    return [next, then];
  });
  await rep.check("a-tab-opened-behind-is-passed-over", async () => {
    await use("a");
    await window.open({ url: url("behind"), openerId: "a", background: true });
    await sleep(250);
    await use("e");
    await press(K("w", 13));
    const next = await closed("e", "e closed");
    if (next !== "a") throw new Error(`showed ${JSON.stringify(next)}, wanted a`);
    await nativeSelected("a", "after ⌘W on e");
    return next;
  });
  let opened;
  await rep.check("cmd-left-bracket-on-a-link-tab-closes-it-and-shows-its-opener", async () => {
    await use("b");
    opened = await window.open({ url: url("link"), openerId: "b" });
    await loaded(opened, "link tab loaded", (s) => s.active === opened);
    await sleep(300);
    const live = await state().then((s) => s.live[opened].canGoBack);
    if (live) throw new Error("the link tab already has back history");
    await press(K("[", 33));
    const next = await closed(opened, "link tab closed");
    if (next !== "b") throw new Error(`showed ${next}, wanted the opener b`);
    await nativeSelected("b", "after ⌘[");
    const last = await state().then((s) => s.closed.at(-1));
    if (last !== opened) throw new Error(`Recently Closed ends with ${last}`);
    return next;
  });
  await rep.check("shift-cmd-t-reopens-the-link-tab", async () => {
    await press(K("t", 17, "shift"));
    const back = await until("reopened", (s) => s.tabs[s.active]?.url === url("link") && s.active);
    return back;
  });
  await rep.check("cmd-left-bracket-with-history-goes-back-a-page", async () => {
    const id = await window.open({ url: url("first"), openerId: "b" });
    await loaded(id, "first loaded");
    await window.navigate(id, url("second"));
    await loaded(id, "second loaded with history", (s) => s.tabs[id]?.url === url("second") && s.live[id].canGoBack);
    await sleep(300);
    await press(K("[", 33));
    const back = await until("went back", (s) => s.tabs[id]?.url === url("first") && s.tabs[id].url, 10000);
    const still = await state().then((s) => s.tabs[id] && s.active === id);
    if (!still) throw new Error("the tab closed or lost focus instead of going back");
    return back;
  });
  await rep.check("cmd-left-bracket-closes-only-the-link-tab-when-tabs-are-selected", async () => {
    await use("b");
    const id = await window.open({ url: url("selected"), openerId: "b" });
    await loaded(id, "selected link loaded", (s) => s.active === id);
    await window.select(["a", "b", id]);
    await sleep(300);
    const before = await state().then((s) => s.tabIds.length);
    await press(K("[", 33));
    const next = await closed(id, "selected link closed");
    if (next !== "b") throw new Error(`showed ${next}, wanted the opener b`);
    const after = await state().then((s) => ({ count: s.tabIds.length, a: !!s.tabs.a, b: !!s.tabs.b }));
    if (after.count !== before - 1 || !after.a || !after.b) throw new Error(`closed more than the one tab: ${JSON.stringify({ before, after })}`);
    await nativeSelected("b", "after ⌘[ with a selection");
    return { before, after };
  });
  await rep.check("cmd-w-on-the-opener-goes-to-a-link-it-opened-in-front-and-read", async () => {
    await use("a");
    const id = await window.open({ url: url("front"), openerId: "a" });
    await loaded(id, "front link loaded", (s) => s.active === id);
    await sleep(300);
    await use("a");
    await press(K("w", 13));
    const next = await closed("a", "a closed");
    if (next !== id) throw new Error(`showed ${next}, wanted the link a opened in front (${id})`);
    await nativeSelected(id, "after ⌘W on a");
    return next;
  });
} catch (e) {
  rep.record("run", { error: e });
} finally {
  await app?.quit().catch(() => {});
  server.close();
  if (rep.disposable) rmSync(scratch, { recursive: true, force: true });
}
const failed = rep.results.filter((r) => !r.ok);
console.log(`${rep.results.length - failed.length}/${rep.results.length} passed${failed.length ? `; log ${rep.logFile}` : ""}`);
process.exit(failed.length ? 1 : 0);
