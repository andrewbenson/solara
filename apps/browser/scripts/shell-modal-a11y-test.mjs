import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { modalPage } from "../../../scripts/lib/fixture-html.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error(`usage: node shell-modal-a11y-test.mjs <Debug Solara.app> [--keep-data]

Checks which native shell layers AppKit exposes to accessibility at rest, with Peek or split panes open, and while
the command panel or Bookmark All Tabs dialog is active.`);
  process.exit(2);
}
const keep = args.includes("--keep-data");
const app = resolve(appArg);
const scratch = mkdtempSync(join(tmpdir(), "ac-shell-modal-a11y-"));
const rep = reporter(join(scratch, "shell-modal-a11y-test.log"), { name: "shell-modal-a11y-test" });
const server = createServer((req, res) => {
  res.writeHead(200, { "content-type": "text/html" });
  res.end(modalPage(req.url));
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const base = `http://127.0.0.1:${server.address().port}`;
const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [
    { id: "a", url: `${base}/a`, title: "A" },
    { id: "b", url: `${base}/b`, title: "B" },
  ],
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
});
const windowId = "w1";
const layersOf = (reach) => Object.keys(reach ?? {}).filter((name) =>
  !name.startsWith("outside:") && name !== "truncated" && name !== "unparented:NSAccessibilityRemoteUIElement").sort();

let instance;
try {
  instance = await launch(app, { data: join(scratch, "data"), fresh: true, session: fixture, onboarded: true, probe: true });
  const action = (name, args = {}) => instance.probe("layout.fixture", { action: name, windowId, ...args });
  await instance.waitForSnapshot({ windowId }, ({ tabs }) => tabs.some(({ id, title }) => id === "a" && title === "/a"));
  const read = () => instance.snapshot({ windowId });
  const first = (await read()).windows[0];
  const resting = ["card", "titlebar", ...(first.sidebarShell?.chrome ? ["sidebar"] : [])];
  const expectLayers = (name, trigger, expected) => rep.check(name, async () => {
    if (trigger) await trigger();
    const want = [...expected].sort();
    const deadline = Date.now() + 5000;
    let actual;
    do {
      const state = await read();
      actual = layersOf(state.windows[0]?.accessibilityLayers);
      if (state.consistent && JSON.stringify(actual) === JSON.stringify(want)) return actual;
      await sleep(100);
    } while (Date.now() < deadline);
    throw new Error(`reached ${JSON.stringify(actual)}, want ${JSON.stringify(want)}`);
  });

  await expectLayers("rest: the card is reachable", null, resting);
  await expectLayers("command panel: only the native overlay is reachable", () => action("openPanel"), ["overlay"]);
  await expectLayers("panel closed: the card is back", () => action("closePanel"), resting);
  await rep.check("one outside click selects another tab and closes the bar", async () => {
    const { frame } = await instance.probe("driver.b", { action: "sidebarFrame", windowId, tabId: "b" });
    if (!frame) throw new Error("missing sidebar row for tab b");
    const point = `${frame.x + frame.width / 2},${frame.y + frame.height / 2}`;
    const mouse = (event) => instance.probe("driver.b", { action: "fixtureWindow", windowId, command: `${event}:${point}` });
    const row = await mouse("hit");
    const before = await read();
    if (before.windows[0].selectedTabId !== "a") throw new Error("expected tab a before the click");
    await action("openPanel");
    await instance.waitForSnapshot({ windowId }, ({ windows }) => windows[0].omnibox?.focused);
    const click = await mouse("postClick");
    await instance.waitForSnapshot({ windowId }, ({ windows }) => windows[0].selectedTabId === "b" && !windows[0].panelOpen);
    if (click.result !== row.result) throw new Error(`expected ${row.result}, hit ${click.result}`);
  });
  await action("closePanel");
  await instance.probe("window.fixture", { action: "activate", windowId, tabId: "a" });
  await instance.waitForSnapshot({ windowId }, ({ windows }) => windows[0].selectedTabId === "a");
  await expectLayers("command panel above a page Peek", async () => {
    await action("openPeek", { tabId: "a", url: `${base}/peek` });
    await action("openPanel");
  }, ["overlay"]);
  await expectLayers("closing a modal while peeking leaves the Peek reachable", () => action("closePanel"), [...resting, "peek"]);
  await expectLayers("dismissing Peek restores source layers", () => action("closePeek"), resting);
  await expectLayers("split: the split panes are reachable", () =>
    instance.probe("page.inspect", { action: "split", windowId, tabs: ["a", "b"] }), resting);
  await expectLayers("split under the command panel: only the native bar", () => action("openPanel"), ["overlay"]);
  await expectLayers("split, panel closed: the panes are back", () => action("closePanel"), resting);
  await expectLayers("Bookmark All Tabs dialog: only the native overlay is reachable", () =>
    instance.probe("workspace.commands", { action: "menu", windowId, command: "bookmarkAllTabs", argument: null }), ["overlay"]);
} catch (e) {
  rep.record("run", { error: e });
} finally {
  await instance?.quit().catch(() => {});
  server.close();
  if (!keep && rep.disposable) rmSync(scratch, { recursive: true, force: true });
}
const failed = rep.results.filter((r) => !r.ok);
console.log(`${rep.results.length - failed.length}/${rep.results.length} passed${failed.length ? `; log ${rep.logFile}` : ""}`);
process.exit(failed.length ? 1 : 0);
