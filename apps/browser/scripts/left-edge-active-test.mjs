import { mkdtempSync, rmSync } from "node:fs";
import { sidebarSession, sidebarEdgeX, assertSidebarPosition, assertSidebarPeekCoverage } from "./sidebar-position-test.mjs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error(`usage: node left-edge-active-test.mjs <Debug Solara.app> [--keep-data]

The hidden sidebar peeks out from the window's left edge only while Solara is the active app. With another app in front
(the dev activity override off), the pointer at the window's left edge or just beside it peeks nothing, a peek that is out
slides away when Solara stops being active, the pointer at the edge peeks again once Solara is active, and with Solara
in the background the left-edge watcher has no system-wide pointer monitor even with the window at the screen's left
edge. The pointer is the dev pointer (sidebar.driver); a hidden instance is never really active.`);
  process.exit(2);
}
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-left-edge-active-"));
const data = join(scratch, "data");
const rep = reporter(join(scratch, "left-edge-active-test.log"), { name: "left-edge-active-test" });
const fixture = session(sidebarSession({
  windows: [{ id: "w1", frame: [0, 80, 1280, 800], activeTabIds: { default: "a" }, sidebarOpen: false }],
  tabs: [{ id: "a", url: "about:blank", title: "A" }, { id: "b", url: "about:blank", title: "B" }],
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
}));
let app;
const windowId = "w1";
const probe = (action, args = {}, id = windowId) => app.probe("sidebar.driver", { action, windowId: id, ...args });
const placement = () => app.probe("sidebar.placement", { windowId });
const peeking = async () => (await placement()).sidebarDock?.live === true;
const pointer = async (x, y) => {
  await probe("edge", { x, y });
  await sleep(600);
  return peeking();
};
const active = async (active) => {
  await probe("edgeActive", { active });
  await sleep(600);
  return peeking();
};
const stats = (reset = false) => probe("edgeStats", { reset });
try {
  app = await launch(appArg, { data, session: fixture, onboarded: true, probe: true, ready: false });
  rep.log(`instance: pid ${app.pid}, DevTools port ${app.port}, data ${data}`);
  const initial = await app.waitForSnapshot({ windowId }, (value) => value.windows.some(({ id, shell }) => id === windowId && shell?.contract));
  const window = initial.windows.find(({ id }) => id === windowId);
  await assertSidebarPosition(app);
  const windowWidth = window.frame.width;
  await probe("closeSidebar");
  await sleep(900);
  rep.log(`initial native edge watch: ${JSON.stringify({ dock: (await placement()).sidebarDock, stats: await stats() })}`);

  await rep.check("with another app in front, the pointer at the window's left edge doesn't peek", async () => {
    await pointer(null, null);
    await active(false);
    const out = await pointer(sidebarEdgeX(windowWidth, 3), 300);
    if (out) throw new Error("the sidebar peeked out while Solara wasn't the active app");
    return { peeking: out };
  });

  await rep.check("with another app in front, the pointer just beside the window doesn't peek", async () => {
    const out = await pointer(sidebarEdgeX(windowWidth, -6), 300);
    if (out) throw new Error("the sidebar peeked out from beside the window while Solara wasn't the active app");
    return { peeking: out };
  });

  await rep.check("once Solara is active, the pointer at the edge peeks", async () => {
    await pointer(sidebarEdgeX(windowWidth, 3), 300);
    const out = await active(true);
    if (!out) throw new Error("no peek with Solara active and the pointer at the edge");
    await assertSidebarPeekCoverage(app, "w1", [sidebarEdgeX(windowWidth, 30), 300]);
    return { peeking: out };
  });

  await rep.check("a peek that is out slides away when another app comes to the front", async () => {
    const held = await pointer(sidebarEdgeX(windowWidth, 120), 300);
    const out = { held, after: await active(false) };
    if (!out.held || out.after) throw new Error(`peek held ${out.held}, after Solara stopped being active ${out.after}`);
    return out;
  });

  await rep.check("in the background, the watcher has no system-wide pointer monitor, even at the screen's left edge", async () => {
    await pointer(null, null);
    await active(false);
    const out = { ...await stats(true), frame: window.frame };
    if (out.watched !== 1) throw new Error(`the left edge isn't watched: ${JSON.stringify(out)}`);
    if (out.global) throw new Error(`a system-wide pointer monitor runs with Solara in the background: ${JSON.stringify(out)}`);
    return out;
  });
  await rep.check("closing an initially hidden window removes its edge watch while another window stays open", async () => {
    const before = await stats();
    if (before.watched !== 1) throw new Error(`the initial hidden window has no registered watch: ${JSON.stringify(before)}`);
    const { id: other } = await probe("createWindow");
    await app.waitForSnapshot({}, (value) => value.windows.some(({ id }) => id === other));
    await probe("closeWindow");
    const deadline = Date.now() + 5000;
    let last;
    while (deadline - Date.now() >= 1000) {
      if (!app.alive) throw new Error("the owned instance exited during edge-watch teardown");
      const state = await app.snapshot({}, { timeout: 1000 });
      last = await stats();
      if (state.consistent && !state.windows.some(({ id }) => id === windowId) &&
        state.windows.some(({ id }) => id === other) && last.watched === 0 && !last.global) return last;
      await sleep(100);
    }
    throw new Error(`the closed window retained an edge watch: ${JSON.stringify(last)}`);
  });
} catch (e) {
  rep.record("run", { error: e });
} finally {
  await app?.quit().catch(() => {});
  if (!keep && rep.disposable) rmSync(scratch, { recursive: true, force: true });
}
const failed = rep.results.filter((r) => !r.ok);
console.log(`${rep.results.length - failed.length}/${rep.results.length} passed${failed.length ? `; log ${rep.logFile}` : ""}`);
process.exit(failed.length ? 1 : 0);
