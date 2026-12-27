import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error(`usage: node update-pill-test.mjs <Debug Solara.app> [--keep-data]

"New Solara Version Available", with a pending update simulated by the Debug-only devSimulatePendingUpdate (no feed,
no Sparkle): the sidebar shows the pill above its footer and the last tab scrolls clear of it; a click on the pill asks the
updater to install; the app menu shows "Restart to Update" only while one is pending; with top tabs the pill sits in
the toolbar before the extension icons and a click installs; clearing the pending update removes every one of them;
and an install that quits goes through the normal quit, so the windows and tabs come back on the next launch.`);
  process.exit(2);
}
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-update-pill-"));
const rep = reporter(join(scratch, "update-pill-test.log"), { name: "update-pill-test" });
const updateId = "std:checkForUpdates:";
const customKey = ["j", "control", "option", "command"];
const fixture = session({
  profiles: [{ id: "default", name: "Personal" }, { id: "work", name: "Work" }],
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "t0" } }],
  tabs: Array.from({ length: 40 }, (_, i) => ({ id: `t${i}`, url: "about:blank", title: `Tab ${i}`, lastActiveAt: Date.now() })),
  settings: { shortcuts: { [updateId]: customKey }, warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false, warnBeforeQuitting: false },
});
let inst = null;
const update = (action, args = {}) => inst.probe("update.fixture", { action, ...args });
const click = (x, y) => inst.probe("input.click", { windowId: "w1", x, y, asKey: true });
const sidebar = async () => (await inst.snapshot({ windowId: "w1", fields: ["windows.sidebarShell"] })).windows[0]?.sidebarShell;
const setTabLayout = async (tabLayout) => {
  const state = await inst.probe("workspace.commands", { action: "state" });
  if ((state.windows.w1.tabLayout ?? state.settings.tabLayout) !== tabLayout) {
    await inst.probe("workspace.commands", { action: "menu", windowId: "w1", command: "toggleTabLayout", argument: null });
  }
};
const until = async (what, read, accept, ms = 6000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    last = await read();
    if (accept(last)) return last;
    await sleep(150);
  }
  throw new Error(`${what}: ${JSON.stringify(last)}`);
};
const env = { SOLARA_NATIVE_SHELL: "1", SOLARA_NATIVE_TOP_STRIP: "1" };

