import { driverProbe } from "../../../scripts/lib/driver-b-probe.mjs";
import { isDeepStrictEqual } from "node:util";
import { sidebarPosition, sidebarPositionSpecified, sidebarDirection, sidebarSession, sidebarPointX, assertSidebarPosition, assertSidebarTrafficLights } from "./sidebar-position-test.mjs";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error(`usage: node sidebar-chrome-test.mjs <Debug Solara.app> [--keep-data]

The native sidebar column's own chrome, with the window shell, sidebar and top strip switches on:
the blank header drags the window and a double-click there does what the titlebar's does; the sidebar address bar sits
in the header's slot, survives toggling it out and back and a relaunch, and opens its dropdown; the header's and the
footer's downloads buttons open the downloads list; the resize handle drags the width live, keeps it on release and
resets it on a double-click; the footer's profile dots switch profiles; a drop on the header or the footer opens a tab, and a tab dragged over the window lights the native drop glow; with top tabs the column and its chrome go away. A click
on a profile dot after every check makes sure the check left clicks working. A fresh two-window session checks that
committing a width or icons-only in one window keeps the other window's sidebar unchanged.`);
  process.exit(2);
}
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-sidebar-chrome-"));
const rep = reporter(join(scratch, "sidebar-chrome-test.log"), { name: "sidebar-chrome-test" });
const fixture = session(sidebarSession({
  profiles: [{ id: "default", name: "Personal" }, { id: "work", name: "Work" }],
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [{ id: "a", url: "about:blank", title: "A" }, { id: "b", url: "about:blank", title: "B" }, { id: "c", url: "about:blank", title: "C" },
    ...Array.from({ length: 40 }, (_, index) => ({ id: `overflow-${index}`, url: "about:blank", title: `Overflow ${index}` }))],
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false, addressBar: "sidebar" },
}));
const centre = (column, rect) => [
  Math.round(column.frame[0] + rect[0] + rect[2] / 2),
  Math.round(column.frame[1] + rect[1] + rect[3] / 2),
];
let inst;
const driver = (windowId = "w1") => driverProbe(inst, windowId);
const chromeState = (windowId) => driver(windowId).call("sidebarChromeState");
const savedWidth = async () => (await chromeState()).width;
const col = async (windowId) => (await driver(windowId).call("sidebarColumn", {}, { timeout: 1000 })).value;
const layout = async () => (await driver().call("sidebarLayout")).value;
const address = (position) => driver().call("sidebarAddress", { position });
const resize = (width) => driver().call("sidebarWidth", { width });
const appPath = resolve(appArg);
const homeData = join(scratch, "data");
async function start(data, initialSession) {
  inst = await launch(appPath, { data, fresh: initialSession !== undefined, session: initialSession, onboarded: true });
  await sleep(2500);
}
const untilSnapshot = async (what, accept, ms = 5000, windowId = "w1") => {
  const end = Date.now() + ms;
  let last;
  while (end - Date.now() >= 1000) {
    if (!inst.alive) throw new Error(`${what}: instance exited`);
    last = await inst.snapshot(windowId ? { windowId } : {}, { timeout: 1000 }).catch((error) => ({ error: error.message }));
    if (Date.now() >= end) break;
    if (!last.error && last.consistent && await accept(last.windows.find((w) => w.id === "w1"), last) && Date.now() < end) return last;
    await sleep(100);
  }
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};
const nearRect = (a, b) => Array.isArray(a) && Array.isArray(b) && a.length === b.length && a.every((v, i) => Number.isFinite(v) && Number.isFinite(b[i]) && Math.abs(v - b[i]) <= 0.5);
const checkColumn = (what) => untilSnapshot(what, async (window) => {
  const column = await col();
  const read = window?.sidebarShell;
  return read && column && nearRect(read.frame, column.frame) && read.chrome?.header === column.chrome?.header &&
    isDeepStrictEqual(read.chrome?.dots?.map((dot) => dot.id), column.chrome?.dots?.map((dot) => dot.id));
});

