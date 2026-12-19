#!/usr/bin/env node
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const HELP = "usage: node apps/browser/scripts/safe-mode-workspace-test.mjs <Debug Solara.app> [--keep-data]\n\nSafe mode, entered through an isolated launch-switch defaults suite on data a normal launch made first, in hidden windows: a sidebar group header collapses and expands, its close button asks first and Cancel keeps it while Close Group closes it, the group menu collapses and ungroups, and a link dropped on the sidebar opens a tab. Swift's Debug counters must rise by one per action, so the native store decides these in safe mode. A normal relaunch on the same data shows none of it, because safe mode never saves the workspace.";
const args = process.argv.slice(2);
if (args.includes("--help") || !args.find((a) => !a.startsWith("--"))) {
  console.log(HELP);
  process.exit(args.includes("--help") ? 0 : 2);
}
const appPath = resolve(args.find((a) => !a.startsWith("--")));
assert.ok(!appPath.startsWith("/Applications/") && !appPath.includes("/build-vista/"), "use an isolated Debug app");
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-safe-workspace-"));
const data = join(scratch, "data");
const suite = `solara-safe-workspace-test-${process.pid}-${Date.now()}`;
const rep = reporter(join(scratch, "safe-mode-workspace-test.log"), { name: "safe-mode-workspace-test" });
const DROPPED = "https://example.com/safe-mode-drop";

let app;
let windowId;
const q = JSON.stringify;
const nativeState = () => app.probe("workspace.commands", { action: "state" });
const driver = (action, args = {}) => app.probe("sidebar.driver", { action, windowId, ...args });
const sheet = (action, args = {}) => app.probe("window.fixture", { action, windowId, ...args });
const snapshot = (args = {}) => app.snapshot({ windowId, ...args });
const click = async (x, y) => {
  await driver("pointer", { x, y });
  await sleep(250);
  await driver("mouse", { x, y, event: "down", count: 1 });
  await sleep(40);
  await driver("mouse", { x, y, event: "up", count: 1 });
  await sleep(450);
};
const hit = async (x, y) => (await driver("hit", { x, y })).hit;
const counters = async () => ({
  ...(await driver("groupCounters")),
  drops: (await snapshot()).windows[0]?.sidebarShell?.nativeDrops,
});
const swiftDid = async (what, counter, action) => {
  const before = (await counters())[counter];
  await action();
  const after = (await counters())[counter];
  rep.log(`${what}: ${counter} ${before} → ${after}`);
  assert.equal(typeof before, "number", `${what}: the Debug counter ${counter} is readable`);
  assert.equal(after - before, 1, `${what}: Swift decided it in safe mode`);
};
const header = async (groupId) => {
  await driver("startDragProbe");
  const state = await snapshot({ tabDrag: true, fields: ["windows.sidebarDrag"] });
  const item = state.windows[0]?.sidebarDrag?.items.find((entry) =>
    entry.kind === "group" && (entry.groupId === groupId || String(entry.key).includes(groupId)));
  assert.ok(item && item.w > 0, `a header for ${groupId}`);
  const x = Math.round(item.x + Math.min(60, item.w / 3));
  const candidates = Array.from({ length: Math.min(Math.ceil(item.h), 60) }, (_, offset) => Math.round(item.y) + offset);
  const hits = await Promise.all(candidates.map((y) => hit(x, y)));
  const ys = candidates.filter((_, index) => /GroupHeaderView/.test(hits[index]));
  assert.ok(ys.length, `the header row of ${groupId}`);
  return { x, w: item.w, edge: item.x + item.w, y: Math.round((ys[0] + ys.at(-1)) / 2) };
};
const closeButton = async (groupId) => {
  const row = await header(groupId);
  await driver("pointer", { x: row.x, y: row.y });
  await sleep(450);
  const candidates = Array.from({ length: Math.min(Math.floor(row.w), 56) }, (_, offset) => Math.round(row.edge) - offset - 1);
  const hits = await Promise.all(candidates.map((x) => hit(x, row.y)));
  const positions = candidates.filter((_, index) => !/^(SolaraUI\.GroupHeaderView|NSView|SolaraUI\.SidebarDocumentView)/.test(hits[index]));
  assert.ok(positions.length, `a close button in ${groupId}'s header`);
  const right = positions[0];
  let left = right;
  while (positions.includes(left - 1)) left--;
  return [Math.round((left + right) / 2), row.y];
};
const untilSheet = async (want) => {
  const deadline = Date.now() + 6000;
  let last;
  while (Date.now() < deadline) {
    last = await sheet("sheet");
    if (Boolean(last.sheet) === want) return last;
    await sleep(100);
  }
  throw new Error(`the sheet ${want ? "never appeared" : "never went away"} (${q(last)})`);
};
const menuChoice = async (groupId, choice) => {
  const { x, y } = await header(groupId);
  const menu = await driver("contextMenu", { x, y, choice });
  assert.ok(Array.isArray(menu?.items), `a menu was built (${q(menu)})`);
  assert.equal(menu.accepted, true, `the menu took ${choice}`);
  await sleep(600);
};
const group = async (tabIds, name) => {
  const { id } = await driver("createGroup", { tabIds, name });
  await sleep(1300);
  return id;
};

