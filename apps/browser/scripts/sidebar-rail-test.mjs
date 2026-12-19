import { driverProbe } from "../../../scripts/lib/driver-b-probe.mjs";
import { copyFileSync, mkdtempSync, rmSync, statSync } from "node:fs";
import { sidebarSession, assertSidebarPosition, assertSidebarTrafficLights } from "./sidebar-position-test.mjs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error(`usage: node sidebar-rail-test.mjs <Debug Solara.app> [--keep-data] [--shots <dir>]

The icons-only sidebar rail under the native shell. View › Icons-Only Sidebar (the toggleSidebarIconsOnly command)
narrows the native column to 42 pt and back to the saved full width, which the rail never overwrites; in the rail the
footer's downloads button and current-profile button sit in separate bands inside the column, and a pending update shows as a
round 34 pt button inside it; dragging a tab out of a group's popover closes the popover and drops the tab below
a loose tab, out of the group; Settings › Tabs' switch is the same setting. With --shots, snapshots the window in-process in the
rail and at full width, dark and light, with a pending update, for the owner's visual check.`);
  process.exit(2);
}
const keep = args.includes("--keep-data");
const shotsAt = args.indexOf("--shots");
const shots = shotsAt >= 0 ? args[shotsAt + 1] : null;
const scratch = mkdtempSync(join(tmpdir(), "ac-sidebar-rail-"));
const rep = reporter(join(scratch, "sidebar-rail-test.log"), { name: "sidebar-rail-test" });
const fixture = session(sidebarSession({
  profiles: [{ id: "default", name: "Personal" }, { id: "work", name: "Work" }],
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [{ id: "a", url: "about:blank", title: "A" }, { id: "b", url: "about:blank", title: "B" }, { id: "c", url: "about:blank", title: "C" }],
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false, sidebarWidth: 240 },
}));
let inst;
let driver;
const state = () => inst.probe("workspace.commands", { action: "state" });
const sidebar = (action, args = {}) => inst.probe("sidebar.driver", { action, windowId: "w1", ...args });
const items = async () => {
  await sidebar("startDragProbe");
  return (await inst.snapshot({ windowId: "w1", tabDrag: true })).windows[0].sidebarDrag.items;
};
const popovers = async () => (await sidebar("railState")).popovers;
const update = (mode) => inst.probe("update.fixture", { action: "simulate", mode });
const settings = (settings) => inst.probe("layout.fixture", { action: "settings", windowId: "w1", settings });
const until = async (what, probe, ms = 6000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    last = await probe().catch((e) => ({ error: String(e.message ?? e) }));
    if (last && !last.error && last.ok) return last;
    await sleep(150);
  }
  throw new Error(`${what}: ${JSON.stringify(last)}`);
};
const column = async () => (await driver.call("sidebarColumn")).value;
const widthIs = (w) => until(`the native column at ${w} pt`, async () => {
  const c = await column();
  if (c) {
    await assertSidebarPosition(inst);
    await assertSidebarTrafficLights(inst);
  }
  return { ok: !!c && Math.round(c.frame[2]) === w, width: c?.frame?.[2] };
});
const toggle = () => driver.call("sidebarIcons");
const overlap = (a, b) => !!a && !!b && a[0] < b[0] + b[2] && b[0] < a[0] + a[2] && a[1] < b[1] + b[3] && b[1] < a[1] + a[3];
const inside = (r, width) => r[0] >= 0 && r[0] + r[2] <= width;
const capture = async (name) => {
  if (!shots) return null;
  const file = join(shots, `${name}.png`);
  const { artifact } = await inst.probe("view.capture", { windowId: "w1" });
  copyFileSync(join(inst.data, artifact), file);
  return `${Math.round(statSync(file).size / 1024)} KB`;
};

