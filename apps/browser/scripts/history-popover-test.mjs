import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { assertNativeLaunch, launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { pageProbe } from "../../../scripts/lib/page-probe.mjs";
import { fixturePage } from "../../../scripts/lib/fixture-html.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error(`usage: node history-popover-test.mjs <Debug Solara.app> [--keep-data]

The native history card opened by right-clicking Back after navigating ONE, TWO and THREE.
Checks the card anchor and row order, back navigation on row click and dismissal on click-away.`);
  process.exit(2);
}
const keep = args.includes("--keep-data");
if (keep) process.env.AC_KEEP_DATA = "1";
const scratch = mkdtempSync(join(tmpdir(), "ac-history-popover-"));
const rep = reporter(join(scratch, "history-popover-test.log"), { name: "history-popover-test" });

const server = createServer((req, res) => {
  res.writeHead(200, { "content-type": "text/html" });
  res.end(fixturePage(req.url.slice(1)));
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const url = (n) => `http://127.0.0.1:${server.address().port}/${n}`;
const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [{ id: "a", url: url("one"), title: "ONE" }],
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
});

let app;
const windowId = "w1";
const frame = ({ x, y, width, height }) => [x, y, width, height];
const centre = ([x, y, width, height]) => ({ x: Math.round(x + width / 2), y: Math.round(y + height / 2) });
const near = (left, right) => left.length === right.length && left.every((value, index) => Math.abs(value - right[index]) <= 0.5);
const browser = ({ windows }) => windows.find(({ id }) => id === windowId);
const overlay = (state) => browser(state)?.overlays.find(({ kind, tabId }) => kind === "history" && tabId === "a");
const at = (page) => ({ tabs }) => tabs.some(({ id, title, url: address }) => id === "a" && title === page.toUpperCase() && address === url(page));

try {
  app = await launch(resolve(appArg), {
    data: join(scratch, "data"), session: fixture, onboarded: true, probe: true, ready: false,
  });
  const native = pageProbe(app);
  const inspect = (action, args = {}) => app.probe("page.inspect", { action, windowId, ...args });
  const wait = (test, timeout = 8000) => app.waitForSnapshot({ windowId }, test, { timeout });
  const click = (point) => app.probe("input.click", { windowId, ...point, asKey: true });
  const waitForPage = async (name) => {
    const target = await app.page(url(name), { timeout: 15000 });
    try {
      const deadline = Date.now() + 8000;
      while (Date.now() < deadline) {
        const loaded = await target.call(
          (title) => document.readyState === "complete" && document.title === title,
          [name.toUpperCase()],
          { timeout: 1000 },
        );
        if (loaded) return await wait(at(name));
        await sleep(80);
      }
      throw new Error(`the fixture page did not finish loading: ${name}`);
    } finally {
      target.close();
    }
  };
  const navigate = async (name) => {
    await native.navigate("a", url(name));
    await waitForPage(name);
  };
  const openMenu = async () => {
    const end = Date.now() + 8000;
    while (Date.now() < end) {
      const anchors = await inspect("anchors");
      const back = anchors["button:back"];
      const area = anchors["page:a"];
      if (back && area) {
        await inspect("rightClick", centre(back));
        return { back, area };
      }
      await sleep(80);
    }
    throw new Error("Back and page anchors are unavailable");
  };

  await waitForPage("one");
  await navigate("two");
  await navigate("three");
  let card;
  await rep.check("native-opens", async () => {
    const { back, area } = await openMenu();
    const state = await wait((value) => overlay(value)?.opacity === 1);
    card = overlay(state);
    assert.ok(card.visible);
    assert.ok(near(frame(card.area), area), "history area matches the page anchor");
    assert.ok(near(frame(card.frame).slice(0, 3), [Math.max(area[0] + 12, back[0] - 18), area[1] + 12, 300]));
    assert.ok(card.frame.height > 0 && at("three")(state));
    const rows = card.controls.filter(({ id }) => id !== "Show Full History").sort((a, b) => a.frame.y - b.frame.y);
    assert.deepEqual(rows.map(({ id }) => id), ["TWO", "ONE"]);
    assertNativeLaunch(await app.probe("storeUnavailable.state"));
    return { card: card.frame, rows: rows.map(({ id }) => id) };
  });

  await rep.check("native-row-click-navigates", async () => {
    const one = card?.controls.find(({ id }) => id === "ONE");
    assert.ok(one, "the history card has a ONE row");
    await click(centre(frame(one.frame)));
    const state = await wait((value) => at("one")(value) && !overlay(value)?.visible);
    assert.equal(browser(state).selectedTabId, "a");
  });

  await rep.check("native-click-away", async () => {
    await navigate("four");
    await openMenu();
    const state = await wait((value) => overlay(value)?.opacity === 1 && at("four")(value));
    const { x, y, width, height } = overlay(state).area;
    await click({ x: Math.round(x + width * 0.75), y: Math.round(y + height * 0.75) });
    await wait((value) => at("four")(value) && !overlay(value)?.visible);
  });
} catch (error) {
  rep.record("run", { error });
} finally {
  await app?.quit();
  server.close();
  if (!keep && rep.disposable) rmSync(scratch, { recursive: true, force: true });
}
const failed = rep.results.filter((result) => !result.ok);
console.log(`${rep.results.length - failed.length}/${rep.results.length} passed${failed.length ? `; log ${rep.logFile}` : ""}`);
process.exit(failed.length ? 1 : 0);
