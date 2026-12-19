import assert from "node:assert/strict";
import { copyFileSync, mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { devtools, launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error(`usage: node sad-tab-test.mjs <Debug Solara.app> [--keep-data]

Check native crash and hang controls on pooled pages, window moves and Little Solara. Save each mode as a PNG beside the log.`);
  process.exit(2);
}
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-sad-tab-"));
const rep = reporter(join(scratch, "sad-tab-test.log"), { name: "sad-tab-test" });

const server = createServer((req, res) => {
  res.writeHead(200, { "content-type": "text/html" });
  res.end(`<!doctype html><title>A</title><link rel="icon" href="data:,"><body>a</body>`);
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const pageUrl = `http://127.0.0.1:${server.address().port}/a`;
const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [{ id: "a", url: pageUrl, title: "A" }],
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
});

let app;
const act = (action, tabId = "a") => app.probe("pane.recovery", { action, tabId });
const read = async (windowId) => (await app.snapshot({ windowId })).windows.find((w) => w.id === windowId);
const sad = async (windowId, tabId = "a") => (await read(windowId))?.paneOverlays?.tabs?.[tabId]?.sadTab;
const shown = async (windowId, tabId = "a") => {
  const info = await sad(windowId, tabId);
  return info && !info.hidden && info;
};
const capture = async (windowId, file) => {
  const { artifact } = await app.probe("view.capture", { windowId });
  copyFileSync(join(app.data, artifact), join(scratch, file));
};
const click = async (windowId, frame) => {
  const [x, y] = centre(frame);
  for (const event of ["moved", "down", "up"]) {
    await app.probe("sidebar.driver", { action: "mouse", windowId, x, y, event, count: 1 });
    await sleep(60);
  }
};
const until = async (what, body, ms = 8000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    last = await body().catch((e) => ({ error: String(e.message ?? e) }));
    if (last && !last.error) return last;
    await sleep(150);
  }
  throw new Error(`${what}: never true (last ${JSON.stringify(last)})`);
};
const untilSnapshot = async (what, accept, ms = 5000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    if (!app?.alive) throw new Error(`${what}: the owned app exited`);
    if (end - Date.now() < 1000) break;
    last = await app.snapshot({}, { timeout: 1000 });
    if (Date.now() < end && last.consistent && await accept(last) && Date.now() < end) return last;
    await sleep(100);
  }
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};
const nativeSad = (state, windowId = "w1") => state.windows.find((window) => window.id === windowId)?.overlays.find((overlay) => overlay.kind === "sadTab" && overlay.tabId === "a");
const nativeFrame = (frame) => frame && [frame.x, frame.y, frame.width, frame.height];
const near = (a, b) => a && b && a.length === b.length && a.every((v, i) => Math.abs(v - b[i]) <= 0.5);
const centre = (f) => [Math.round(f[0] + f[2] / 2), Math.round(f[1] + f[3] / 2)];

