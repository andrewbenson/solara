import { jsLiteral } from "../../../scripts/lib/evalArgs.mjs";
import { mkdtempSync, rmSync, statSync } from "node:fs";
import { sidebarSession, assertSidebarPosition, assertSidebarTrafficLights } from "./sidebar-position-test.mjs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { launchWithReactNative as launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error(`usage: node sidebar-rail-test.mjs <Debug Solara.app> [--keep-data] [--shots <dir>]

The icons-only sidebar rail under the native shell. View › Icons-Only Sidebar (the toggleSidebarIconsOnly command)
narrows the native column to 42 pt and back to the saved full width, which the rail never overwrites; in the rail the
footer's downloads button and current-profile button sit in separate bands inside the column, and a pending update shows as a
round 34 pt button inside it; dragging a tab out of a group's popover closes the popover and drops the tab below
a loose tab, out of the group; Settings › Tabs' switch is the same setting. With --shots, snapshots the window in-process (devSnapshotWindow) in the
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
const HELPERS = `
const C = globalThis.expo.modules.SolaraCEF;
const H = globalThis.expo.modules.SolaraHosted;
const A = globalThis.expo.modules.SolaraApp;
const st = () => ac.store.getState();
const col = () => H.sidebarShell("w1").then((d) => JSON.parse(d));
const S = globalThis.expo.modules.SolaraSettings;
const D = globalThis.expo.modules.SolaraSidebarDrag;
const win = (id) => C.chromeWindows().then((ws) => { const f = st().windows[id].frame; const w = ws.filter((w) => w.hasRoot).find((w) => { const r = w.frame.match(/[-\\d.]+/g).map(Number); return Math.abs(r[0] - f[0]) < 2 && Math.abs(r[2] - f[2]) < 2; }); return w && w.window; });
const popovers = () => S.devSettings("windows", null).then((t) => JSON.parse(t).windows.filter((w) => /Popover/.test(w) && /visible=true/.test(w)).map((w) => Number(w.match(/#(\\d+)/)[1])));
const items = () => D.startProbe("w1").then((t) => JSON.parse(t).items);
`;
let inst = null;
const run = (body, timeout = 15000) => inst.eval(`${HELPERS}\n${body}`, { timeout });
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
const column = () => run(`return col();`);
const widthIs = (w) => until(`the native column at ${w} pt`, async () => {
  const c = await column();
  if (c) {
    await assertSidebarPosition(inst);
    await assertSidebarTrafficLights(inst);
  }
  return { ok: !!c && Math.round(c.frame[2]) === w, width: c?.frame?.[2] };
});
const toggle = () => run(`ac.runCommand({ command: "toggleSidebarIconsOnly", arg: null, windowId: "w1" }); return true;`);
const overlap = (a, b) => !!a && !!b && a[0] < b[0] + b[2] && b[0] < a[0] + a[2] && a[1] < b[1] + b[3] && b[1] < a[1] + a[3];
const inside = (r, width) => r[0] >= 0 && r[0] + r[2] <= width;
const capture = async (name) => {
  if (!shots) return null;
  const file = join(shots, `${name}.png`);
  const saved = await run(`return ac.shell.devSnapshotWindow("w1", ${jsLiteral(file)});`);
  if (saved === false) throw new Error(`the window snapshot ${name} failed`);
  return `${Math.round(statSync(file).size / 1024)} KB`;
};