const canary = async (after) => {
  const result = await (async () => {
    const column = await col();
    const dot = column.chrome.dots.find((entry) => entry.id === "work");
    await driver().click(...centre(column, dot.rect));
    await sleep(1000);
    return (await chromeState()).profileId;
  })().catch((error) => String(error));
  if (result === "work") await untilSnapshot("profile dot after " + after, (window) => window?.profileId === result);
  await driver().switchProfile("default");
  await sleep(1000);
  rep.record("canary after " + after, result === "work" ? { evidence: result } : { error: new Error(String(result)) });
};
try {
  await start(homeData, fixture);
  const c0 = await col();
  if (!c0?.chrome) throw new Error(`no native chrome: ${JSON.stringify(c0)}`);
  await checkColumn("sidebar column at launch");
  await assertSidebarPosition(inst);
  await assertSidebarTrafficLights(inst);

  await canary("launch");
  await rep.check("(a) the blank header drags the window, and a double-click acts as the titlebar's", async () => {
    await address("toolbar");
    await sleep(900);
    const { windowDragCount: beforeCount } = await untilSnapshot("header drag counter before click", (_, snapshot) => Number.isInteger(snapshot.windowDragCount));
    const blankHeaderX = (column) => sidebarPosition === "right" ? sidebarPointX(column, 0.75) : Math.round(column.frame[0] + column.frame[2] - 18);
    const header = await col();
    const hx = blankHeaderX(header), hy = Math.round(header.frame[1] + 20);
    const hit = await driver().hit(hx, hy);
    await driver().click(hx, hy);
    const dragged = await untilSnapshot("header drag counter after click", (_, snapshot) => snapshot.windowDragCount === beforeCount + 1);
    const before = dragged.windows[0].frame;
    await driver().click(hx, hy);
    await driver().click(hx, hy, 2);
    const zoomed = await untilSnapshot("header double-click zooms the window",
      (window) => window?.sidebarShell?.chrome?.header === 46 && !isDeepStrictEqual(window.frame, before));
    if (!/SidebarChromeView/.test(hit)) throw new Error(`header hit ${hit}`);
    const next = await col();
    const zx = blankHeaderX(next), zy = Math.round(next.frame[1] + 20);
    await driver().click(zx, zy);
    await driver().click(zx, zy, 2);
    await sleep(900);
    await address("sidebar");
    await sleep(900);
    return { hit, before, after: zoomed.windows[0].frame };
  });
  await canary("(a)");

  await rep.check("(b) the address bar sits in the slot, survives toggling out and back and a relaunch, and opens the dropdown", async () => {
    const addressInSlot = async (label) => {
      const shot = await untilSnapshot(label, (window) => window?.sidebarAddressBar?.claimed === true &&
        window.sidebarAddressBar.inWindow === true && window.sidebarShell?.chrome?.header === 80);
      return shot.windows[0].sidebarAddressBar;
    };
    const first = await addressInSlot("sidebar address at launch");
    await address("toolbar");
    const off = await untilSnapshot("address bar outside sidebar", (window) => window?.sidebarShell?.chrome?.header === 46 &&
      !window?.sidebarAddressBar?.claimed);
    await address("sidebar");
    const back = await addressInSlot("address bar restored");
    await inst.quit();
    await start(homeData);
    const relaunched = await addressInSlot("address bar after relaunch");
    const [x, y] = centre(await col(), relaunched.field);
    const click = await driver().call("windowClick", { x, y });
    rep.log(`sidebar address click at ${x},${y}: ${JSON.stringify(click)}`);
    try {
      await untilSnapshot("address panel opened", (window) => window?.panelOpen === true);
      if (!(await chromeState()).panel) throw new Error("the address panel did not open");
    } finally {
      await driver().call("closeCommandPanel");
    }
    return { first, off: off.windows[0].sidebarShell.chrome.header, back, relaunched };
  });
  await canary("(b)");

  await rep.check("(c) the downloads buttons open the downloads list", async () => {
    const out = {};
    const download = (operation) => driver().call("sidebarDownload", { operation });
    await download("add");
    await download("close");
    try {
      await untilSnapshot("seeded download", (_, state) => state.downloads.count === 1 && state.downloads.finished === 1);
      for (const mode of ["sidebar", "toolbar"]) {
        await address(mode);
        await sleep(900);
        const column = await col();
        const rect = column?.chrome?.headerDownloads ?? column?.chrome?.footerDownloads;
        if (!rect) throw new Error(`downloads button missing in ${mode}: ${JSON.stringify(column?.chrome)}`);
        await checkColumn(`downloads button in ${mode}`);
        await assertSidebarTrafficLights(inst);
        await driver().click(...centre(column, rect));
        await untilSnapshot(`downloads open in ${mode}`, (window) => window?.overlays?.some((overlay) => overlay.kind === "downloads"));
        out[mode] = (await chromeState()).downloadsOpen;
        await download("close");
        await sleep(300);
      }
    } finally {
      await download("remove");
      await address("sidebar");
      await sleep(900);
    }
    if (!out.sidebar || !out.toolbar) throw new Error(JSON.stringify(out));
    return out;
  });
  await canary("(c)");

  await rep.check("(d) the resize handle drags the width live, keeps it on release, and a double-click resets it", async () => {
    const c = await col();
    const [x, y] = centre(c, c.chrome.resize);
    if (sidebarPositionSpecified) {
      const edge = c.frame[0] + (sidebarPosition === "right" ? 0 : c.frame[2]);
      if (Math.abs(x - edge) > c.chrome.resize[2]) throw new Error(`resize handle is not on the inward edge: ${JSON.stringify(c)}`);
    }
    const out = { saved: await savedWidth() };
    const end = x + sidebarDirection * 40;
    await driver().mouse("down", x, y);
    try {
      await driver().mouse("dragged", x + sidebarDirection * 20, y);
      await driver().mouse("dragged", end, y);
      const snapshot = await untilSnapshot("sidebar resize live width", async (window) => {
        const column = await col();
        return window?.sidebarChromeMetrics?.liveWidth > out.saved + 30 &&
          Math.abs(window.sidebarChromeMetrics.liveWidth - column?.frame?.[2]) <= 0.5 &&
          Math.abs(window.sidebarChromeMetrics.committedWidth - out.saved) <= 0.5;
      });
      out.live = snapshot.windows[0].sidebarChromeMetrics.liveWidth;
    } finally {
      await driver().mouse("up", end, y);
    }
    await untilSnapshot("sidebar resize committed width", async (window) => {
      out.committed = await savedWidth();
      out.after = (await col()).frame[2];
      return Math.abs(window?.sidebarChromeMetrics?.liveWidth - out.after) <= 0.5 &&
        Math.abs(window?.sidebarChromeMetrics?.committedWidth - out.committed) <= 0.5 &&
        out.committed > out.saved + 30;
    });
    await driver().click(end, y);
    await driver().click(end, y, 2);
    await untilSnapshot("sidebar resize reset", async (window) => {
      out.reset = await savedWidth();
      return out.reset === 190 && Math.abs(window?.sidebarShell?.frame?.[2] - out.reset) <= 0.5 &&
        Math.abs(window?.sidebarChromeMetrics?.committedWidth - out.reset) <= 0.5;
    });
    if (!(Math.abs(out.committed - out.after) < 1)) throw new Error(JSON.stringify(out));
    return out;
  });
  await canary("(d)");

  await rep.check("(e) the footer's profile dots switch profiles", async () => {
    const c = await col();
    if (Math.abs(c.list[1] + c.list[3] - c.frame[1] - c.frame[3]) > 0.5 || Math.abs(c.bottom - c.chrome.footer) > 0.5) {
      throw new Error(`the overflowing list must extend behind the live footer: ${JSON.stringify(c)}`);
    }
    const dot = c.chrome.dots.find((d) => d.id === "work");
    if (!dot) throw new Error(`no dot: ${JSON.stringify(c.chrome.dots)}`);
    const [x, y] = centre(c, dot.rect);
    await driver().click(x, y);
    await sleep(1200);
    const out = (await chromeState()).profileId;
    await untilSnapshot("profile dot selects work", (window) => window?.profileId === out);
    await driver().switchProfile("default");
    await sleep(1200);
    if (out !== "work") throw new Error(`profile ${out}`);
    return out;
  });
  await canary("(e)");

  await rep.check("(e2) profile tooltips show name and shortcut above the bar within both sidebar widths", async () => {
    const saved = await savedWidth();
    const out = {};
    try {
      for (const width of [160, 400]) {
        await resize(width);
        await untilSnapshot(`tooltip sidebar width ${width}`, (window) => Math.abs(window?.sidebarShell?.frame?.[2] - width) <= 0.5);
        const c = await col();
        out[width] = {};
        for (const [index, dot] of c.chrome.dots.entries()) {
          if (dot.hidden) throw new Error(`profile ${dot.id} hidden at width ${width}`);
          const [x, y] = centre(c, dot.rect);
          const expectedName = (await driver().state()).profiles[dot.id]?.name;
          const hover = await untilSnapshot(`tooltip over ${dot.id} at width ${width}`, async (window) => {
            await driver().move(x, y);
            const held = window?.sidebarShell?.chrome?.tooltip;
            const live = (await col()).chrome.tooltip;
            return held?.text === expectedName && live?.text === expectedName && nearRect(held.rect, live.rect);
          });
          const tip = hover.windows[0].sidebarShell.chrome.tooltip;
          const want = index < 9 ? `⌃${index + 1}` : null;
          if ((tip.shortcut ?? null)?.replace?.(/\s/g, "") !== want && (tip.shortcut ?? null) !== want) throw new Error(`${dot.id}: tooltip ${JSON.stringify(tip)}, wanted shortcut ${want}`);
          const [tx, ty, tw, th] = tip.rect;
          const barTop = c.frame[3] - 40;
          if (tx < 4 || tx + tw > c.frame[2] - 4 || ty < 0 || ty + th > barTop - 4) throw new Error(`tooltip overlaps bar or leaves sidebar: ${JSON.stringify({ width, dot, tip, column: c.frame })}`);
          const expectedX = Math.max(4, Math.min(dot.rect[0] + dot.rect[2] / 2 - tw / 2, c.frame[2] - tw - 4));
          if (Math.abs(tx - expectedX) > 0.5) throw new Error(`tooltip is not centered or edge-clamped: ${JSON.stringify({ dot, tip, expectedX })}`);
          await untilSnapshot(`tooltip ${dot.id} within the window at ${width}`, (window) => {
            const native = window?.sidebarShell?.chrome?.tooltip;
            return native?.text === expectedName && nearRect(native.rect, tip.rect) &&
              c.frame[0] + tx >= 0 && c.frame[1] + ty >= 0 &&
              c.frame[0] + tx + tw <= window.frame.width && c.frame[1] + ty + th <= window.frame.height;
          });
          out[width][dot.id] = tip;
        }
        await driver().move(c.frame[0] + 20, c.frame[1] + 120);
        await sleep(300);
      }
    } finally {
      await resize(saved);
      await sleep(600);
    }
    return out;
  });

  await rep.check("(e3) profile icons keep equal slots, dim consistently and select on a lighter tile", async () => {
    const state = await driver().state();
    const saved = { width: await savedWidth(), appearance: state.settings.appearance,
      icons: Object.fromEntries(["default", "work"].map((id) => [id, state.profiles[id].icon ?? null])) };
    const setIcon = (profileId, icon) => driver().call("sidebarProfileIcon", { profileId, icon });
    const out = {};
    try {
      await resize(240);
      await driver().switchProfile("default");
      const column = await col();
      await driver().move(column.frame[0] + 20, column.frame[1] + 120);
      await sleep(800);
      for (const theme of ["dark", "light"]) {
        await driver().window.settings({ appearance: theme });
        await setIcon("default", "symbol:star.fill");
        await sleep(600);
        out[theme] = [];
        for (const icon of ["symbol:briefcase.fill", "🧭", null]) {
          await setIcon("work", icon);
          await sleep(300);
          const c = await col();
          const dots = c.chrome.dots;
          const selected = dots.find((dot) => dot.id === "default"), other = dots.find((dot) => dot.id === "work");
          for (const dot of dots) if (dot.hidden || dot.rect[2] !== 24 || dot.rect[3] !== 24) throw new Error(`unequal/hidden profile slot: ${JSON.stringify(dot)}`);
          for (let i = 1; i < dots.length; i++) if (Math.abs(dots[i].rect[0] - dots[i - 1].rect[0] - 28) > 0.5) throw new Error(`uneven profile spacing: ${JSON.stringify(dots)}`);
          if (selected.icon !== "symbol:star.fill" || !selected.selected || selected.glyphOpacity !== 1 || other.selected || Math.abs(other.glyphOpacity - 0.65) > 1e-6 || other.icon !== icon) throw new Error(`profile identity/emphasis: ${JSON.stringify(dots)}`);
          const [r, g, b, a] = selected.fill;
          if ([r, g, b].some((channel) => Math.abs(channel - 1) > 1e-6) || Math.abs(a - (theme === "dark" ? 0.16 : 0.55)) > 1e-6) throw new Error(`selection must composite lighter: ${JSON.stringify(selected)}`);
          const [x, y] = centre(c, other.rect);
          await driver().move(x, y);
          await sleep(100);
          const hovered = (await col()).chrome.dots.find((dot) => dot.id === "work");
          if (hovered.selected || Math.abs(hovered.glyphOpacity - 0.85) > 1e-6 || hovered.icon !== icon) throw new Error(`hover changed selection or identity: ${JSON.stringify(hovered)}`);
          await driver().move(c.frame[0] + 20, c.frame[1] + 120);
          await sleep(100);
          out[theme].push({ selected, other, hovered });
        }
      }
    } finally {
      for (const [id, icon] of Object.entries(saved.icons)) await setIcon(id, icon);
      await driver().call("sidebarAppearance", { appearance: saved.appearance ?? null });
      await resize(saved.width);
      await sleep(700);
    }
    return out;
  });
  await canary("(e3)");

  await rep.check("(e4) overflow scroll keeps its gestures at both edges without switching profiles", async () => {
    const saved = await savedWidth();
    const out = [];
    try {
      await driver().call("sidebarOverflowProfiles", { add: true });
      await resize(160);
      await driver().switchProfile("default");
      await sleep(1200);
      const c = await col();
      if (c.chrome.profileSwitcher || c.chrome.dots.length < 8 || c.chrome.dots.some((dot) => dot.hidden || dot.rect[2] !== 24)) throw new Error(`overflow must retain slots: ${JSON.stringify(c.chrome)}`);
      const x = c.frame[0] + c.frame[2] / 2, y = c.frame[1] + c.frame[3] - 20;
      for (const trackpad of [false, true]) {
        const positions = [];
        for (const dx of [-1000, -1000, 1000, 1000]) {
          const event = await driver().call("sidebarScrollGesture", { x, y, dx, trackpad });
          if (event.error || !event.eventCount) throw new Error(JSON.stringify(event));
          await sleep(250);
          const { profileId } = await chromeState();
          if (profileId !== "default") throw new Error(`overflow gesture paged to ${profileId}`);
          positions.push((await col()).chrome.dots[0].rect[0]);
        }
        if (Math.abs(positions[0] - positions[1]) > 0.5 || Math.abs(positions[2] - positions[3]) > 0.5 || positions[2] - positions[0] < 28) throw new Error(`overflow did not scroll and clamp: ${JSON.stringify({ trackpad, positions })}`);
        out.push({ trackpad, positions });
      }
    } finally {
      await driver().switchProfile("default");
      await driver().call("sidebarOverflowProfiles", { add: false });
      await resize(saved);
      await sleep(1000);
    }
    return out;
  });
  await canary("(e4)");

  await rep.check("(f) a drop on the header and on the footer opens a tab", async () => {
    const out = {};
    const column = await col();
    const x = sidebarPointX(column);
    for (const [slot, y] of [["header", column.frame[1] + 30], ["footer", column.frame[1] + column.frame[3] - 12]]) {
      const before = Object.keys((await driver().state()).tabs).length;
      await driver().call("sidebarLinkDrop", { phase: "move", slot, x, y });
      try {
        await sleep(400);
        await driver().call("sidebarLinkDrop", { phase: "drop", slot, x, y });
        const shot = await untilSnapshot(`${slot} drop adds a tab`, (_, snapshot) => snapshot.tabs.length === before + 1);
        out[slot] = shot.tabs.length - before;
      } finally {
        await driver().call("sidebarLinkDrop", { phase: "cancel", slot, x, y });
      }
    }
    return out;
  });
  await canary("(f)");

  await rep.check("(f2) a native tab drag from another window glows the sidebar it reaches, until the drop", async () => {
    const column = await col();
    const x = sidebarPointX(column), y = Math.round(column.frame[1] + column.frame[3] / 2);
    const opposite = sidebarPosition !== "right";
    const { windowId, tabId } = await driver().call("sidebarDragWindow", { opposite });
    const glow = [];
    let moved = false;
    let after;
    try {
      await sleep(2500);
      await driver(windowId).call("sidebarDragToWindow", { targetWindowId: "w1", tabId, x, y, opposite });
      const deadline = Date.now() + 2800;
      while (Date.now() < deadline) {
        glow.push((await col())?.chrome?.dropGlow ?? null);
        await sleep(35);
      }
      after = (await col())?.chrome?.dropGlow;
      moved = (await driver().state()).windows.w1.tabIds.includes(tabId);
    } finally {
      await driver(windowId).window.command("closeWindow");
      await sleep(900);
    }
    if (!moved || !glow.some((value) => value > 0.9) || !(after < 0.1)) {
      throw new Error(JSON.stringify({ moved, after, glow: [...new Set(glow)] }));
    }
    return { peak: Math.max(...glow.filter((value) => value !== null)), after, samples: glow.length };
  });
  await canary("(f2)");

  await rep.check("(g) top tabs hide the sidebar and returning restores one column", async () => {
    const before = await layout();
    await driver().window.settings({ tabLayout: "top" });
    const off = await untilSnapshot("column hidden with top tabs", (window) => window?.sidebarShell?.hidden === true);
    await driver().window.settings({ tabLayout: "sidebar" });
    await checkColumn("column restored with sidebar tabs");
    await assertSidebarPosition(inst);
    const back = await col();
    const after = await layout();
    if (back?.hidden !== false || !back?.chrome || before.nativeLayoutChrome.column !== after.nativeLayoutChrome.column ||
      after.layoutControllerSubscriptions !== 1 || after.nativeLayoutChrome.childStoreSubscriptions !== 0) {
      throw new Error(JSON.stringify({ off: off.windows[0].sidebarShell, back, before, after }));
    }
    return { hidden: off.windows[0].sidebarShell.hidden, back: !!back.chrome };
  });

  await rep.check("(h) a drag, the icons-only command and a relaunch each keep to their own window", async () => {
    const twoWindows = session(sidebarSession({
      windows: [{ id: "w1", frame: [80, 80, 1280, 800] }, { id: "w2", frame: [120, 120, 1200, 760] }],
      tabs: [{ id: "a", windowId: "w1", url: "about:blank", title: "A" }, { id: "b", windowId: "w2", url: "about:blank", title: "B" }],
      settings: { sidebarWidth: 238, sidebarIconsOnly: false, warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
    }));
    const twoWindowData = join(scratch, "two-window-data");
    await inst.quit();
    await start(twoWindowData, twoWindows);
    const widths = async () => (await Promise.all([col("w1"), col("w2")])).map((column) => column?.frame?.[2]);
    const matchesColumns = async (what, expected) => {
      let columns;
      await untilSnapshot(what, async (_, snapshot) => {
        columns = await widths();
        return expected.every((width, index) => {
          const native = snapshot.windows.find((window) => window.id === "w" + (index + 1))?.sidebarShell?.frame?.[2];
          return Math.abs(columns[index] - width) <= 0.5 && Math.abs(native - columns[index]) <= 0.5;
        });
      }, 5000, null);
      return columns;
    };
    const before = await matchesColumns("both columns at the saved width", [238, 238]);
    const c = await col("w1");
    const [x, y] = centre(c, c.chrome.resize);
    await driver().mouse("down", x, y);
    try {
      await driver().mouse("dragged", x + sidebarDirection * 20, y);
      await driver().mouse("dragged", x + sidebarDirection * 40, y);
      await sleep(200);
    } finally {
      await driver().mouse("up", x + sidebarDirection * 40, y);
    }
    await sleep(800);
    const dragged = await widths();
    if (!(dragged[0] > before[0] + 30)) throw new Error(`the drag in w1 didn't widen it: ${JSON.stringify({ before, dragged })}`);
    const resized = await matchesColumns("w1 wider after its drag, w2 as it was", [dragged[0], 238]);
    await driver().call("sidebarIcons");
    const iconsOnly = await matchesColumns("w1 icons-only, w2 as it was", [42, 238]);
    await inst.quit();
    await start(twoWindowData);
    const relaunched = await matchesColumns("each window's sidebar after a relaunch", [42, 238]);
    await driver().call("sidebarIcons");
    const back = await matchesColumns("w1 back to its own dragged width", [dragged[0], 238]);
    return { before, dragged, resized, iconsOnly, relaunched, back };
  });
} catch (e) {
  rep.record("run", { error: e });
} finally {
  await inst?.quit().catch(() => {});
  if (!keep && rep.disposable) rmSync(scratch, { recursive: true, force: true });
}
const failed = rep.results.filter((r) => !r.ok);
console.log(`${rep.results.length - failed.length}/${rep.results.length} passed${failed.length ? `; log ${rep.logFile}` : ""}`);
process.exit(failed.length ? 1 : 0);
