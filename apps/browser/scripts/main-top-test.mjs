import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session } from "../../../scripts/lib/instance.mjs";
import { fixturePage } from "../../../scripts/lib/fixture-html.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error(`usage: node main-top-test.mjs <Debug Solara.app> [--keep-data]

Checks native shell stacking, the mounted sidebar, a pooled page receiving click focus, and file, URL and text drop
targets on the page through native snapshots.`);
  process.exit(2);
}
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-main-top-"));
const rep = reporter(join(scratch, "main-top-test.log"), { name: "main-top-test" });
const WEB = /RenderWidgetHostViewCocoa|WebContentsViewCocoa|SolaraCoreWebView/;
const TYPES = ["public.file-url", "public.url", "public.utf8-plain-text"];

const server = createServer((req, res) => {
  res.writeHead(200, { "content-type": "text/html" });
  res.end(fixturePage(req.url.slice(1), { bodyStyle: "height:2000px" }));
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const url = (n) => `http://127.0.0.1:${server.address().port}/${n}`;
const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [{ id: "a", url: url("one"), title: "ONE" }, { id: "b", url: url("two"), title: "TWO" }],
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
});

let app;
const windowId = "w1";
const browser = (state) => state.windows.find(({ id }) => id === windowId);
const snapshot = (args = {}) => app.snapshot({ windowId, ...args });

try {
  app = await launch(resolve(appArg), {
    data: join(scratch, "data"), fresh: true, session: fixture, onboarded: true, probe: true,
  });
  const initial = await app.waitForSnapshot({ windowId }, (state) =>
    state.poolAvailable && browser(state)?.shell?.card && browser(state)?.sidebarShell?.chrome);
  const shell = browser(initial).shell;

  await rep.check("the native overlay is above the shell's page and sidebar layers", async () => {
    const order = shell.order.filter((name) => name !== "SolaraSettingsAdapter.NativeSwipeTarget");
    assert.equal(order.at(-1), "SolaraUI.ShellOverlayView");
    assert.equal(order.some((name) => /RCTRootView/.test(name)), false);
    assert.equal((await app.probe("storeUnavailable.state")).reactNativeStarted, false);
    return order;
  });

  await rep.check("the native sidebar column is up", async () => {
    const column = browser(await snapshot()).sidebarShell;
    assert.ok(column?.chrome && column.frame?.every(Number.isFinite));
    assert.equal(shell.contract.hostCounts.sidebar, 1);
    return column.frame;
  });

  await rep.check("a click on the pooled page reaches the web contents and focuses it", async () => {
    const [x, y] = shell.card;
    const hitPoint = [x + 200, y + 300];
    const click = await app.probe("input.click", { windowId, x: hitPoint[0], y: hitPoint[1], asKey: true });
    assert.match(String(click.hit), WEB);
    const focused = await app.waitForSnapshot({ windowId, hitPoint }, (state) => {
      const window = browser(state);
      return state.poolAvailable && window?.hitSlot && window.hitSlot !== "react" &&
        WEB.test(String(window.hitView)) && WEB.test(String(window.firstResponder));
    });
    return { hit: browser(focused).hitView, slot: browser(focused).hitSlot, responder: browser(focused).firstResponder };
  });

  await rep.check("file, URL and text drops on the page reach the web contents", async () => {
    const [x, y, width, height] = shell.card;
    const at = [Math.round(x + width / 2), Math.round(y + height * 0.6)];
    const requested = TYPES.map((type) => ({ x: at[0], y: at[1], type }));
    const state = await app.waitForSnapshot({ windowId, dropTargets: requested }, (value) =>
      browser(value)?.dropTargets?.length === TYPES.length);
    const seen = browser(state).dropTargets;
    for (const type of TYPES) {
      const target = seen.find((entry) => entry.type === type);
      assert.match(String(target?.view), WEB, `${type} at ${at} reached ${target?.chain?.join(" < ") ?? target?.view}`);
    }
    return seen;
  });
} catch (error) {
  rep.record("run", { error });
} finally {
  await app?.quit().catch(() => {});
  server.close();
  if (!keep && rep.disposable) rmSync(scratch, { recursive: true, force: true });
}
const failed = rep.results.filter((r) => !r.ok);
const pending = rep.results.filter((r) => r.skipped).length;
const ran = rep.results.length - pending;
console.log(`${ran - failed.length}/${ran} passed${pending ? `, ${pending} pending` : ""}${failed.length ? `; log ${rep.logFile}` : ""}`);
process.exit(failed.length ? 1 : 0);