try {
  inst = await launch(appArg, { data: join(scratch, "data"), session: fixture, env: { SOLARA_NATIVE_SHELL: "1", SOLARA_NATIVE_TOP_STRIP: "1" }, ready: "return !!ac.store" });
  rep.log(`instance: pid ${inst.pid}, DevTools port ${inst.port}`);

  await rep.check("the native build offers the rail", async () => {
    if ((await run(`return A.sidebarRail === true;`)) !== true) throw new Error("SolaraApp.sidebarRail isn't true");
    return { supported: true };
  });

  await rep.check("the full-width column starts at the saved width", async () => {
    const c = await widthIs(240);
    return { width: c.width, shot: await capture("full-dark") };
  });

  await rep.check("View › Icons-Only Sidebar narrows the column to 42 pt and keeps the saved width", async () => {
    await toggle();
    const c = await widthIs(42);
    const s = await run(`return { iconsOnly: st().settings.sidebarIconsOnly, width: st().settings.sidebarWidth };`);
    if (!s.iconsOnly || s.width !== 240) throw new Error(`settings after entering the rail: ${JSON.stringify(s)}`);
    return { width: c.width, settings: s };
  });

  await rep.check("Cmd-T in the rail selects + without adding a tab icon and discards it on leaving", async () => {
    const before = await run(`return { ids: st().windows.w1.tabIds, closed: st().closedTabs.map((tab) => tab.id) };`);
    await run(`return ac.shell.devKeyEquivalent("w1", { key: "t", keyCode: 17, modifiers: ["command"] });`);
    const opened = await until("the rail placeholder selected", async () => {
      const tab = await run(`return st().tabs[st().windows.w1.activeTabIds.default];`);
      return { ok: tab?.newTabPlaceholder === true, tab };
    });
    const rows = await until("the rail keeps only existing tab icons", async () => {
      const list = await run(`return items();`);
      return { ok: list.some((item) => item.tabIds.includes("a")) && !list.some((item) => item.tabIds.includes(opened.tab.id)), list };
    });
    await run(`st().activate("a"); return true;`);
    const after = await until("the rail placeholder discarded", async () => {
      const state = await run(`return { ids: st().windows.w1.tabIds, closed: st().closedTabs.map((tab) => tab.id), gone: !st().tabs[${jsLiteral(opened.tab.id)}] };`);
      return { ok: state.gone, ...state };
    });
    if (JSON.stringify(after.ids) !== JSON.stringify(before.ids) || JSON.stringify(after.closed) !== JSON.stringify(before.closed)) throw new Error(`placeholder changed retained tabs or reopen entries: ${JSON.stringify({ before, after })}`);
    return { placeholder: opened.tab.id, icons: rows.list.map((item) => item.key) };
  });

  await rep.check("in the rail one current-profile button stays clear of downloads and inside the column", async () => {
    await run(`st().upsertDownload({ id: "d1", url: "https://example.com/a.pdf", filename: "a.pdf", path: "/tmp/a.pdf", state: "finished", paused: false, received: 1, total: 1, speed: 0, mimeType: "application/pdf" }); st().setDownloadsOpen("w1", false); return true;`);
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
      await run(`st().updateProfile("default", { icon: ${jsLiteral(icon)} }); return true;`);
      await until("the rail profile icon", async () => {
        const c = await column();
        const button = c?.chrome?.profileSwitcher;
        return { ok: button?.id === "default" && button.icon === icon && button.label === "Personal", button };
      });
    }
    return { icons: ["symbol:briefcase.fill", "🍌", null] };
  });

  await rep.check("a pending update shows as a round 34 pt button inside the rail", async () => {
    await run(`return A.devSimulatePendingUpdate("9.9.9", "count");`);
    try {
      const got = await until("the rail update button", async () => {
        const c = await column();
        const u = c?.chrome?.update;
        return { ok: !!u && Math.round(u.rect[2]) === 34 && Math.round(u.rect[3]) === 34, update: u, width: c?.frame?.[2] };
      });
      if (!inside(got.update.rect, got.width)) throw new Error(`the update button leaves the column: ${JSON.stringify(got)}`);
      const dark = await capture("rail-update-dark");
      await run(`st().updateSettings({ appearance: "light" }); return true;`);
      await sleep(800);
      const light = await capture("rail-update-light");
      await toggle();
      await widthIs(240);
      await sleep(400);
      const fullLight = await capture("full-update-light");
      await toggle();
      await widthIs(42);
      await run(`st().updateSettings({ appearance: "dark" }); return true;`);
      return { update: got.update, shots: { dark, light, fullLight } };
    } finally {
      await run(`return A.devSimulatePendingUpdate(null, "count");`).catch(() => {});
    }
  });

  await rep.check("dragging a tab out of a group's popover drops it below a loose tab, out of the group", async () => {
    const groupId = await run(`return st().createGroup(["a", "b"], { name: "Work" });`);
    const found = await until("the rail group icon and the loose tab", async () => {
      const list = await run(`return items();`);
      const group = list.find((i) => i.key === `g:${groupId}`);
      const loose = list.find((i) => i.key === "t:c");
      return { ok: !!group && !!loose && group.y < loose.y, group, loose };
    });
    const { group, loose } = found;
    await run(`return win("w1").then((n) => C.devWindow(n, ${jsLiteral(`click:${Math.round(group.x + group.w / 2)},${Math.round(group.y + group.h / 2)}`)}));`);
    const pop = await until("the group popover", async () => {
      const ns = await run(`return popovers();`);
      return { ok: ns.length === 1, number: ns[0], all: ns };
    });
    const row = await run(`const ys = []; for (let y = 0; y < 300; y += 2) ys.push(y);
      return Promise.all(ys.map((y) => C.devWindow(${jsLiteral(pop.number)}, "hit:80," + y))).then((hits) => {
        const at = ys.filter((y, i) => /SidebarRailPopoverRowView|FadeLabel|TabIconView/.test(hits[i]));
        return at.length ? at[Math.floor(at.length / 2)] : null; });`);
    if (row == null) throw new Error("no row in the group popover");
    const tx = Math.round(loose.x + loose.w / 2);
    const ty = Math.round(loose.y + loose.h + 6);
    await run(`const n = ${jsLiteral(pop.number)};
      return C.devWindow(n, ${jsLiteral(`mouse:down:80,${row}`)}).then(() => C.devWindow(n, ${jsLiteral(`mouse:dragged:72,${row}`)})).then(() => C.devWindow(n, ${jsLiteral(`mouse:dragged:60,${row}`)}));`);
    const closed = await until("the popover closing as the drag starts", async () => {
      const ns = await run(`return popovers();`);
      return { ok: ns.length === 0, all: ns };
    });
    await run(`return win("w1").then((n) => C.devWindow(n, ${jsLiteral(`mouse:dragged:${tx},${Math.round(group.y + group.h)}`)}).then(() => C.devWindow(n, ${jsLiteral(`mouse:dragged:${tx},${ty}`)})).then(() => C.devWindow(n, ${jsLiteral(`mouse:up:${tx},${ty}`)})));`);
    const after = await until("the tab out of the group", async () => {
      const s = await run(`return { members: st().groups[${jsLiteral(groupId)}]?.tabIds ?? null, order: st().windows.w1.tabIds };`);
      return { ok: !!s.members && !s.members.includes("b") && s.order.includes("b"), ...s };
    });
    return { popoverClosed: closed.ok, members: after.members, order: after.order };
  });

  await rep.check("toggling again restores the saved full width", async () => {
    await toggle();
    const c = await widthIs(240);
    const s = await run(`return { iconsOnly: st().settings.sidebarIconsOnly, width: st().settings.sidebarWidth };`);
    if (s.iconsOnly || s.width !== 240) throw new Error(`settings after leaving the rail: ${JSON.stringify(s)}`);
    return { width: c.width };
  });

  await rep.check("the Settings switch is the same setting", async () => {
    await run(`st().updateSettings({ sidebarIconsOnly: true }); return true;`);
    await widthIs(42);
    await run(`st().updateSettings({ sidebarIconsOnly: false }); return true;`);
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