const verify = async (windowId, tabId, mode) => {
  const info = await until("native sad tab", async () => {
    const value = await shown(windowId, tabId);
    return value?.mode === mode && value;
  }, 35000);
  await untilSnapshot("native controls", (state) => {
    const overlay = state.windows.find((w) => w.id === windowId)?.overlays.find((o) => o.kind === "sadTab" && o.tabId === tabId);
    return overlay?.visible && overlay.mode === mode && near(nativeFrame(overlay.frame), info.frame) &&
      (mode === "crashed" ? ["Reload"] : ["Exit Page", "Wait"]).every((title) =>
        near(nativeFrame(overlay.controls.find((control) => control.id === title)?.frame), info.controls[title]));
  });
  assert.equal((await app.probe("storeUnavailable.state")).reactNativeStarted, false);
  return info;
};
const launchFixture = async (tag) => {
  app = await launch(resolve(appArg), { data: join(scratch, tag), fresh: true, session: fixture, onboarded: true, probe: true });
  const state = await app.waitForSnapshot({ windowId: "w1" }, (s) => s.tabs.some((t) => t.id === "a" && t.title === "A"));
  assert.ok(state.hostedKinds.includes("panePrompts") && state.poolAvailable);
  await until("pool serves A", async () => (await app.probe("layout.fixture", { action: "registrations" })).some((page) => page.tabId === "a" && page.ready));
};
try {
  await launchFixture("pool");
  for (const [mode, action] of [["crashed", "Reload"], ["unresponsive", "Wait"]]) {
    await rep.check(`pool-${mode}`, async () => {
      if (mode === "crashed") {
        await act("crash");
        await until("crash reaches the native model", async () => (await act("state")).crashed);
      } else {
        const target = await app.pageTarget(pageUrl);
        assert.ok(target, "DevTools target for page A");
        const cdp = await devtools(target);
        await cdp.eval("setTimeout(() => { const end = Date.now() + 40000; while (Date.now() < end); }, 50); true", { awaitPromise: false }).finally(() => cdp.close());
        await sleep(500);
        await app.probe("input.key", { windowId: "w1", key: "a", keyCode: 0, modifiers: [], focus: "page" });
      }
      await until("native page mode", async () => (await act("state"))[mode], 35000);
      await until("native sad tab", async () => (await shown("w1"))?.mode === mode, 35000);
      await act("zoom");
      await sleep(600);
      assert.ok(await shown("w1"), "an unrelated pane overlay publish keeps the sad tab");
      await act("dismiss");
      await untilSnapshot("the sad tab survives a zoom publish", (s) => nativeSad(s)?.visible && nativeSad(s)?.mode === mode);
      const container = (await read("w1")).paneOverlays;
      assert.ok(container.top && container.inCard, "the overlay container is the card's top child");
      const info = await verify("w1", "a", mode);
      await capture("w1", `pool-${mode}.png`);
      await click("w1", info.controls[action]);
      await until("native model clears", async () => !(await act("state"))[mode], 3000);
      await until("the native overlay goes", async () => !(await shown("w1")), 3000);
      await untilSnapshot("the sad tab leaves the native snapshot", (s) => !nativeSad(s)?.visible);
      if (mode === "crashed") await until("pooled page reloads to A", async () => {
        const view = await app.probe("window.fixture", { windowId: "w1", action: "view" });
        return view.tabs.a.title === "A" && !view.live.a?.isLoading &&
          (await app.probe("layout.fixture", { action: "registrations" })).some((p) => p.tabId === "a" && p.ready);
      });
      return info;
    });
  }
  await rep.check("pool-moves-with-its-tab", async () => {
    await act("crash");
    await until("crash after the busy loop", async () => (await act("state")).crashed, 45000);
    await until("the sad tab in w1", () => shown("w1"), 5000);
    const { to } = await act("move");
    assert.ok(to);
    await until("sad tab leaves w1", async () => !(await shown("w1")), 5000);
    await untilSnapshot("sad tab leaves w1 in the native snapshot", (s) => !nativeSad(s)?.visible);
    await sleep(600);
    if (!(await act("state")).crashed) {
      assert.ok(!(await shown(to)), "the recovered page has no sad tab");
      return { to, reloadedOnMove: true };
    }
    await until("sad tab in new window", () => shown(to), 5000);
    await untilSnapshot("sad tab follows its window", (s) => nativeSad(s, to)?.visible);
    await act("reload");
    await until("reload clears it", async () => !(await shown(to)));
    return { to };
  });
  await app.quit();
  await launchFixture("little");
  const { id } = await app.probe("page.driver", { action: "openLittle", url: pageUrl });
  const snapshot = await app.waitForSnapshot({ windowId: id }, (s) => s.windows.some((w) => w.id === id && w.chromeWindowNumber && w.visible) &&
    s.tabs.some((t) => t.windowId === id && t.title === "A"));
  const tab = snapshot.windows.find((w) => w.id === id).tabIds[0];
  for (const [mode, action] of [["crashed", "Reload"], ["unresponsive", "Wait"], ["unresponsive", "Exit Page"]]) {
    await rep.check(`little-${mode}-${action}`, async () => {
      await act(mode, tab);
      const info = await verify(id, tab, mode);
      await capture(id, `little-${mode}-${action.replaceAll(" ", "-")}.png`);
      await click(id, info.controls[action]);
      await until("Little Solara recovery action", async () => {
        const page = await act("state", tab);
        return !page.crashed && !page.unresponsive;
      }, 3000);
      await until("Little Solara host unmounts", async () => !(await sad(id, tab)), 3000);
      return info;
    });
  }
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
