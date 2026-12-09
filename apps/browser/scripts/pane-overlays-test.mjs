import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { fixturePage } from "../../../scripts/lib/fixture-html.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error(`usage: node pane-overlays-test.mjs <Debug Solara.app> [--keep-data]

PaneOverlays, the per-pane overlay slots over the shell's card (SOLARA_NATIVE_SHELL=1, SOLARA_NATIVE_PAGES_POOL=1).
A two-pane split gives each pane a visible slot over its page area, below its pane toolbar, matching
SplitPanesView's page frame. A fullscreen page in the split covers the other pane in SplitPanesView, which stays shown
underneath so its page keeps running, and hides its slot, while the fullscreen pane's slot fills the card; leaving
fullscreen uncovers both. Separating the split leaves one slot for the active tab. Fullscreen is set through the page
state, not the Fullscreen API, so the hidden instance never takes a Space.`);
  process.exit(2);
}
const keep = args.includes("--keep-data");
if (keep) process.env.AC_KEEP_DATA = "1";
const scratch = mkdtempSync(join(tmpdir(), "ac-pane-overlays-"));
const rep = reporter(join(scratch, "pane-overlays-test.log"), { name: "pane-overlays-test" });

const server = createServer((req, res) => {
  res.writeHead(200, { "content-type": "text/html" });
  res.end(fixturePage(req.url.slice(1)));
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const url = (n) => `http://127.0.0.1:${server.address().port}/${n}`;
const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [{ id: "a", url: url("one"), title: "Loading first fixture" },
    { id: "b", url: url("two"), title: "Loading second fixture" }],
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
});

let app = null;
const inspect = (action, args = {}) => app.probe("page.inspect", { action, windowId: "w1", ...args });
const untilSnapshot = async (what, accept, ms = 5000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    last = await app.snapshot({ windowId: "w1" }).catch((error) => ({ error: error.message }));
    if (!last.error && accept(last)) return last;
    await sleep(100);
  }
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};
const splitFrom = (state) => state.windows.find((window) => window.id === "w1")?.split;
const near = (a, b) => a && b && a.length === b.length && a.every((v, i) => Math.abs(v - b[i]) <= 0.5);
const shown = (s, id) => s.overlays && s.overlays[id] && !s.overlays[id].hidden;
const hidden = (s, id) => !s.overlays || !s.overlays[id] || s.overlays[id].hidden;

try {
  app = await launch(resolve(appArg), {
    data: join(scratch, "data"), fresh: true, session: fixture, onboarded: true, probe: true,
    env: { SOLARA_NATIVE_SHELL: "1", SOLARA_NATIVE_PAGES_POOL: "1" },
    ready: false,
  });
  await untilSnapshot("page ONE", (state) => state.tabs?.some((tab) => tab.id === "a" && tab.title === "ONE"), 15000);
  await inspect("split", { tabs: ["a", "b"] });
  const readSplit = async (label, accept) => splitFrom(await untilSnapshot(label, (state) => state.consistent && accept(splitFrom(state) ?? {})));

  await rep.check("split-slots-over-page-areas", async () => {
    const split = await readSplit("two native slots", (value) => ["a", "b"].every((id) => shown(value, id) && value.leaves?.[id]));
    for (const id of ["a", "b"]) if (!near(split.overlays[id].window, split.leaves[id].window)) {
      throw new Error(`${id}: slot ${split.overlays[id].window}, page ${split.leaves[id].window}`);
    }
    return { a: split.overlays.a.window, b: split.overlays.b.window };
  });

  await rep.check("fullscreen-hides-the-other-slot", async () => {
    await untilSnapshot("page TWO reports its title", (state) =>
      state.tabs?.some((tab) => tab.id === "b" && tab.title === "TWO"), 15000);
    if (!(await inspect("fullscreen", { tabId: "b", entered: true })).accepted) throw new Error("fullscreen fact rejected");
    const state = await untilSnapshot("b fullscreen", (value) => {
      const split = splitFrom(value);
      return value.consistent && split?.leaves?.a?.covered && shown(split, "b") && hidden(split, "a");
    });
    const full = splitFrom(state);
    const card = state.windows.find(({ id }) => id === "w1").shell.card;
    if (full.leaves.a.hidden || full.leaves.b.hidden || full.leaves.b.covered) throw new Error(`native fullscreen ${JSON.stringify(full)}`);
    if (!near(full.overlays.b.window.slice(2), card.slice(2))) throw new Error(`fullscreen slot ${full.overlays.b.window}, card ${card}`);
    return { a: full.overlays.a, b: full.overlays.b.window };
  });

  await rep.check("leaving-fullscreen-shows-both", async () => {
    if (!(await inspect("fullscreen", { tabId: "b", entered: false })).accepted) throw new Error("fullscreen exit rejected");
    const split = await readSplit("both slots restored", (value) => ["a", "b"].every((id) =>
      shown(value, id) && value.leaves?.[id] && !value.leaves[id].hidden && !value.leaves[id].covered));
    for (const id of ["a", "b"]) if (!near(split.overlays[id].window, split.leaves[id].window)) {
      throw new Error(`${id}: restored slot ${split.overlays[id].window}, page ${split.leaves[id].window}`);
    }
    return true;
  });

  await rep.check("separated-leaves-one-slot", async () => {
    await inspect("separate");
    const split = await readSplit("one native slot", (value) => shown(value, "a") && hidden(value, "b"));
    return Object.keys(split.overlays);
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
