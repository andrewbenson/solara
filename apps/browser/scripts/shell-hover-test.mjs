import assert from "node:assert/strict";
import { sidebarSession, sidebarEdgeX, assertSidebarPosition, assertSidebarPeekCoverage } from "./sidebar-position-test.mjs";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, screenLocked, screenLockedPending, session, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error(`usage: node shell-hover-test.mjs <Debug Solara.app> [--keep-data]

Hover goes to what's on top in a native window shell (SOLARA_NATIVE_SHELL=1): the native sidebar's rows hover under the pointer; under a native view mounted in the shell's overlay slot
they don't; a row under a still pointer leaves when the native view arrives and enters again when it goes, and the same
when the native view is hidden and shown without leaving the overlay; with the native sidebar, a native view over the
peeking sidebar takes its hover too; finding the layer under
the pointer stays under 40 µs. With the main layer on top the exact lookup walks the view tree, so it stays under 120 µs and the shell runs it at most once a display frame: a 120 Hz pointer stream costs at most
one lookup per frame and 3% of a core on a 60 Hz display (the 120 Hz display estimate is only reported), and with or
without it the hover layer changes within a frame of the move. While the screen is locked the shell's display link
doesn't resolve the pointer, so the native rows' hover checks and the within-a-frame check are pending.`);
  process.exit(2);
}
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-shell-hover-"));
const data = join(scratch, "data");
const rep = reporter(join(scratch, "shell-hover-test.log"), { name: "shell-hover-test" });
const fixture = session(sidebarSession({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [{ id: "a", url: "about:blank", title: "A" }, { id: "b", url: "about:blank", title: "B" }, { id: "c", url: "about:blank", title: "C" }],
  settings: { newTabButtonPosition: "bottom", warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
}));
const sidebar = (action, args = {}) => app.probe("sidebar.driver", { action, windowId: "w1", ...args });
const measure = (action, args = {}) => app.probe("shell.hover", { action, windowId: "w1", ...args });
const column = async () => (await app.probe("driver.b", { action: "sidebarColumn", windowId: "w1" })).value;
const frame = async (id) => (await app.probe("sidebar.row", { windowId: "w1", id })).frame;
const workspace = () => app.probe("workspace.commands", { action: "state" });
let ROWS = [];
let COVER = [0, 0, 320, 800];
let ROW_X = 120;
let WINDOW_WIDTH = 1280;
let app = null;
const untilSnapshot = async (what, accept, ms = 5000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    if (!app.alive) throw new Error(`${what}: app exited`);
    if (end - Date.now() < 1000) break;
    last = await app.snapshot({ windowId: "w1" }, { timeout: 1000 }).catch((error) => ({ error: error.message }));
    if (Date.now() < end && !last.error && last.consistent && await accept(last) && Date.now() < end) return last;
    await sleep(50);
  }
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};
const same = (a, b) => {
  try { assert.deepEqual(a, b); return true; } catch { return false; }
};
const hover = async () => {
  await sleep(250);
  const value = (await column())?.hover ?? null;
  await untilSnapshot("native sidebar hovered id", (snapshot) => (snapshot.windows[0]?.sidebarShell?.hover ?? null) === value);
  return value;
};
const at = async (x, y) => {
  await sidebar("pointer", { x, y });
  return hover();
};
const entersAt = async (y) => {
  await at(700, 400);
  return (await at(ROW_X, y)) ? 1 : 0;
};
const cover = async (rect, hidden) => {
  assert.ok((await measure("cover", { rect, hidden })).installed, "shell host for w1");
  return hover();
};
const setOpen = async (open) => {
  if ((await workspace()).windows.w1.sidebarOpen !== open)
    await app.probe("workspace.commands", { action: "menu", command: "toggleSidebar", windowId: "w1", argument: null });
  await sleep(900);
};

