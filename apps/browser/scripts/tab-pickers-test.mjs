import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { fixturePage } from "../../../scripts/lib/fixture-html.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error(`usage: node tab-pickers-test.mjs <Debug Solara.app> [--keep-data]

Search Tabs and the Ctrl-Tab switcher in the native shell: search opens focused, typing and Return select the
highlighted match, Down selects the next match, a row click selects its tab, and closed rows restore tabs.
Escape and outside clicks close search without switching, and Escape restores focus. The switcher waits for
its delay, shows the store's rows, and commits row presses with both delayed and immediate mouse-up.`);
  process.exit(2);
}
const keep = args.includes("--keep-data");

const scratch = mkdtempSync(join(tmpdir(), "ac-tab-pickers-"));
const rep = reporter(join(scratch, "tab-pickers-test.log"), { name: "tab-pickers-test" });

const PAGES = { a: "Inbox Mail", b: "Docs Editor", c: "News Today", d: "Daily Notes", e: "Recipe Box" };
const server = createServer((req, res) => {
  res.writeHead(200, { "content-type": "text/html" });
  res.end(fixturePage(req.url.slice(1), { title: PAGES[req.url.slice(1)] ?? "?" }));
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const url = (id) => `http://127.0.0.1:${server.address().port}/${id}`;
const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: Object.entries(PAGES).map(([id]) => ({ id, url: url(id) })),
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
});

const KEYS = { down: ["", 125], enter: ["\r", 36], escape: ["\u001b", 53] };
let app = null;
const fixtureAction = (action, args = {}) => app.probe("tabs.picker", { action, windowId: "w1", ...args });
const native = () => fixtureAction("state");
const key = (key, keyCode = 0) => fixtureAction("key", { key, keyCode });
const press = (name) => key(...KEYS[name]);
const type = async (text) => {
  for (const ch of text) {
    await key(ch);
    await sleep(40);
  }
};
const click = async (x, y, gap) => {
  await app.probe("sidebar.driver", { action: "mouse", windowId: "w1", event: "moved", x, y, count: 1 });
  await sleep(60);
  await fixtureAction("click", { x, y, gap });
};
const workspace = () => app.probe("workspace.commands", { action: "state" });
const active = async () => (await workspace()).windows.w1.activeTabIds.default;
const activate = (tabId) => app.probe("window.fixture", { action: "activate", windowId: "w1", tabId });
const until = async (what, body, ms = 8000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    last = await body().catch((e) => ({ error: String(e.message ?? e) }));
    if (last && !last.error) return last;
    await sleep(100);
  }
  throw new Error(`${what}: never true (last ${JSON.stringify(last)})`);
};
const untilSnapshot = async (what, accept, ms = 5000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    last = await app.snapshot({ windowId: "w1" }).catch((error) => ({ error: error.message }));
    if (!last.error && last.consistent && accept(last)) return last;
    await sleep(100);
  }
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};