try {
  inst = await launch(appArg, { data: join(scratch, "data"), session: fixture, env: { SOLARA_NATIVE_SHELL: "1", SOLARA_NATIVE_TOP_STRIP: "1" }, probe: true });
  driver = driverProbe(inst);
  await inst.waitForSnapshot({ windowId: "w1" }, (s) => s.windows.some((w) => w.id === "w1"));
  rep.log(`instance: pid ${inst.pid}, DevTools port ${inst.port}`);

  await rep.check("the native build offers the rail", async () => {
    if (!(await column())?.chrome) throw new Error("native rail controls unavailable");
    return { supported: true };
  });

  await rep.check("the full-width column starts at the saved width", async () => {
    const c = await widthIs(240);
    return { width: c.width, shot: await capture("full-dark") };
  });

  await rep.check("View › Icons-Only Sidebar narrows the column to 42 pt and keeps the saved width", async () => {
    await toggle();
    const c = await widthIs(42);
    const s = await sidebar("railState");
    if (!s.iconsOnly || s.width !== 240) throw new Error(`settings after entering the rail: ${JSON.stringify(s)}`);
    return { width: c.width, settings: s };
  });

  await rep.check("Cmd-T in the rail selects + without adding a tab icon and discards it on leaving", async () => {
    const before = await sidebar("railState");
    await inst.probe("input.key", { windowId: "w1", key: "t", keyCode: 17, modifiers: ["command"] });
    const opened = await until("the rail placeholder selected", async () => {
      const s = await state();
      const tab = s.tabs[s.windows.w1.activeTabIds.default];
      return { ok: tab?.newTabPlaceholder === true, tab };
    });
    const rows = await until("the rail keeps only existing tab icons", async () => {
      const list = await items();
      return { ok: list.some((item) => item.tabIds.includes("a")) && !list.some((item) => item.tabIds.includes(opened.tab.id)), list };
    });
    await driver.window.activate("a");
    const after = await until("the rail placeholder discarded", async () => {
      const state = await sidebar("railState");
      state.gone = !state.ids.includes(opened.tab.id);
      return { ok: state.gone, ...state };
    });
    if (JSON.stringify(after.ids) !== JSON.stringify(before.ids) || JSON.stringify(after.closed) !== JSON.stringify(before.closed)) throw new Error(`placeholder changed retained tabs or reopen entries: ${JSON.stringify({ before, after })}`);
    return { placeholder: opened.tab.id, icons: rows.list.map((item) => item.key) };
  });

  await rep.check("in the rail one current-profile button stays clear of downloads and inside the column", async () => {
    await driver.call("sidebarDownload", { operation: "add" });
    await driver.call("sidebarDownload", { operation: "close" });
    const got = await until("the footer's downloads button and current profile", async () => {
      const c = await column();
      const chrome = c?.chrome;
      return { ok: !!chrome?.footerDownloads && !!chrome.profileSwitcher && chrome.dots.every((d) => d.hidden), chrome, width: c?.frame?.[2] };
    });
    const profile = got.chrome.profileSwitcher;
    const downloads = got.chrome.footerDownloads;
    if (profile.rect[2] !== 24 || profile.rect[3] !== 24 || profile.id !== "default") throw new Error(`unexpected profile button: ${JSON.stringify(profile)}`);
    if (overlap(profile.rect, downloads)) throw new Error(`the profile button overlaps downloads: ${JSON.stringify({ profile, downloads })}`);
    if (![profile.rect, downloads].every((r) => inside(r, got.width))) throw new Error(`a footer control leaves the 42 pt column: ${JSON.stringify({ profile, downloads })}`);
    return { profile, downloads, shot: await capture("rail-dark") };
  });

  await rep.check("the single rail button follows the current profile's symbol emoji and cleared icon", async () => {
    for (const icon of ["symbol:briefcase.fill", "🍌", null]) {
      await driver.call("sidebarProfileIcon", { profileId: "default", icon });
      await until("the rail profile icon", async () => {
        const c = await column();
        const button = c?.chrome?.profileSwitcher;
        return { ok: button?.id === "default" && button.icon === icon && button.label === "Personal", button };
      });
    }
    return { icons: ["symbol:briefcase.fill", "🍌", null] };
  });

  await rep.check("a pending update shows as a round 34 pt button inside the rail", async () => {
    await update("count");
    try {
      const got = await until("the rail update button", async () => {
        const c = await column();
        const u = c?.chrome?.update;
        return { ok: !!u && Math.round(u.rect[2]) === 34 && Math.round(u.rect[3]) === 34, update: u, width: c?.frame?.[2] };
      });
      if (!inside(got.update.rect, got.width)) throw new Error(`the update button leaves the column: ${JSON.stringify(got)}`);
      const dark = await capture("rail-update-dark");
      await driver.window.settings({ appearance: "light" });
      await sleep(800);
      const light = await capture("rail-update-light");
      await toggle();
      await widthIs(240);
      await sleep(400);
      const fullLight = await capture("full-update-light");
      await toggle();
      await widthIs(42);
      await driver.window.settings({ appearance: "dark" });
      return { update: got.update, shots: { dark, light, fullLight } };
    } finally {
      await update("clear").catch(() => {});
    }
  });

  await rep.check("dragging a tab out of a group's popover drops it below a loose tab, out of the group", async () => {
    const { id: groupId } = await sidebar("createGroup", { tabIds: ["a", "b"], name: "Work" });
    const found = await until("the rail group icon and the loose tab", async () => {
      const list = await items();
      const group = list.find((i) => i.key === `g:${groupId}`);
      const loose = list.find((i) => i.key === "t:c");
      return { ok: !!group && !!loose && group.y < loose.y, group, loose };
    });
    const { group, loose } = found;
    await driver.click(Math.round(group.x + group.w / 2), Math.round(group.y + group.h / 2));
    const pop = await until("the group popover", async () => {
      const ns = await popovers();
      return { ok: ns.length === 1, number: ns[0], all: ns };
    });
    const { hits } = await sidebar("railHits", { number: pop.number });
    const at = hits.flatMap((hit, i) => /SidebarRailPopoverRowView|FadeLabel|TabIconView/.test(hit) ? [i * 2] : []);
    const row = at[Math.floor(at.length / 2)];
    if (row == null) throw new Error("no row in the group popover");
    const tx = Math.round(loose.x + loose.w / 2);
    const ty = Math.round(loose.y + loose.h + 6);
    await sidebar("railDrag", { number: pop.number, y: row });
    const closed = await until("the popover closing as the drag starts", async () => {
      const ns = await popovers();
      return { ok: ns.length === 0, all: ns };
    });
    await driver.mouse("dragged", tx, Math.round(group.y + group.h));
    await driver.mouse("dragged", tx, ty);
    await driver.mouse("up", tx, ty);
    const after = await until("the tab out of the group", async () => {
      const { groups, windows } = await state();
      const s = { members: groups[groupId]?.tabIds ?? null, order: windows.w1.tabIds };
      return { ok: !!s.members && !s.members.includes("b") && s.order.includes("b"), ...s };
    });
    return { popoverClosed: closed.ok, members: after.members, order: after.order };
  });

  await rep.check("toggling again restores the saved full width", async () => {
    await toggle();
    const c = await widthIs(240);
    const s = await sidebar("railState");
    if (s.iconsOnly || s.width !== 240) throw new Error(`settings after leaving the rail: ${JSON.stringify(s)}`);
    return { width: c.width };
  });

  await rep.check("the Settings switch is the same setting", async () => {
    await settings({ sidebarIconsOnly: true });
    await widthIs(42);
    await settings({ sidebarIconsOnly: false });
    const c = await widthIs(240);
    return { width: c.width };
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
