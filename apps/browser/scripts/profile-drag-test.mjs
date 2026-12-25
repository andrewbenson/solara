import assert from "node:assert/strict";
import { copyFileSync, mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, session, sleep } from "../../../scripts/lib/instance.mjs";
import { closeDriver, command, stripTools, workspace } from "../../../scripts/lib/workspace-probe.mjs";
import { assertSidebarPosition, sidebarEdgeX, sidebarSession } from "./sidebar-position-test.mjs";

const [appPath, ...args] = process.argv.slice(2);
assert.ok(appPath, "usage: node profile-drag-test.mjs <Debug Solara.app> [--out=<snapshot directory>]");
const out = args.find(arg => arg.startsWith("--out="))?.slice(6);
if (out) mkdirSync(out, { recursive: true });

const tab = (id, profileId = "default") => ({ id, profileId, title: id, url: "data:text/html,<title>" + id + "</title>" + id });
const home = ["Journal", "Recipes", "Radio", "Gallery", "Weather"].map(id => tab(id));
const next = ["\uf703", 124, ["command", "option"]];
const previous = ["\uf702", 123, ["command", "option"]];
const second = ["2", 19, ["control"]];
const escape = ["\x1b", 53, []];
const center = item => [item.x + item.w / 2, item.y + item.h / 2].map(Math.round);
const row = (state, id) => state?.items.find(i => i.kind === "row" && i.tabIds.includes(id) && i.h > 0);
const until = async (name, read, accept, ms = 4000) => {
  const end = Date.now() + ms;
  let value;
  do {
    value = await read();
    if (accept(value)) return value;
    await sleep(40);
  } while (Date.now() < end);
  assert.fail(name + " timed out: " + JSON.stringify(value));
};