try {
  app = await launch(resolve(appArg), {
    data, fresh: true, session: fixture, onboarded: true, files: { ".new-tabs-top-0.4.1": "1" },
    env: { SOLARA_NATIVE_SHELL: "1", SOLARA_NATIVE_TOP_STRIP: "1" },
    probe: true,
  });
  await sleep(2000);
  const nativeColumn = await column();
  assert.ok(nativeColumn, "the native sidebar column is mounted");
  await untilSnapshot("native sidebar availability", (snapshot) => snapshot.windows[0]?.sidebarShell != null);
  const rows = await Promise.all(["t:a", "t:b", "t:c", "newTab"].map(frame));
  rows.forEach((row, index) => {
    assert.ok(row && Math.abs(row.y - (54 + index * 37)) <= 0.5 && Math.abs(row.height - 34) <= 0.5, `row geometry ${JSON.stringify(rows)}`);
  });
  ROWS = rows.map(row => row.y + row.height / 2);
  ROW_X = Math.round(rows[1].x + rows[1].width / 2);
  WINDOW_WIDTH = (await workspace()).windows.w1.frame[2];
  COVER = [nativeColumn.frame[0], 0, nativeColumn.frame[2], 800];
  await assertSidebarPosition(app);
  const chromeWindowNumber = (await app.probe("layout.fixture", { action: "inventory" })).windows.find((w) => w.id === "w1").number;
  await untilSnapshot("Chrome window number", (snapshot) => snapshot.windows[0]?.chromeWindowNumber === chromeWindowNumber);

  const locked = screenLocked();
  const hoverCheck = (name, fn) => locked ? rep.record(name, { skip: screenLockedPending }) : rep.check(name, fn);

  await hoverCheck("rows-hover", async () => {
    const enters = [];
    for (const y of ROWS) enters.push(await entersAt(y));
    if (enters.some((n) => n === 0)) throw new Error(`a row didn't hover: ${enters}`);
    return { enters };
  });

  await hoverCheck("covered-rows-dont-hover", async () => {
    await cover(COVER, null);
    try {
      const enters = [];
      for (const y of ROWS) enters.push(await entersAt(y));
      if (enters.some((n) => n !== 0)) throw new Error(`rows under the native view hovered: ${enters}`);
      return enters;
    } finally {
      await cover(null, null);
    }
  });

  await hoverCheck("still-pointer-follows-the-cover", async () => {
    await at(700, 400);
    const parked = await at(ROW_X, 130);
    const out = { parked, coverOn: await cover(COVER, null), coverOff: await cover(null, null) };
    if (!parked || out.coverOn !== null || out.coverOff !== parked) throw new Error(`hover didn't follow the cover: ${JSON.stringify(out)}`);
    return out;
  });

  await hoverCheck("a-hidden-cover-gives-hover-back", async () => {
    await at(700, 400);
    const parked = await at(ROW_X, 130);
    const out = { parked, shown: await cover(COVER, null), hidden: await cover(null, true), again: await cover(null, false) };
    await cover(null, null);
    if (!parked || out.shown !== null || out.hidden !== parked || out.again !== null) throw new Error(`hover didn't follow the cover's isHidden: ${JSON.stringify(out)}`);
    return out;
  });

  const PEEK = "a-cover-over-the-peeking-sidebar-takes-its-hover";
  await hoverCheck(PEEK, async () => {
    await setOpen(false);
    try {
      await sidebar("edgeActive", { active: true });
      for (const inward of [3, 120]) {
        await sidebar("edge", { x: sidebarEdgeX(WINDOW_WIDTH, inward), y: 300 });
        await sleep(500);
      }
      const peeking = (await app.probe("sidebar.placement", { windowId: "w1" })).sidebarDock.live;
      await untilSnapshot("peeking sidebar", (snapshot) => snapshot.windows[0]?.shellHover?.sidebarDockLive === peeking);
      const row = await frame("t:b");
      assert.ok(row && row.width > 0 && row.height > 0, "peeking row is visible");
      await assertSidebarPeekCoverage(app, "w1", [row.x + row.width / 2, row.y + row.height / 2]);
      const out = { peeking, parked: await at(row.x + row.width / 2, row.y + row.height / 2), covered: await cover(COVER, null) };
      if (!peeking || !out.parked || out.covered !== null) throw new Error(`hover under the cover while peeking: ${JSON.stringify(out)}`);
      return out;
    } finally {
      await cover(null, null);
      await sidebar("edge", { x: null, y: null });
      await sidebar("edgeActive", { active: null });
      await setOpen(true);
    }
  });

  await rep.check("layer-lookup-cost", async () => {
    const costs = [];
    for (const [x, y] of [[ROW_X, 130], [700, 400]]) {
      const cost = await measure("cost", { x, y });
      await untilSnapshot("layer lookup timings and slot", (snapshot) => same(snapshot.windows[0]?.shellHover?.hitCost, cost));
      costs.push(cost);
    }
    const micros = costs.map((c) => Number(c.micros));
    const mainTop = process.env.SOLARA_SHELL_MAIN_TOP !== "0";
    if (micros.some((m) => !(m < (mainTop ? 120 : 40)))) throw new Error(`layer lookup ${micros} µs`);
    if (!mainTop) return micros;
    const points = Array.from({ length: 240 }, (_, i) => (i % 2 ? [700 + (i % 7), 400] : [ROW_X, 130 + (i % 5)]));
    const stream = await measure("stream", { points });
    await untilSnapshot("pointer stream counters and timings", (snapshot) => same(snapshot.windows[0]?.shellHover?.pointerStream, stream));
    const frames = stream.seconds / stream.frame;
    if (!(stream.lookups <= frames + 1) || !(stream.coreShare <= 0.03)) throw new Error(`pointer stream ${JSON.stringify(stream)} over ${frames.toFixed(0)} frames`);
    return { perCall: micros, stream, frames, coreShareAt120Hz: stream.coreShare * 120 * stream.frame };
  });

  await hoverCheck("hover-within-a-frame", async () => {
    const moves = [];
    await measure("latency", { x: -1, y: -1 });
    for (const [x, y] of [[ROW_X, 130], [-1, -1], [700, 400], [-1, -1], [ROW_X, 130], [-1, -1]]) {
      const moved = await measure("latency", { x, y });
      await untilSnapshot("hover latency and slot", (snapshot) => same(snapshot.windows[0]?.shellHover?.pointerLatency, moved));
      moves.push([x, y, moved]);
      if (!moved.changed || !(moved.ms <= moved.frameMs + 1)) throw new Error(`hover took ${JSON.stringify(moves)}`);
      await sleep(50);
    }
    return moves;
  });
} catch (e) {
  rep.record("run", { error: e });
} finally {
  await app?.quit().catch(() => {});
  if (!keep && rep.disposable) rmSync(scratch, { recursive: true, force: true });
}
const ran = rep.results.filter((r) => !r.skipped);
const failed = ran.filter((r) => !r.ok);
const pending = rep.results.length - ran.length;
console.log(`${ran.length - failed.length}/${ran.length} passed${pending ? `, ${pending} pending` : ""}${failed.length ? `; log ${rep.logFile}` : ""}`);
process.exit(failed.length ? 1 : 0);