try {
  app = await launch(resolve(appArg), {
    data: join(scratch, "data"), fresh: true, session: fixture, onboarded: true, probe: true,
    env: { SOLARA_NATIVE_SHELL: "1", SOLARA_NATIVE_WINDOW_LAYOUT: process.env.SOLARA_NATIVE_WINDOW_LAYOUT ?? "1" },
  });
  await app.waitForSnapshot({ windowId: "w1" }, (s) => s.windows.some((w) => w.visible && w.chromeWindowNumber));
  for (const id of ["b", "c", "d", "e", "a"]) {
    await activate(id);
    await until(`${id} loaded`, async () => {
      const tab = (await workspace()).tabs[id];
      return tab.title === PAGES[id] && !tab.loading;
    }, 10000);
  }
  const openSearch = async () => {
    await fixtureAction("searchTabs");
    return until("the native search panel", async () => {
      const { search } = await native();
      return search?.typing && search;
    }, 4000);
  };
  const searchClosed = () => until("search closes", async () => !(await native()).search, 3000);
  const selected = async () => {
    const { search } = await native();
    return search.rows[search.selected];
  };
  const verifySelection = async (expected, what) => {
    const id = await active();
    if (expected !== `tab:${id}`) throw new Error(`selected ${id}, expected ${expected}`);
    await untilSnapshot(what, (state) => state.windows[0]?.selectedTabId === id);
    return id;
  };

  await rep.check("native-search-opens", async () => {
    const panel = await openSearch();
    if (panel.frame[1] !== 56 || panel.frame[2] !== 560 || panel.frame[3] <= 0) throw new Error(`frame ${panel.frame}`);
    if (panel.rows.filter((r) => r.startsWith("tab:")).length !== 5 || panel.selected !== 0 || panel.query !== "") throw new Error(JSON.stringify(panel));
    await press("escape");
    await searchClosed();
    return panel.frame;
  });

  await rep.check("native-search-type-enter", async () => {
    await openSearch();
    await type("no");
    await sleep(300);
    const panel = (await native()).search;
    if (panel.query !== "no" || !panel.rows.length) throw new Error(JSON.stringify(panel));
    const expected = await selected();
    await press("enter");
    await searchClosed();
    return verifySelection(expected, "first search selection");
  });

  await rep.check("native-search-down-enter", async () => {
    await activate("a");
    await sleep(200);
    await openSearch();
    await type("no");
    await sleep(200);
    const first = await selected();
    await press("down");
    await sleep(100);
    const panel = (await native()).search;
    const expected = await selected();
    if (panel.selected !== 1 || expected === first) throw new Error(JSON.stringify(panel));
    await press("enter");
    await searchClosed();
    return verifySelection(expected, "second search selection");
  });

  await rep.check("native-search-row-click", async () => {
    const panel = await openSearch();
    const [x, y, w] = panel.frame;
    const expected = panel.rows[1];
    await click(Math.round(x + w / 2), Math.round(y + 50 + 1 + 6 + 21.5 + 36 + 18), 60);
    await searchClosed();
    return verifySelection(expected, "clicked search selection");
  });

  await rep.check("native-search-escape", async () => {
    const before = await active();
    await app.probe("layout.fixture", { action: "focusPage", windowId: "w1", tabId: before });
    const focused = await until("page focus", async () => {
      const { responder } = await native();
      return responder !== "window" && responder !== "none" && responder;
    });
    await openSearch();
    await type("re");
    await press("escape");
    await searchClosed();
    if ((await active()) !== before) throw new Error("Escape switched tabs");
    const after = (await native()).responder;
    if (after !== focused || after === "window") throw new Error(`focus went to ${after}, was on ${focused}`);
    return after;
  });

  await rep.check("native-search-click-away", async () => {
    const before = await active();
    const panel = await openSearch();
    const [x, y, w, h] = panel.frame;
    await click(Math.round(x + w / 2), Math.round(y + h + 120), 60);
    await searchClosed();
    if ((await active()) !== before) throw new Error("the click switched tabs");
    return true;
  });

  await rep.check("native-search-restores-closed", async () => {
    await app.probe("page.driver", { action: "closeTab", windowId: "w1", tabId: "e" });
    await until("e closes", async () => !(await workspace()).tabs.e, 3000);
    const panel = await openSearch();
    if (!panel.rows.some((r) => r.startsWith("closed:"))) throw new Error(`no closed row in ${panel.rows}`);
    await type("recipe");
    await sleep(200);
    const match = (await native()).search;
    if (!match.rows[0]?.startsWith("closed:")) throw new Error(`rows ${match.rows}`);
    await press("enter");
    await searchClosed();
    return until("Recipe Box comes back", async () => {
      const s = await workspace();
      const t = Object.values(s.tabs).find((t) => t.url.endsWith("/e"));
      return t && s.windows.w1.activeTabIds.default === t.id && t.id;
    }, 5000);
  });

  for (const [round, gap] of [80, 0, 0, 0, 0, 0, 0, 0, 0, 0].entries()) {
    await rep.check(`native-switcher-click-${round}-${gap}ms`, async () => {
      const early = await fixtureAction("tabSwitcher");
      if (early.switcher || early.command) throw new Error("visible before its delay");
      const s = await until("the switcher shows", async () => (await native()).command, 2000);
      const panel = await until("the native switcher", async () => {
        const { switcher } = await native();
        return switcher?.ids.length && switcher;
      }, 2000);
      const frame = panel.frame;
      if (JSON.stringify(panel.ids) !== JSON.stringify(s.ids) || panel.index !== s.index) throw new Error(`native ${JSON.stringify(panel)}, store ${JSON.stringify(s)}`);
      if (frame[2] !== 400 || frame[1] < 40 || frame[3] < s.ids.length * 40) throw new Error(`frame ${frame}`);
      const target = 2;
      const rowY = Math.round(frame[1] + frame[3] - 8 - s.ids.length * 40 + target * 40 + 20);
      await click(Math.round(frame[0] + frame[2] / 2), rowY, gap);
      await until("the switcher closes", async () => !(await native()).switcher, 2000);
      await sleep(200);
      const now = await active();
      if (now !== s.ids[target]) throw new Error(`active ${now}, clicked ${s.ids[target]} in ${s.ids}`);
      await untilSnapshot("switcher selection", (state) => state.windows[0]?.selectedTabId === now);
      return { frame, ids: s.ids, picked: now };
    });
  }
  await rep.check("native-command-ownership", async () => {
    if ((await app.probe("storeUnavailable.state")).reactNativeStarted !== false) throw new Error("React Native started");
    return true;
  });
} catch (e) {
  rep.record("run", { error: e });
} finally {
  await app?.quit().catch(() => {});
  server.close();
  if (!keep && rep.disposable) rmSync(scratch, { recursive: true, force: true });
}
const failed = rep.results.filter((r) => !r.ok);
console.log(`${rep.results.length - failed.length}/${rep.results.length} passed${failed.length ? `; log ${rep.logFile}` : ""}`);
process.exit(failed.length ? 1 : 0);