async function run(single) {
  const scratch = mkdtempSync(join(tmpdir(), "ac-pd-"));
  const data = join(scratch, "data");
  let app;
  try {
    app = await launch(resolve(appPath), {
      data, probe: true, onboarded: true,
      session: session(sidebarSession({
        profiles: single ? ["Personal"] : ["Personal", "Work", "School"],
        tabs: single ? home : [...home, tab("Agenda", "work"), tab("Tasks", "work"), tab("Notes", "school")],
        settings: { tabLayout: "sidebar", warnBeforeMovingTabsToProfile: false, warnBeforeClosingWindow: false },
      })),
    });
    await app.waitForSnapshot({ fields: ["windows.chromeWindowNumber"] }, s => s.windows[0]?.chromeWindowNumber);
    await assertSidebarPosition(app);
    const state = () => workspace(app);
    const window = async () => (await state()).windows[windowId];
    const profile = async () => (await window()).profileId;
    const drag = () => closeDriver(app, "dragState", { windowId }).then(r => r.state);
    const key = ([key, keyCode, modifiers]) => app.probe("input.key", { windowId, key, keyCode, modifiers, send: true });
    const capture = async name => {
      if (!out) return;
      const { artifact } = await app.probe("view.capture", { windowId }, { timeout: 15000 });
      copyFileSync(join(data, artifact), join(out, name + ".png"));
    };
    let windowId = "w1", number, point, left, right, middle;
    const mouse = async (event, at) => {
      point = at;
      await closeDriver(app, "event", { number, event: "mouse:" + event + ":" + at.join(",") });
      await sleep(40);
    };
    const move = at => mouse("dragged", at);
    const start = async id => {
      await sleep(450);
      const list = await until("source " + id, drag, s => row(s, id));
      number = await stripTools(app).win(windowId);
      const [x, y] = center(row(list, id));
      const { windows } = await app.snapshot({ windowId, fields: ["windows.sidebarShell"] });
      const [origin, , width] = windows[0].sidebarShell.frame;
      left = [origin + 4, 460];
      right = [origin + width - 4, 460];
      middle = [x, 460];
      await mouse("down", [x, y]);
      await sleep(130);
      await move([x, y + 9]);
      await move([x, y + 16]);
      await until("drag started", drag, s => s.active);
    };
    const release = async () => {
      await mouse("up", point);
      await until("drag ended", drag, s => !s.active);
      await sleep(500);
    };
    const shown = async id => {
      await until("profile " + id, profile, value => value === id);
      assert.ok((await drag()).active, "same drag after paging");
    };
    const cancel = async before => {
      await key(escape);
      await release();
      await restored(before);
    };
    const restored = async before => {
      const after = await state();
      assert.deepEqual(after.windowOrder, before.windowOrder);
      for (const field of ["profileId", "tabIds", "activeTabIds"]) {
        assert.deepEqual(after.windows[windowId][field], before.windows[windowId][field], field);
      }
      for (const id of before.windows[windowId].tabIds) assert.equal(after.tabs[id].profileId, before.tabs[id].profileId);
    };
    const blocked = async name => {
      const before = await state();
      await start(before.windows[windowId].tabIds.find(id => !before.tabs[id].pinned));
      await move(right);
      await sleep(750);
      await shown(before.windows[windowId].profileId);
      await move(middle);
      await key(next);
      await shown(before.windows[windowId].profileId);
      await cancel(before);
      console.log("PASS " + name + " ignores edge and shortcut");
    };
    if (single) {
      await blocked("one profile");
      return;
    }

    const before = await state();
    await start("Recipes");
    await move(middle);
    await key(next);
    await shown("work");
    await key(previous);
    await shown("default");
    await key(second);
    await shown("work");
    await cancel(before);
    console.log("PASS next, previous, numbered profile and Escape");

    await start("Recipes");
    await move(left);
    await sleep(700);
    await shown("default");
    await move(right);
    await sleep(100);
    await move(middle);
    await sleep(500);
    await shown("default");
    await move(right);
    await shown("work");
    await sleep(100);
    assert.equal(await profile(), "work");
    await shown("school");
    await sleep(650);
    await shown("school");
    await move(left);
    await shown("work");
    await move(middle);
    await sleep(400);
    await capture("profile-drag-edge");
    await move([middle[0], -65]);
    await release();
    await restored(before);
    console.log("PASS both edges, short pass, repeated holds, no wrap and outside cancellation");

    const between = async () => {
      await start("Recipes");
      await move(middle);
      await key(second);
      await shown("work");
      await sleep(450);
      const tasks = row(await drag(), "Tasks");
      assert.ok(tasks, "destination rows");
      await move([center(tasks)[0], Math.round(tasks.y + 3)]);
      await until("gap before Tasks", drag, s => s.gapKey === tasks.key && s.pitch > 0);
      assert.equal((await state()).tabs.Recipes.profileId, "default");
    };
    const sheet = (action, args = {}) => app.probe("sidebar.groupFixture", { windowId, action, ...args });
    assert.ok((await sheet("enableSheets")).enabled);
    await command(app, "updateSettings", { warnBeforeMovingTabsToProfile: true });
    await between();
    await mouse("up", point);
    const { sheetWindow, sheetText } = await until("move warning", () => sheet("sheet"), s => s.sheetWindow > 0);
    assert.ok(sheetText.includes("Move Tab to Profile?"), JSON.stringify(sheetText));
    await sheet("escape", { sheetWindow });
    await sleep(700);
    await restored(before);
    console.log("PASS warning cancellation restores selection and position");

    await command(app, "updateSettings", { warnBeforeMovingTabsToProfile: false });
    await between();
    await sleep(250);
    await capture("profile-drag-gap");
    await release();
    const moved = await state();
    const work = moved.windows.w1;
    assert.equal(work.profileId, "work");
    assert.equal(work.activeTabIds.work, "Recipes");
    assert.deepEqual(work.tabIds.filter(id => moved.tabs[id].profileId === "work"), ["Agenda", "Recipes", "Tasks"]);
    console.log("PASS placed drop and destination selection");

    await command(app, "switchProfile", windowId, "default");
    await start("Radio");
    await move(right);
    await shown("work");
    await move(middle);
    await sleep(450);
    await move(center((await drag()).regions.tiles));
    await until("pin target", drag, s => s.marks.pins);
    await sleep(300);
    await capture("profile-drag-pin");
    await release();
    const pinned = await state();
    assert.equal(pinned.tabs.Radio.profileId, "work");
    assert.ok(pinned.tabs.Radio.pinned);
    assert.equal(pinned.windows.w1.activeTabIds.work, "Radio");
    console.log("PASS edge to pins");

    await command(app, "switchProfile", windowId, "default");
    await start("Journal");
    await move(middle);
    await key(next);
    await shown("work");
    await key(previous);
    await shown("default");
    await sleep(450);
    const weather = row(await drag(), "Weather");
    await move([center(weather)[0], Math.round(weather.y + 3)]);
    await release();
    const reordered = await state();
    assert.deepEqual(reordered.windows.w1.tabIds.filter(id => reordered.tabs[id].profileId === "default"), ["Gallery", "Journal", "Weather"]);
    console.log("PASS ordinary reorder after paging back");

    const layout = await app.probe("layout.fixture", { windowId, action: "describe" });
    const page = layout.layout?.pages?.[layout.layout.selectedTabId] ?? layout.card;
    const target = Math.round(page[0] + Math.min(140, page[2] / 4));
    await start("Gallery");
    await move([target, 380]);
    await move([target + 4, 390]);
    await move([target + 6, 398]);
    await release();
    const split = Object.values((await state()).splits).find(s => s.tabIds[0] === "Gallery");
    assert.ok(split, "page drop made a split");
    await command(app, "separateSplit", split.id);
    console.log("PASS page split");

    await start("Weather");
    await move([middle[0], -40]);
    await move([middle[0] + 80, -90]);
    await release();
    const torn = await state();
    assert.equal(torn.windowOrder.length, 2);
    assert.notEqual(torn.tabs.Weather.windowId, windowId);
    await command(app, "closeWindow", torn.tabs.Weather.windowId);
    console.log("PASS tear-off");

    await command(app, "updateSettings", { sidebarIconsOnly: true });
    const rail = await state();
    await start("Journal");
    assert.ok(right[0] - left[0] < 50, "icons-only rail");
    await move(right);
    await shown("work");
    await move(middle);
    await cancel(rail);
    await command(app, "updateSettings", { sidebarIconsOnly: false });
    console.log("PASS icons-only rail");

    await sleep(500);
    await command(app, "toggleSidebar", windowId);
    await sleep(900);
    const sidebar = (action, args) => app.probe("sidebar.driver", { windowId, action, ...args });
    const peek = await state();
    await sidebar("edgeActive", { active: true });
    for (const inset of [3, 120]) {
      await sidebar("edge", { x: sidebarEdgeX(peek.windows.w1.frame[2], inset), y: 300 });
      await sleep(500);
    }
    assert.ok((await app.probe("layout.fixture", { windowId, action: "describe" })).sidebarDock.live);
    await start("Journal");
    await move(middle);
    await key(next);
    await shown("work");
    await cancel(peek);
    await sidebar("edge", { x: null, y: null });
    await sidebar("edgeActive", { active: null });
    await command(app, "toggleSidebar", windowId);
    console.log("PASS peeking sidebar");

    windowId = await command(app, "createWindow", { incognito: true, profileId: "default", url: "about:blank" });
    await command(app, "newTab", windowId, { url: "about:blank#private" });
    assert.equal((await window()).incognito, true);
    await blocked("private window");
  } finally {
    await app?.quit();
    rmSync(scratch, { recursive: true, force: true });
  }
}

await run(false);
await run(true);
