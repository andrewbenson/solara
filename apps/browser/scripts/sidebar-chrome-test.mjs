import { jsLiteral } from "../../../scripts/lib/evalArgs.mjs";
import { isDeepStrictEqual } from "node:util";
import { sidebarPosition, sidebarPositionSpecified, sidebarDirection, sidebarSession, sidebarPointX, assertSidebarPosition, assertSidebarTrafficLights } from "./sidebar-position-test.mjs";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launchWithReactNative as launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error(`usage: node sidebar-chrome-test.mjs <Debug Solara.app> [--keep-data]

The native sidebar column's own chrome, with the window shell, sidebar and top strip switches on:
the blank header drags the window and a double-click there does what the titlebar's does; the sidebar address bar sits
in the header's slot, survives toggling it out and back and a reload, and opens its dropdown; the header's and the
footer's downloads buttons open the downloads list; the resize handle drags the width live, keeps it on release and
resets it on a double-click; the footer's profile dots switch profiles; a drop on the header or the footer opens a tab,
and a tab dragged over the window lights the native drop glow; with top tabs the column and its chrome go away. A click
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
const HELPERS = `
const C = globalThis.expo.modules.SolaraCEF;
const H = globalThis.expo.modules.SolaraHosted;
const st = () => ac.store.getState();
const settle = (ms) => new Promise((r) => setTimeout(r, ms));
const win = () => C.chromeWindows().then((ws) => ws.find((w) => w.hasRoot).window);
const act = (a) => win().then((n) => C.devWindow(n, a));
const frame = () => win().then((n) => C.chromeWindows().then((ws) => ws.find((w) => w.window === n).frame));
const col = (id = "w1") => H.sidebarShell(id).then((d) => JSON.parse(d));
const savedWidth = (id = "w1") => st().windows[id].sidebarWidth ?? st().settings.sidebarWidth ?? 190;
const click = (x, y, n = 1) => act("mouse:down:" + x + "," + y + "," + n).then(() => settle(30)).then(() => act("mouse:up:" + x + "," + y + "," + n)).then(() => settle(60));
`;
const centre = (c, r) => [Math.round(c.frame[0] + r[0] + r[2] / 2), Math.round(c.frame[1] + r[1] + r[3] / 2)];
let inst = null;
let nativePollDeadline = 0;
const run = (body) => {
  if (nativePollDeadline && nativePollDeadline - Date.now() < 1000) throw new Error("native comparison has less than 1000 ms remaining");
  return inst.eval(`${HELPERS}\n${body}`, { timeout: nativePollDeadline ? 1000 : 30000 });
};
const untilSnapshot = async (what, accept, ms = 5000, windowId = "w1") => {
  const end = Date.now() + ms;
  let last;
  while (end - Date.now() >= 1000) {
    if (!inst.alive) throw new Error(`${what}: instance exited`);
    last = await inst.snapshot(windowId ? { windowId } : {}, { timeout: 1000 }).catch((error) => ({ error: error.message }));
    if (Date.now() >= end) break;
    nativePollDeadline = end;
    try {
      if (!last.error && last.consistent && await accept(last.windows.find((w) => w.id === "w1"), last) && Date.now() < end) return last;
    } finally {
      nativePollDeadline = 0;
    }
    await sleep(100);
  }
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};
const nearRect = (a, b) => Array.isArray(a) && Array.isArray(b) && a.length === b.length && a.every((v, i) => Number.isFinite(v) && Number.isFinite(b[i]) && Math.abs(v - b[i]) <= 0.5);
const checkColumn = (what) => untilSnapshot(what, async (window) => {
  const column = await run(`return col();`);
  const read = window?.sidebarShell;
  return read && column && nearRect(read.frame, column.frame) && read.chrome?.header === column.chrome?.header &&
    isDeepStrictEqual(read.chrome?.dots?.map((dot) => dot.id), column.chrome?.dots?.map((dot) => dot.id));
});

const canary = async (after) => {
  const r = await run(`return col().then((c) => { const d = c.chrome.dots.find((d) => d.id === "work"); const x = Math.round(c.frame[0] + d.rect[0] + d.rect[2] / 2), y = Math.round(c.frame[1] + d.rect[1] + d.rect[3] / 2);
    return click(x, y).then(() => settle(1000)).then(() => st().windows.w1.profileId); });`).catch((e) => String(e));
  if (r === "work") await untilSnapshot("profile dot after " + after, (window) => window?.profileId === r);
  await run(`st().switchProfile("w1", "default"); return settle(1000);`);
  rep.record("canary after " + after, r === "work" ? { evidence: r } : { error: new Error(String(r)) });
};
try {
  inst = await launch(resolve(appArg), {
    data: join(scratch, "data"),
    fresh: true,
    session: fixture,
    onboarded: true,
    env: { SOLARA_NATIVE_SHELL: "1", SOLARA_NATIVE_TOP_STRIP: "1" },
    ready: "return !!ac.store.getState().windows.w1",
  });
  await sleep(2500);
  const c0 = await run(`return col();`);
  if (!c0?.chrome) throw new Error(`no native chrome: ${JSON.stringify(c0)}`);
  await checkColumn("sidebar column at launch", c0);
  await assertSidebarPosition(inst);
  await assertSidebarTrafficLights(inst);

  await canary("launch");
  await rep.check("(a) the blank header drags the window, and a double-click acts as the titlebar's", async () => {
    await run(`st().updateSettings({ addressBar: "toolbar" }); return settle(900);`);
    const beforeDrag = await untilSnapshot("header drag counter before click", (_, snapshot) => Number.isInteger(snapshot.windowDragCount));
    const beforeCount = beforeDrag.windowDragCount;
    const header = await run(`return col();`);
    const hx = Math.round(header.frame[0] + header.frame[2] - 18), hy = Math.round(header.frame[1] + 20);
    const out = await run(`const x = ${jsLiteral(hx)}, y = ${jsLiteral(hy)};
      const o = {};
      return act("hit:" + x + "," + y).then((h) => { o.hit = h; return act("windowDrags"); })
        .then(() => click(x, y)).then(() => settle(300)).then(() => act("windowDrags")).then((d) => { o.drags = Number(String(d).split("\\n")[0]); return frame(); })
        .then((f) => { o.before = f; return o; });`);
    await untilSnapshot("header drag counter after click", (_, snapshot) => snapshot.windowDragCount - beforeCount === out.drags);
    out.after = await run(`return click(${jsLiteral(hx)}, ${jsLiteral(hy)}).then(() => click(${jsLiteral(hx)}, ${jsLiteral(hy)}, 2)).then(() => settle(900)).then(frame);`);
    if (!/SidebarChromeView/.test(out.hit) || out.drags !== 1 || isDeepStrictEqual(out.after, out.before)) throw new Error(JSON.stringify(out));
    const afterFrame = out.after.replace(/[{}]/g, "").split(",").map(Number);
    await untilSnapshot("header drag window frame", (window) => window?.sidebarShell?.chrome?.header === 46 &&
      Math.abs(window.frame.width - afterFrame[2]) <= 0.5 && Math.abs(window.frame.height - afterFrame[3]) <= 0.5);
    const zoomed = await run(`return col();`);
    const zx = Math.round(zoomed.frame[0] + zoomed.frame[2] - 18), zy = Math.round(zoomed.frame[1] + 20);
    await run(`return click(${jsLiteral(zx)}, ${jsLiteral(zy)}).then(() => click(${jsLiteral(zx)}, ${jsLiteral(zy)}, 2)).then(() => settle(900)).then(() => { st().updateSettings({ addressBar: "sidebar" }); return settle(900); });`);
    return out;
  });
  await canary("(a)");

  await rep.check("(b) the address bar sits in the slot, survives toggling out and back and a reload, and opens the dropdown", async () => {
    const sample = () => run(`return globalThis.expo.modules.SolaraSidebarAddressBar.sample("w1").then((s) => s && JSON.parse(s));`);
    let first;
    await untilSnapshot("sidebar address at launch", async (window) => {
      first = await sample();
      return window?.sidebarAddressBar?.claimed === first?.claimed && window?.sidebarAddressBar?.inWindow === first?.inWindow;
    });
    await run(`st().updateSettings({ addressBar: "toolbar" }); return settle(900);`);
    let off;
    await untilSnapshot("address bar outside sidebar", async (window) => {
      off = await run(`return col().then((c) => c?.chrome?.header ?? null);`);
      return window?.sidebarShell?.chrome?.header === off && (window?.sidebarAddressBar == null || window.sidebarAddressBar.claimed === false);
    });
    await run(`st().updateSettings({ addressBar: "sidebar" }); return settle(900);`);
    let back;
    await untilSnapshot("address bar restored", async (window) => {
      back = await sample();
      return window?.sidebarAddressBar?.claimed === back?.claimed && window?.sidebarAddressBar?.inWindow === back?.inWindow;
    });
    await run(`ac.reload?.(); return settle(3000);`).catch(() => null);
    await sleep(2000);
    let reloaded;
    await untilSnapshot("address bar after reload", async (window) => {
      reloaded = await sample();
      return window?.sidebarAddressBar?.claimed === reloaded?.claimed && window?.sidebarAddressBar?.inWindow === reloaded?.inWindow;
    });
    let c = await run(`return col();`);
    const opened = await run(`const [x, y] = [${jsLiteral(Math.round(c.frame[0] + 80))}, ${jsLiteral(Math.round(c.frame[1] + 62))}];
      return click(x, y).then(() => settle(700)).then(() => ({ panel: !!st().windowUi.w1?.panel.open }));`);
    await untilSnapshot("address panel opened", async (window) => {
      c = await run(`return col();`);
      return window?.sidebarShell?.chrome?.header === c?.chrome?.header;
    });
    await run(`st().closePanel("w1"); return settle(400);`);
    const out = { first, off, back, reloaded, header: c?.chrome?.header, opened };
    for (const s of [first, back, reloaded]) if (!s?.claimed || !s?.inWindow) throw new Error(JSON.stringify(out));
    if (off !== 46 || out.header !== 80 || !opened.panel) throw new Error(JSON.stringify(out));
    return out;
  });
  await canary("(b)");

  await rep.check("(c) the downloads buttons open the downloads list", async () => {
    const out = {};
    await run(`st().upsertDownload({ id: "d1", url: "https://example.com/a.pdf", filename: "a.pdf", path: "/tmp/a.pdf", state: "finished", paused: false, received: 1, total: 1, speed: 0, mimeType: "application/pdf" }); return settle(300).then(() => { st().setDownloadsOpen("w1", false); return settle(900); });`);
    await untilSnapshot("seeded download", (_, state) => state.downloads.count === 1 && state.downloads.finished === 1);
    for (const mode of ["sidebar", "toolbar"]) {
      await run(`st().updateSettings({ addressBar: ${jsLiteral(mode)} }); return settle(900);`);
      const c = await run(`return col();`);
      const r = c?.chrome?.headerDownloads ?? c?.chrome?.footerDownloads;
      if (!r) { out[mode] = { missing: c?.chrome }; continue; }
      await checkColumn(`downloads button in ${mode}`, c);
      await assertSidebarTrafficLights(inst);
      const [x, y] = centre(c, r);
      out[mode] = await run(`return click(${jsLiteral(x)}, ${jsLiteral(y)}).then(() => settle(500)).then(() => !!st().windowUi.w1?.downloadsOpen);`);
      await untilSnapshot(`downloads open in ${mode}`, (window) => window?.overlays?.some((overlay) => overlay.kind === "downloads"));
      await run(`st().setDownloadsOpen("w1", false); return settle(300);`);
    }
    await run(`st().removeDownload("d1"); st().updateSettings({ addressBar: "sidebar" }); return settle(900);`);
    if (out.sidebar !== true || out.toolbar !== true) throw new Error(`seed a download first if a button is missing: ${JSON.stringify(out)}`);
    return out;
  });
  await canary("(c)");

  await rep.check("(d) the resize handle drags the width live, keeps it on release, and a double-click resets it", async () => {
    const c = await run(`return col();`);
    const [x, y] = centre(c, c.chrome.resize);
    if (sidebarPositionSpecified) {
      const edge = c.frame[0] + (sidebarPosition === "right" ? 0 : c.frame[2]);
      if (Math.abs(x - edge) > c.chrome.resize[2]) throw new Error(`resize handle is not on the inward edge: ${JSON.stringify(c)}`);
    }
    const out = await run(`const o = { saved: savedWidth() };
      return act(${jsLiteral(`mouse:down:${x},${y},1`)}).then(() => act(${jsLiteral(`mouse:dragged:${x + sidebarDirection * 20},${y}`)})).then(() => act(${jsLiteral(`mouse:dragged:${x + sidebarDirection * 40},${y}`)})).then(() => settle(200))
        .then(() => col()).then((c) => ({ ...o, live: c.frame[2] }));`);
    try {
      await untilSnapshot("sidebar resize live width", async (window) => {
        const column = await run(`return col();`);
        return Math.abs(window?.sidebarChromeMetrics?.liveWidth - column?.frame?.[2]) <= 0.5 &&
          Math.abs(window?.sidebarChromeMetrics?.liveWidth - out.live) <= 0.5 &&
          Math.abs(window?.sidebarChromeMetrics?.committedWidth - out.saved) <= 0.5;
      });
    } finally {
      await run(`return act(${jsLiteral(`mouse:up:${x + sidebarDirection * 40},${y},1`)}).then(() => settle(500));`);
    }
    await untilSnapshot("sidebar resize committed width", async (window) => {
      Object.assign(out, await run(`const committed = savedWidth(); return col().then((c) => ({ committed, after: c.frame[2] }));`));
      return Math.abs(window?.sidebarChromeMetrics?.liveWidth - out.after) <= 0.5 &&
        Math.abs(window?.sidebarChromeMetrics?.committedWidth - out.committed) <= 0.5;
    });
    out.reset = await run(`return click(${jsLiteral(x + sidebarDirection * 40)}, ${jsLiteral(y)}).then(() => click(${jsLiteral(x + sidebarDirection * 40)}, ${jsLiteral(y)}, 2)).then(() => settle(600)).then(() => savedWidth());`);
    if (!(out.live > out.saved + 30) || !(Math.abs(out.committed - out.after) < 1) || out.reset !== 190) throw new Error(JSON.stringify(out));
    await untilSnapshot("sidebar resize reset", async (window) => {
      const read = await run(`const committed = savedWidth(); return col().then((c) => ({ committed, after: c.frame[2] }));`);
      return Math.abs(window?.sidebarShell?.frame?.[2] - out.reset) <= 0.5 &&
        Math.abs(window?.sidebarChromeMetrics?.committedWidth - out.reset) <= 0.5 &&
        Math.abs(window?.sidebarShell?.frame?.[2] - read.after) <= 0.5 &&
        Math.abs(window?.sidebarChromeMetrics?.committedWidth - read.committed) <= 0.5;
    });
    return out;
  });
  await canary("(d)");

  await rep.check("(e) the footer's profile dots switch profiles", async () => {
    const c = await run(`return col();`);
    if (Math.abs(c.list[1] + c.list[3] - c.frame[1] - c.frame[3]) > 0.5 || Math.abs(c.bottom - c.chrome.footer) > 0.5) {
      throw new Error(`the overflowing list must extend behind the live footer: ${JSON.stringify(c)}`);
    }
    const dot = c.chrome.dots.find((d) => d.id === "work");
    if (!dot) throw new Error(`no dot: ${JSON.stringify(c.chrome.dots)}`);
    const [x, y] = centre(c, dot.rect);
    const out = await run(`return click(${jsLiteral(x)}, ${jsLiteral(y)}).then(() => settle(1200)).then(() => st().windows.w1.profileId);`);
    await untilSnapshot("profile dot selects work", (window) => window?.profileId === out);
    await run(`st().switchProfile("w1", "default"); return settle(1200);`);
    if (out !== "work") throw new Error(`profile ${out}`);
    return out;
  });
  await canary("(e)");

  await rep.check("(e2) profile tooltips show name and shortcut above the bar within both sidebar widths", async () => {
    const saved = await run(`return savedWidth();`);
    const out = {};
    try {
      for (const width of [160, 400]) {
        await run(`st().setWindowSidebar("w1", { sidebarWidth: ${jsLiteral(width)}, sidebarIconsOnly: false }); return settle(600);`);
        await untilSnapshot(`tooltip sidebar width ${width}`, (window) => Math.abs(window?.sidebarShell?.frame?.[2] - width) <= 0.5);
        const c = await run(`return col();`);
        out[width] = {};
        for (const [index, dot] of c.chrome.dots.entries()) {
          if (dot.hidden) throw new Error(`profile ${dot.id} hidden at width ${width}`);
          const [x, y] = centre(c, dot.rect);
          const expectedName = await run(`return st().profiles[${jsLiteral(dot.id)}]?.name;`);
          const tip = await run(`const end = Date.now() + 3000;
            const poll = () => ac.shell.devSetPointer("w1", { x: ${jsLiteral(x)}, y: ${jsLiteral(y)} }).then(() => act(${jsLiteral(`mouse:moved:${x},${y}`)})).then(() => settle(150)).then(() => col()).then((c) => {
              const t = c.chrome.tooltip;
              if (t && t.text === ${jsLiteral(expectedName)}) return t;
              if (Date.now() > end) return { missing: true };
              return poll();
            });
            return poll();`);
          if (tip.missing) throw new Error(`no tooltip over ${dot.id} at width ${width}`);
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
        await run(`return ac.shell.devSetPointer("w1", { x: ${jsLiteral(c.frame[0] + 20)}, y: ${jsLiteral(c.frame[1] + 120)} }).then(() => act(${jsLiteral(`mouse:moved:${c.frame[0] + 20},${c.frame[1] + 120}`)})).then(() => settle(300));`);
      }
    } finally {
      await run(`st().setWindowSidebar("w1", { sidebarWidth: ${jsLiteral(saved)}, sidebarIconsOnly: false }); return settle(600);`);
    }
    return out;
  });

  await rep.check("(e3) profile icons keep equal slots, dim consistently and select on a lighter tile", async () => {
    const saved = await run(`return { width: savedWidth(), appearance: st().settings.appearance, profiles: ["default", "work"].map((id) => ({ id, icon: st().profiles[id].icon ?? null, color: st().profiles[id].color })) };`);
    const out = {};
    try {
      await run(`st().setWindowSidebar("w1", { sidebarWidth: 240, sidebarIconsOnly: false }); st().switchProfile("w1", "default"); return settle(800);`);
      for (const theme of ["dark", "light"]) {
        await run(`st().updateSettings({ appearance: ${jsLiteral(theme)} }); st().updateProfile("default", { icon: "symbol:star.fill" }); return settle(600);`);
        out[theme] = [];
        for (const icon of ["symbol:briefcase.fill", "🧭", null]) {
          await run(`st().updateProfile("work", { icon: ${jsLiteral(icon)} }); return settle(300);`);
          const c = await run(`return col();`);
          const dots = c.chrome.dots;
          const selected = dots.find((dot) => dot.id === "default"), other = dots.find((dot) => dot.id === "work");
          for (const dot of dots) if (dot.hidden || dot.rect[2] !== 24 || dot.rect[3] !== 24) throw new Error(`unequal/hidden profile slot: ${JSON.stringify(dot)}`);
          for (let i = 1; i < dots.length; i++) if (Math.abs(dots[i].rect[0] - dots[i - 1].rect[0] - 28) > 0.5) throw new Error(`uneven profile spacing: ${JSON.stringify(dots)}`);
          if (selected.icon !== "symbol:star.fill" || !selected.selected || selected.glyphOpacity !== 1 || other.selected || Math.abs(other.glyphOpacity - 0.65) > 1e-6 || other.icon !== icon) throw new Error(`profile identity/emphasis: ${JSON.stringify(dots)}`);
          const [r, g, b, a] = selected.fill;
          if ([r, g, b].some((channel) => Math.abs(channel - 1) > 1e-6) || Math.abs(a - (theme === "dark" ? 0.16 : 0.55)) > 1e-6) throw new Error(`selection must composite lighter: ${JSON.stringify(selected)}`);
          const [x, y] = centre(c, other.rect);
          await run(`return ac.shell.devSetPointer("w1", { x: ${jsLiteral(x)}, y: ${jsLiteral(y)} }).then(() => act(${jsLiteral(`mouse:moved:${x},${y}`)})).then(() => settle(100));`);
          const hovered = await run(`return col().then((c) => c.chrome.dots.find((dot) => dot.id === "work"));`);
          if (hovered.selected || Math.abs(hovered.glyphOpacity - 0.85) > 1e-6 || hovered.icon !== icon) throw new Error(`hover changed selection or identity: ${JSON.stringify(hovered)}`);
          await run(`return ac.shell.devSetPointer("w1", { x: ${jsLiteral(c.frame[0] + 20)}, y: ${jsLiteral(c.frame[1] + 120)} }).then(() => act(${jsLiteral(`mouse:moved:${c.frame[0] + 20},${c.frame[1] + 120}`)})).then(() => settle(100));`);
          out[theme].push({ selected, other, hovered });
        }
      }
    } finally {
      await run(`for (const profile of ${jsLiteral(saved.profiles)}) { const { id, ...values } = profile; st().updateProfile(id, values); } st().updateSettings({ appearance: ${jsLiteral(saved.appearance)} }); st().setWindowSidebar("w1", { sidebarWidth: ${jsLiteral(saved.width)}, sidebarIconsOnly: false }); return settle(700);`);
    }
    return out;
  });
  await canary("(e3)");

  await rep.check("(e4) overflow scroll keeps its gestures at both edges without switching profiles", async () => {
    const saved = await run(`return { width: savedWidth(), ids: st().profileOrder.slice() };`);
    const out = [];
    try {
      await run(`for (let i = 0; i < 6; i++) st().createProfile({ name: "Overflow " + i, icon: i % 2 ? "🧭" : "symbol:briefcase.fill", shareWith: "default" }); st().setWindowSidebar("w1", { sidebarWidth: 160, sidebarIconsOnly: false }); st().switchProfile("w1", "default"); return settle(1200);`);
      const c = await run(`return col();`);
      if (c.chrome.profileSwitcher || c.chrome.dots.length < 8 || c.chrome.dots.some((dot) => dot.hidden || dot.rect[2] !== 24)) throw new Error(`overflow must retain slots: ${JSON.stringify(c.chrome)}`);
      const x = c.frame[0] + c.frame[2] / 2, y = c.frame[1] + c.frame[3] - 20;
      for (const trackpad of [false, true]) {
        const positions = [];
        for (const dx of [-1000, -1000, 1000, 1000]) {
          const steps = trackpad ? [{ phase: "began", dx: 0, dy: 0, dispatch: "app" }, { phase: "changed", dx, dy: 0, dispatch: "app" }, { phase: "ended", dx: 0, dy: 0, dispatch: "app" }] : [{ phase: "wheel", dx, dy: 0, dispatch: "app" }];
          const result = await run(`return win().then((number) => globalThis.expo.modules.SolaraSwipe.devSimulate(${jsLiteral(x)}, ${jsLiteral(y)}, number, ${jsLiteral(steps)}, true)).then(() => settle(250)).then(() => col()).then((column) => ({ id: st().windows.w1.profileId, dots: column.chrome.dots }));`);
          if (result.id !== "default") throw new Error(`overflow gesture paged to ${result.id}`);
          positions.push(result.dots[0].rect[0]);
        }
        if (Math.abs(positions[0] - positions[1]) > 0.5 || Math.abs(positions[2] - positions[3]) > 0.5 || positions[2] - positions[0] < 28) throw new Error(`overflow did not scroll and clamp: ${JSON.stringify({ trackpad, positions })}`);
        out.push({ trackpad, positions });
      }
    } finally {
      await run(`st().switchProfile("w1", "default"); for (const id of st().profileOrder.slice()) if (!${jsLiteral(saved.ids)}.includes(id)) st().deleteProfile(id); st().setWindowSidebar("w1", { sidebarWidth: ${jsLiteral(saved.width)}, sidebarIconsOnly: false }); return settle(1000);`);
    }
    return out;
  });
  await canary("(e4)");

  await rep.check("(f) a drop on the header and on the footer opens a tab, with the native glow", async () => {
    const out = {};
    const column = await run(`return col();`);
    const dropX = sidebarPointX(column);
    for (const [name, y] of [["header", column.frame[1] + 30], ["footer", column.frame[1] + column.frame[3] - 12]]) {
      out[name] = await run(`const FD = ac.shell.devFileDrag; const before = Object.keys(st().tabs).length;
        return FD.drag("w1", "move", ${jsLiteral(dropX)}, ${jsLiteral(y)}, { urls: [${jsLiteral(`https://example.com/${name}`)}] }).then(() => settle(400))
          .then(() => FD.drag("w1", "drop", ${jsLiteral(dropX)}, ${jsLiteral(y)})).then(() => settle(900)).then(() => ({ added: Object.keys(st().tabs).length - before }));`);
    }
    await untilSnapshot("header and footer dropped tabs", async (_, state) => {
      out.total = await run(`return Object.keys(st().tabs).length;`);
      return state.tabs.length === out.total;
    });
    await run(`const T = globalThis.acTabDrag; globalThis.__dropGlowWas = T.getState(); T.setState({ overWindow: "w1" }); return true;`);
    let glowOn;
    try {
      await sleep(400);
      await untilSnapshot("sidebar drop glow on", async (window) => {
        glowOn = await run(`return col().then((c) => c.chrome.dropGlow);`);
        return Math.abs(window?.sidebarShell?.chrome?.dropGlow - glowOn) <= 0.05;
      });
    } finally {
      await run(`globalThis.acTabDrag.setState({ overWindow: globalThis.__dropGlowWas.overWindow }); return true;`);
    }
    await sleep(400);
    let glowOff;
    await untilSnapshot("sidebar drop glow off", async (window) => {
      glowOff = await run(`return col().then((c) => c.chrome.dropGlow);`);
      return Math.abs(window?.sidebarShell?.chrome?.dropGlow - glowOff) <= 0.05;
    });
    out.glow = [glowOn, glowOff];
    if (out.header.added !== 1 || out.footer.added !== 1 || !(out.glow[0] > 0.9) || !(out.glow[1] < 0.1)) throw new Error(JSON.stringify(out));
    return out;
  });
  await canary("(f)");

  await rep.check("(f2) a native tab drag from another window glows the sidebar it reaches, until the drop", async () => {
    const column = await run(`return col();`);
    const [px, py] = [sidebarPointX(column), Math.round(column.frame[1] + column.frame[3] / 2)];
    const out = await run(`const page = (n) => "data:text/html,<title>" + n + "</title>" + n;
      const f = st().windows.w1.frame;
      const right = ${jsLiteral(sidebarPosition)} !== "right";
      const w2 = st().createWindow({ frame: [right ? f[0] + f[2] - 560 : f[0], f[1] + 80, 560, 420], url: page("g1") });
      const id = st().newTab(w2, { url: page("g2"), background: true });
      const numbered = () => C.chromeWindows().then((ws) => ws.filter((w) => w.hasRoot).map((w) => ({ n: w.window, r: w.frame.match(/[-\\d.]+/g).map(Number) })));
      const pick = (ws, id) => { const g = st().windows[id].frame; return ws.find((w) => Math.abs(w.r[0] - g[0]) < 2 && Math.abs(w.r[2] - g[2]) < 2); };
      const S = globalThis.expo.modules.SolaraSidebarDrag;
      return settle(2500).then(() => Promise.all([numbered(), S.startProbe(w2).then((t) => JSON.parse(t))])).then(([ws, probe]) => {
        const a = pick(ws, "w1"), b = pick(ws, w2);
        const row = probe.items.find((i) => i.kind === "row" && i.tabIds.length === 1 && i.tabIds[0] === id);
        if (!a || !b || !row) return { error: "setup", ws, w2, row: row ?? null };
        const sx = Math.round(row.x + row.w / 2), sy = Math.round(row.y + row.h / 2);
        const tx = Math.round(a.r[0] + ${jsLiteral(px)} - b.r[0]), ty = Math.round(b.r[1] + b.r[3] - a.r[1] - a.r[3] + ${jsLiteral(py)});
        const points = [[sx, sy], [sx + 10, sy + 6], [right ? -60 : b.r[2] + 60, sy], [tx, ty], [tx + 2, ty + 2], [tx, ty]];
        const steps = [["down", points[0]]];
        for (let i = 1; i < points.length; i++) for (let k = 1; k <= 12; k++) steps.push(["dragged", [points[i - 1][0] + (points[i][0] - points[i - 1][0]) * k / 12, points[i - 1][1] + (points[i][1] - points[i - 1][1]) * k / 12]]);
        steps.push(["up", points.at(-1)]);
        const glow = [];
        const iv = setInterval(() => { void col().then((c) => glow.push(c?.chrome?.dropGlow ?? null)); }, 40);
        const start = performance.now();
        return steps.reduce((chain, [type, [x, y]], i) => chain
          .then(() => new Promise((r) => setTimeout(r, Math.max(0, start + (i ? 150 + i * 16 : 0) - performance.now()))))
          .then(() => C.devWindow(b.n, "mouse:" + type + ":" + Math.round(x * 100) / 100 + "," + Math.round(y * 100) / 100)), Promise.resolve())
          .then(() => settle(1600)).then(() => { clearInterval(iv); return col(); })
          .then((c) => ({ w2, id, glow, after: c?.chrome?.dropGlow ?? null, moved: st().windows.w1.tabIds.includes(id) }));
      });`);
    await run(`if (st().windows[${jsLiteral(out.w2 ?? "")}]) st().closeWindow(${jsLiteral(out.w2 ?? "")}); return settle(900);`);
    if (out.error || !out.moved || !out.glow.some((g) => g > 0.9) || !(out.after < 0.1)) throw new Error(JSON.stringify({ ...out, glow: [...new Set(out.glow)] }));
    return { peak: Math.max(...out.glow.filter((g) => g !== null)), after: out.after, samples: out.glow.length };
  });
  await canary("(f2)");

  await rep.check("(g) top tabs hide the sidebar and returning restores one column", async () => {
    const nativeLayout = await run(`return globalThis.expo.modules.SolaraWindowShell.nativeLayout?.("w1") ?? false;`);
    const before = nativeLayout ? await run(`return globalThis.expo.modules.SolaraWindowShell.describe("w1").then(JSON.parse);`) : null;
    await run(`st().updateSettings({ tabLayout: "top" }); return settle(1500);`);
    const off = await run(`return col();`);
    await untilSnapshot("column hidden with top tabs", (window) => nativeLayout ? window?.sidebarShell?.hidden === true : window?.sidebarShell == null);
    await run(`st().updateSettings({ tabLayout: "sidebar" }); return settle(1500);`);
    const back = await run(`return col();`);
    await checkColumn("column restored with sidebar tabs", back);
    await assertSidebarPosition(inst);
    if ((nativeLayout ? off?.hidden !== true || back?.hidden !== false : off !== null) || !back?.chrome) throw new Error(JSON.stringify({ off, back }));
    if (nativeLayout) {
      const after = await run(`return globalThis.expo.modules.SolaraWindowShell.describe("w1").then(JSON.parse);`);
      if (before.nativeLayoutChrome.column !== after.nativeLayoutChrome.column || after.layoutControllerSubscriptions !== 1 || after.nativeLayoutChrome.childStoreSubscriptions !== 0) throw new Error(JSON.stringify({ before, after }));
    }
    return { hidden: nativeLayout ? off.hidden : off === null, back: !!back.chrome };
  });

  await rep.check("(h) a drag, the icons-only command and a relaunch each keep to their own window", async () => {
    const twoWindows = session(sidebarSession({
      windows: [{ id: "w1", frame: [80, 80, 1280, 800] }, { id: "w2", frame: [120, 120, 1200, 760] }],
      tabs: [{ id: "a", windowId: "w1", url: "about:blank", title: "A" }, { id: "b", windowId: "w2", url: "about:blank", title: "B" }],
      settings: { sidebarWidth: 238, sidebarIconsOnly: false, warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
    }));
    const twoWindowLaunch = (fresh) => launch(resolve(appArg), {
      data: join(scratch, "two-window-data"),
      fresh,
      session: fresh ? twoWindows : undefined,
      onboarded: true,
      env: { SOLARA_NATIVE_SHELL: "1", SOLARA_NATIVE_TOP_STRIP: "1" },
      ready: "return !!ac.store.getState().windows.w1 && !!ac.store.getState().windows.w2",
    });
    await inst.quit();
    inst = await twoWindowLaunch(true);
    await sleep(2500);
    const widths = () => run(`return Promise.all([col("w1"), col("w2")]).then((columns) => columns.map((c) => c?.frame?.[2]));`);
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
    const c = await run(`return col("w1");`);
    const [x, y] = centre(c, c.chrome.resize);
    await run(`const w1 = () => globalThis.expo.modules.SolaraApp.devWindowLifecycle("inventory", false).then((inventory) => inventory.windows.find((w) => w.id === "w1").number);
      const drag = (a) => w1().then((n) => C.devWindow(n, a));
      return drag(${jsLiteral(`mouse:down:${x},${y},1`)}).then(() => drag(${jsLiteral(`mouse:dragged:${x + sidebarDirection * 20},${y}`)})).then(() => drag(${jsLiteral(`mouse:dragged:${x + sidebarDirection * 40},${y}`)}))
        .then(() => settle(200)).then(() => drag(${jsLiteral(`mouse:up:${x + sidebarDirection * 40},${y},1`)})).then(() => settle(800));`);
    const dragged = await widths();
    if (!(dragged[0] > before[0] + 30)) throw new Error(`the drag in w1 didn't widen it: ${JSON.stringify({ before, dragged })}`);
    const resized = await matchesColumns("w1 wider after its drag, w2 as it was", [dragged[0], 238]);
    await run(`ac.runCommand({ command: "toggleSidebarIconsOnly", arg: null, windowId: "w1" }); return settle(800);`);
    const iconsOnly = await matchesColumns("w1 icons-only, w2 as it was", [42, 238]);
    await inst.quit();
    inst = await twoWindowLaunch(false);
    await sleep(2500);
    const relaunched = await matchesColumns("each window's sidebar after a relaunch", [42, 238]);
    await run(`ac.runCommand({ command: "toggleSidebarIconsOnly", arg: null, windowId: "w1" }); return settle(800);`);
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