const env = { SOLARA_NATIVE_SHELL: "1", SOLARA_NATIVE_TOP_STRIP: "1", SOLARA_DRAW_WINDOWS: "1" };
try {
  app = await launch(appPath, { data, fresh: true, onboarded: true, env, probe: true,
    session: session({ tabs: [{ id: "before-safe-mode", url: "data:text/html,<title>Before Safe Mode</title>" }],
      settings: { warnBeforeClosingTabGroup: true, warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false } }) });
  await app.waitForSnapshot({}, ({ windows }) => windows.length > 0);
  const original = await nativeState();
  assert.ok(original.tabs["before-safe-mode"]);
  assert.equal((await app.probe("settings.workspace", { action: "flush" })).result, "saved");
  await app.quit();
  app = await launch(appPath, {
    data, onboarded: true, probe: true,
    env: { ...env, SOLARA_LAUNCH_SWITCHES_DEFAULTS: suite, SOLARA_LAUNCH_SWITCHES_OPTION: "1" },
  });
  const started = await app.waitForSnapshot({}, ({ windows }) => windows.some(({ kind }) => kind === "browser"));
  windowId = started.windows.find(({ kind }) => kind === "browser").id;

  await rep.check("the instance is in safe mode and the native store owns the workspace", async () => {
    const state = await nativeState();
    assert.equal(state.safeMode, true);
    assert.ok(!state.tabs["before-safe-mode"], "safe mode skips the original workspace");
    assert.equal(state.settings.warnBeforeClosingTabGroup, true, "safe mode read the saved settings");
    assert.equal((await app.probe("storeUnavailable.state")).reactNativeStarted, false);
    assert.equal((await sheet("enableSheets")).enabled, true);
  });

  const tabs = [];
  for (const name of ["a", "b", "c", "d"]) tabs.push((await driver("openFixtureTab", { name })).id);
  const work = await group(tabs.slice(0, 2), "Work");

  await rep.check("a click on a group header collapses it and another expands it, decided in Swift", async () => {
    const { x, y } = await header(work);
    await swiftDid("collapse", "actions", () => click(x, y));
    assert.equal((await nativeState()).groups[work]?.collapsed, true);
    await swiftDid("expand", "actions", () => click(x, y));
    assert.equal((await nativeState()).groups[work]?.collapsed, false);
  });

  await rep.check("the close button asks in a sheet; Cancel keeps the group and Close Group closes it", async () => {
    await swiftDid("close (cancel)", "actions", async () => click(...await closeButton(work)));
    const shown = await untilSheet(true);
    assert.ok(shown.sheetText.includes("Close “Work”?"), shown.sheetText.join(" | "));
    await sheet("escapeSheet", { sheetWindow: shown.sheetWindow });
    await untilSheet(false);
    assert.ok((await nativeState()).groups[work], "Cancel keeps the group");
    await swiftDid("close (confirm)", "actions", async () => click(...await closeButton(work)));
    const again = await untilSheet(true);
    await app.probe("layout.fixture", { action: "confirmSheet", windowId, sheetWindow: again.sheetWindow });
    await untilSheet(false);
    const closed = await nativeState();
    assert.equal(closed.groups[work], undefined, "Close Group closes it");
    assert.deepEqual(tabs.slice(0, 2).filter((id) => closed.tabs[id]), [], "its tabs close with it");
  });

  const menu = await group(tabs.slice(2), "Menu");
  await rep.check("the group menu collapses and ungroups, decided in Swift", async () => {
    await swiftDid("menu collapse", "menus", () => menuChoice(menu, "collapse"));
    assert.equal((await nativeState()).groups[menu]?.collapsed, true);
    await swiftDid("menu ungroup", "menus", () => menuChoice(menu, "ungroup"));
    const ungrouped = await nativeState();
    assert.equal(ungrouped.groups[menu], undefined, "ungrouped");
    assert.deepEqual(tabs.slice(2).filter((id) => ungrouped.tabs[id]), tabs.slice(2), "its tabs stay");
  });

  await rep.check("a link dropped on the sidebar opens a tab, decided in Swift", async () => {
    const column = (await snapshot()).windows[0]?.sidebarShell;
    assert.ok(Array.isArray(column?.frame), `the native sidebar column: ${q(column)}`);
    const x = Math.round(column.frame[0] + column.frame[2] / 2);
    const y = Math.round(column.frame[1] + column.frame[3] - 12);
    await swiftDid("link drop", "drops", async () => {
      await driver("fileDrag", { phase: "move", x, y, url: DROPPED });
      await sleep(400);
      await driver("fileDrag", { phase: "drop", x, y, url: null });
      await sleep(1200);
    });
    assert.ok(Object.values((await nativeState()).tabs).some(({ url }) => url === DROPPED));
  });

  await rep.check("a normal relaunch on the same data shows none of safe mode's workspace edits", async () => {
    await app.quit();
    app = await launch(appPath, { data, onboarded: true, env, probe: true });
    await app.waitForSnapshot({}, ({ windows }) => windows.length > 0);
    const state = await nativeState();
    assert.equal(state.safeMode, false);
    assert.equal(state.tabs["before-safe-mode"]?.url, original.tabs["before-safe-mode"].url, "the original tab returns");
    assert.deepEqual(Object.keys(state.tabs), Object.keys(original.tabs), "safe-mode tabs did not replace the original workspace");
    assert.deepEqual(Object.keys(state.groups), Object.keys(original.groups));
    assert.equal(Object.values(state.groups).some(({ name }) => name === "Menu"), false, "no group from safe mode");
    assert.equal(Object.values(state.tabs).some(({ url }) => url === DROPPED), false, "no tab from safe mode's drop");
  });
} finally {
  await app?.quit();
  try { execFileSync("defaults", ["delete", suite], { stdio: "ignore" }); } catch {}
  if (!keep) rmSync(data, { recursive: true, force: true });
}
process.exit(rep.summary() ? 0 : 1);