try {
  inst = await launch(resolve(appArg), { data: join(scratch, "data"), fresh: true, session: fixture, onboarded: true, env, probe: true });
  await inst.waitForSnapshot({ windowId: "w1" }, ({ windows }) => Boolean(windows[0]?.sidebarShell?.chrome));
  const before = await sidebar();
  if (!before?.chrome) throw new Error(`no native sidebar chrome: ${JSON.stringify(before)}`);

  await rep.check("(a) nothing shows while no update is pending", async () => {
    const [column, state] = await Promise.all([sidebar(), update("state")]);
    const out = { update: column.chrome.update, menu: state.menu };
    if (out.update !== null || out.menu !== false) throw new Error(JSON.stringify(out));
    return out;
  });

  await rep.check("(b) a pending update puts the pill above the footer and the last tab scrolls clear and accepts a click", async () => {
    await update("simulate", { mode: "count" });
    const c = await until("pill", sidebar, (c) => c?.chrome?.update?.rect && c.bottom === before.bottom + 38);
    const [, y, w, h] = c.chrome.update.rect;
    const pillTop = c.frame[1] + y;
    const last = fixture.tabs.at(-1).id;
    const lastRow = async () => {
      const { windows } = await inst.snapshot({ windowId: "w1", tabDrag: true, fields: ["windows.sidebarDrag"] });
      const drag = windows[0]?.sidebarDrag;
      return drag?.scrollY > 0 && drag.items.find((item) => item.kind === "row" && item.tabIds.includes(last));
    };
    await inst.probe("sidebar.driver", { action: "scroll", windowId: "w1", y: 100000 });
    const row = await until("last tab scrolled clear", lastRow, (r) => r && r.y >= c.list[1] && r.y + r.h <= pillTop + 0.5);
    const out = { text: c.chrome.update.text, rect: c.chrome.update.rect, footer: c.chrome.footer, row, pillTop, width: c.frame[2] };
    if (out.text !== "New Solara Version Available" || h !== 30 || w !== c.frame[2] - 16 || c.chrome.footer !== before.chrome.footer + 38)
      throw new Error(JSON.stringify(out));
    const active = async () => (await inst.probe("workspace.commands", { action: "state" })).windows.w1.activeTabIds.default;
    if (await active() === last) throw new Error("Last tab already active");
    const { hit } = await click(row.x + row.w / 2, row.y + row.h / 2);
    if (!/TabRowView/.test(hit)) throw new Error(JSON.stringify({ hit, row }));
    await until("last tab selected", active, (id) => id === last);
    return out;
  });

  await rep.check("(c) the app menu offers Restart to Update while it is pending", async () => {
    const { menu } = await update("state");
    if (menu !== true) throw new Error(String(menu));
    return { menu };
  });

  await rep.check("(d) a click on the sidebar pill asks the updater to install", async () => {
    const c = await sidebar();
    const [x, y, w, h] = c.chrome.update.rect;
    const at = [Math.round(c.frame[0] + x + w / 2), Math.round(c.frame[1] + y + h / 2)];
    const { hit } = await click(...at);
    const { count } = await until("sidebar install request", () => update("state"), ({ count }) => count >= 1);
    if (!/SidebarUpdatePill/.test(String(hit)) || count !== 1) throw new Error(JSON.stringify({ hit, count, at }));
    return { hit: String(hit).split("\n")[0], count };
  });

  await rep.check("(e) with top tabs the pill sits in the toolbar and a click installs", async () => {
    await setTabLayout("top");
    const wide = await until("toolbar pill", () => update("frame"), (f) => f.found && f.x > 700 && f.height === 24, 15000);
    const install = async (frame, expected) => {
      const { hit } = await click(frame.x + frame.width / 2, frame.y + frame.height / 2);
      const { count } = await until("toolbar install request", () => update("state"), (s) => s.count >= expected);
      if (!/SidebarUpdatePill/.test(hit) || count !== expected) throw new Error(JSON.stringify({ hit, count, frame }));
    };
    await install(wide, 2);
    await update("simulate", { mode: "clear" });
    await until("toolbar pill gone", () => update("frame"), (f) => f.found === false);
    await inst.probe("strip.fixture", { windowId: "w1", action: "resize", item: "", x: 480, y: 680 });
    await update("simulate", { mode: "count" });
    const narrow = await until("compact toolbar pill", () => update("frame"),
      (f) => f.found && f.height === 24 && f.width < wide.width && f.x > 240 && f.x + f.width <= 480);
    await install(narrow, 1);
    await setTabLayout("sidebar");
    return { wide, narrow };
  });

  await rep.check("(f) clearing the pending update removes the pill and the menu item", async () => {
    await update("simulate", { mode: "clear" });
    const c = await until("pill gone", sidebar, (c) => c?.chrome && c.chrome.update === null && c.bottom === before.bottom);
    const { menu } = await update("state");
    if (menu !== false) throw new Error(String(menu));
    return { bottom: c.bottom, menu };
  });

  await rep.check("(g) an install that quits goes through the normal quit, and the session comes back", async () => {
    await update("simulate", { mode: "quit" });
    await until("pill back", sidebar, (c) => c?.chrome?.update?.rect);
    const tabsBefore = (await inst.snapshot({ windowId: "w1" })).tabs.map(({ id }) => id).sort();
    await update("quitForUpdate");
    const end = Date.now() + 20000;
    while (inst.alive && Date.now() < end) await sleep(250);
    const quitItself = !inst.alive;
    await inst.quit({ timeout: 5000 });
    if (!quitItself) throw new Error("the app didn't quit on the simulated install");
    inst = await launch(resolve(appArg), { data: join(scratch, "data"), onboarded: true, env, probe: true });
    const restored = await inst.waitForSnapshot({ windowId: "w1" }, ({ windows }) => windows.length === 1);
    const rows = (await inst.probe("settings.shortcuts")).filter(item => item.id === updateId);
    if (JSON.stringify(rows.map(item => item.bindings)) !== JSON.stringify([[customKey]])) throw new Error(JSON.stringify(rows));
    const tabsAfter = restored.tabs.map(({ id }) => id).sort();
    if (JSON.stringify(tabsAfter) !== JSON.stringify(tabsBefore)) throw new Error(JSON.stringify({ tabsBefore, tabsAfter }));
    return { tabs: tabsAfter };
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
