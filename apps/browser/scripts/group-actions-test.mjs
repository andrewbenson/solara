#!/usr/bin/env node
import { groupProbe } from "../../../scripts/lib/group-probe.mjs";
import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { sidebarSession } from "./sidebar-position-test.mjs";

const HELP = "usage: node apps/browser/scripts/group-actions-test.mjs <Debug Solara.app> [--keep-data]\n\nA group's buttons in the sidebar and the top strip, clicked for real in hidden windows, with the close warning as a real window sheet: the header collapses and expands; its close button asks first (title, text, buttons), Cancel keeps the group, a group removed while its sheet is open is left alone when the sheet confirms, Close with Don't ask again closes it and turns the warning off, and with the warning off it closes at once; a private window's warning drops the Recently Closed hint; a pinned group's button unloads instead; a strip chip collapses; and a collapsed strip group's visible member tucks to the last-used tab of the group's profile. In a build where Swift owns these buttons, its Debug counter rises by one per press and the test requires it.";
const args = process.argv.slice(2);
if (args.includes("--help") || !args.find((a) => !a.startsWith("--"))) {
  console.log(HELP);
  process.exit(args.includes("--help") ? 0 : 2);
}
const appPath = resolve(args.find((a) => !a.startsWith("--")));
assert.ok(!appPath.startsWith("/Applications/") && !appPath.includes("/build-vista/"), "use an isolated Debug app");
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-group-actions-"));
const rep = reporter(join(scratch, "group-actions-test.log"), { name: "group-actions-test" });
const page = (id) => `data:text/html,<title>${id}</title>${id}`;
const initialSession = session(sidebarSession({
  windows: [{ id: "w1", frame: [80, 80, 1100, 760], activeTabIds: { default: "f" } }],
  tabs: ["a", "b", "c", "d", "e", "f", "g"].map((id) => ({ id, url: page(id), title: id.toUpperCase() })),
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false, warnBeforeClosingTabGroup: true },
}));
const SUPPRESS = "Don’t ask me again";

let app;
let driver;
const range = (from, count) => Array.from({ length: Math.max(0, Math.ceil(count)) }, (_, i) => Math.round(from) + i);

const sheetNow = async (windowId) => ({ ...await driver.inspect("sheet", {}, windowId), windowId });
const untilSheet = async (windowId, want, ms = 6000) => {
  const deadline = Date.now() + ms;
  let last;
  while (Date.now() < deadline) {
    last = await sheetNow(windowId);
    if (!!last.sheet === want) return last;
    await new Promise((r) => setTimeout(r, 100));
  }
  throw new Error(`${windowId}: the sheet ${want ? "never appeared" : "never went away"} (${JSON.stringify(last)})`);
};
const noSheetFor = async (windowId, ms = 1200) => {
  const deadline = Date.now() + ms;
  while (Date.now() < deadline) {
    const info = await sheetNow(windowId);
    assert.equal(info.sheet, "", `no sheet on ${windowId}: ${JSON.stringify(info.sheetText)}`);
    await new Promise((r) => setTimeout(r, 120));
  }
};
const escape = (info) => driver.inspect("escape", { sheetWindow: info.sheetWindow }, info.windowId);
const confirm = (info) => driver.inspect("confirm", { sheetWindow: info.sheetWindow }, info.windowId);
const tickSuppression = async (info) => {
  const [w, h] = info.sheet.match(/[-\d.]+/g).map(Number).slice(2, 4);
  const hits = await driver.hits(info.windowId, [0.2, 0.35, 0.5].map((k) => Math.round(w * k)),
    Array.from({ length: Math.floor(h / 2) }, (_, i) => i * 2), info.sheetWindow);
  const ys = [...new Set(hits.filter(([, , hit]) => /^NSButton\b/.test(hit)).map(([, y]) => y))].sort((a, b) => a - b);
  assert.ok(ys.length, `buttons in the sheet: ${JSON.stringify([...new Set(hits.map(([, , hit]) => hit.split(" < ")[0]))])}`);
  let last = ys[0];
  while (ys.includes(last + 2)) last += 2;
  const y = Math.round((ys[0] + last) / 2);
  const x = hits.find(([, hy, hit]) => hy === ys[0] && /^NSButton\b/.test(hit))[0];
  for (const event of ["down", "up"]) {
    await driver.inspect("mouse", { event, x, y, sheetWindow: info.sheetWindow }, info.windowId);
    await sleep(event === "down" ? 60 : 200);
  }
  rep.log(`ticked the sheet's top button row at ${x},${y} (rows ${ys[0]}..${ys.at(-1)})`);
};

const counted = async (what, press) => {
  const before = (await driver.sidebar("groupCounters")).actions;
  await press();
  const after = (await driver.sidebar("groupCounters")).actions;
  assert.equal(typeof after, "number", `${what}: the Swift counter is readable`);
  assert.equal(after - before, 1, `${what}: Swift handled the press (${before} -> ${after})`);
  rep.log(`${what}: Swift-handled presses ${before} -> ${after}`);
  console.log(`${what}: Swift-handled presses ${before} -> ${after}`);
};

const header = async (windowId, groupId) => {
  const item = await driver.header(windowId, groupId);
  assert.ok(item?.w > 0, `a header for ${groupId}`);
  const x = Math.round(item.x + item.w / 2);
  const column = await driver.hits(windowId, [x], range(item.y, Math.min(item.h, 60)));
  const ys = column.filter(([, , h]) => /GroupHeaderView/.test(h)).map(([, y]) => y);
  assert.ok(ys.length, `the header row of ${groupId}: ${JSON.stringify([...new Set(column.map(([, , h]) => h.split(" < ")[0]))])}`);
  return { x: item.x, w: item.w, y: Math.round((ys[0] + ys.at(-1)) / 2) };
};

const buttonIn = async (windowId, x0, w, y, hoverX, outside) => {
  await driver.point(windowId, hoverX, y);
  const row = await driver.hits(windowId, range(x0, w), [y]);
  const xs = row.filter(([, , h]) => !outside.test(h)).map(([x]) => x);
  assert.ok(xs.length, `a button in the row: ${JSON.stringify([...new Set(row.map(([, , h]) => h.split(" < ")[0]))])}`);
  const last = xs.at(-1);
  let first = last;
  while (xs.includes(first - 1)) first -= 1;
  return [Math.round((first + last) / 2), y];
};

const closeButton = async (windowId, groupId) => {
  const h = await header(windowId, groupId);
  return buttonIn(windowId, h.x, h.w, h.y, Math.round(h.x + h.w / 2), /^SolaraUI\.GroupHeaderView|^NSView|^SolaraUI\.SidebarDocumentView/);
};

const exists = async (id) => !!(await driver.state()).groups[id];

try {
  app = await launch(appPath, { data: join(scratch, "data"), fresh: true, session: initialSession, onboarded: true, env: { SOLARA_NATIVE_SHELL: "1", SOLARA_NATIVE_TOP_STRIP: "1", SOLARA_DRAW_WINDOWS: "1" }, probe: true });
  await app.waitForSnapshot({ windowId: "w1" }, (s) => s.windows.some((w) => w.id === "w1"));
  driver = groupProbe(app);
  const { state, group, layout, stripItems } = driver;
  rep.log(`instance: pid ${app.pid}, data ${join(scratch, "data")}`);
  const { inspect, sidebar, click, fixture } = driver;
  assert.equal((await fixture.command("enableSheets")).enabled, true, "real sheets in this test instance");
  const work = await group(["a", "b"], "Work");

  await rep.check("a group header's title takes a click in a background window, like the row it's in", async () => {
    const h = await header("w1", work);
    const x = Math.round(h.x + Math.min(60, h.w / 3));
    const { result: answer } = await sidebar("firstMouse", { x, y: h.y });
    assert.match(answer, /^1 (SolaraUI\.)?GroupHeaderView\b/, answer);
  });

  await rep.check("a click on the sidebar group header collapses it, and another expands it", async () => {
    const h = await header("w1", work);
    const x = Math.round(h.x + Math.min(60, h.w / 3));
    await counted("sidebar collapse", () => click("w1", x, h.y));
    assert.equal((await state()).groups[work].collapsed, true);
    await counted("sidebar expand", () => click("w1", x, h.y));
    assert.equal((await state()).groups[work].collapsed, false);
  });

  await rep.check("the close button asks first in a window sheet, and Cancel keeps the group", async () => {
    const [x, y] = await closeButton("w1", work);
    await counted("sidebar close (cancel)", () => click("w1", x, y));
    const shown = await untilSheet("w1", true);
    const text = shown.sheetText.join(" | ");
    assert.ok(shown.sheetText.includes("Close “Work”?") && shown.sheetText.includes("Its 2 tabs close with it. History › Recently Closed Groups brings it back."), text);
    for (const b of ["Close Group", "Cancel", SUPPRESS]) assert.ok(shown.sheetText.includes(b), `${b} in ${text}`);
    await click("w1", x, y);
    await sleep(400);
    assert.equal((await sheetNow("w1")).sheetWindow, shown.sheetWindow, "the same sheet after a second press");
    assert.ok(await exists(work), "the group is still there under the sheet");
    await escape(shown);
    await untilSheet("w1", false);
    await noSheetFor("w1", 600);
    assert.ok(await exists(work), "Cancel keeps the group");
    assert.equal((await state()).settings.warnBeforeClosingTabGroup, true);
  });

  await rep.check("a group removed while its sheet is open is left alone when the sheet confirms", async () => {
    const gone = await group(["c"], "Gone");
    const [x, y] = await closeButton("w1", gone);
    await counted("sidebar close (removed meanwhile)", () => click("w1", x, y));
    const shown = await untilSheet("w1", true);
    await inspect("ungroup", { groupId: gone });
    await sleep(400);
    assert.equal(await exists(gone), false, "the group is gone under the sheet");
    const tabs = (await state()).windows.w1.tabIds;
    await confirm(shown);
    await untilSheet("w1", false);
    await sleep(600);
    assert.deepEqual((await state()).windows.w1.tabIds, tabs, "Close Group on a gone group closes nothing");
    assert.equal(await exists(gone), false);
    assert.ok(!!(await state()).tabs.c, "the ex-member tab stays open");
  });

  await rep.check("Close with Don't ask again closes the group and turns the warning off", async () => {
    const [x, y] = await closeButton("w1", work);
    await counted("sidebar close (confirm)", () => click("w1", x, y));
    const shown = await untilSheet("w1", true);
    await tickSuppression(shown);
    assert.equal((await sheetNow("w1")).sheetWindow, shown.sheetWindow, "ticking the box leaves the sheet up");
    await confirm(shown);
    await untilSheet("w1", false);
    await sleep(600);
    assert.equal(await exists(work), false);
    assert.equal((await state()).settings.warnBeforeClosingTabGroup, false);
    const { tabs } = await state();
    assert.deepEqual(["a", "b"].filter((id) => tabs[id]), []);
  });

  await rep.check("with the warning off, the close button closes at once", async () => {
    const solo = await group(["c"], "Solo");
    const [x, y] = await closeButton("w1", solo);
    await counted("sidebar close (no warning)", () => click("w1", x, y));
    await noSheetFor("w1");
    assert.equal(await exists(solo), false);
    await inspect("restoreWarning");
    await sleep(300);
  });

  await rep.check("a private window's warning leaves out the Recently Closed hint", async () => {
    const { id: pw } = await inspect("private");
    await sleep(2500);
    const { id: gid } = await sidebar("createGroup", { name: "Private", tabIds: (await state()).windows[pw].tabIds.slice(0, 2) }, pw);
    await sleep(1500);
    try {
      const [x, y] = await closeButton(pw, gid);
      await counted("private close (cancel)", () => click(pw, x, y));
      const shown = await untilSheet(pw, true);
      assert.ok(shown.sheetText.includes("Close “Private”?") && shown.sheetText.includes("Its 2 tabs close with it."), shown.sheetText.join(" | "));
      await escape(shown);
      await untilSheet(pw, false);
      assert.ok(await exists(gid));
    } finally {
      await app.probe("window.fixture", { action: "closeWindow", windowId: pw });
      await sleep(900);
    }
  });

  await rep.check("a pinned group's button unloads its tabs instead of closing the group", async () => {
    const pinned = await group(["g"], "Pinned");
    await inspect("pin", { groupId: pinned });
    await fixture.activate("g");
    await sleep(1200);
    await fixture.activate("f");
    await sleep(900);
    const [x, y] = await closeButton("w1", pinned);
    await counted("pinned unload", () => click("w1", x, y));
    await noSheetFor("w1");
    assert.ok(await exists(pinned), "the pinned group stays");
    assert.ok(!!(await state()).tabs.g, "its tab stays");
  });

  await rep.check("a click on a strip group's chip collapses it", async () => {
    const strip = await group(["d", "e"], "Strip");
    await layout("top");
    const items = await stripItems();
    const chip = items.find((i) => i.kind === "group" && i.id === strip);
    assert.ok(chip?.width > 0, JSON.stringify(items.map((i) => [i.kind, i.id])));
    await counted("strip collapse", () => click("w1", Math.round(chip.windowX + Math.min(20, chip.width / 2)), 20));
    assert.equal((await state()).groups[strip].collapsed, true);
  });

  await rep.check("a collapsed strip group's visible member tucks to the last-used tab of the group's profile", async () => {
    const strip = Object.values((await state()).groups).find((g) => g.name === "Strip").id;
    const { id: profileId } = await inspect("profile");
    await sleep(300);
    await fixture.activate("f");
    await sleep(500);
    await fixture.activate("d");
    await sleep(500);
    await inspect("background", { profileId });
    await sleep(400);
    await inspect("collapse", { groupId: strip });
    await sleep(1200);
    const items = await stripItems();
    const member = items.find((i) => i.kind === "tab" && i.id === "d");
    assert.ok(member?.width > 0, `the collapsed group's visible member: ${JSON.stringify(items.map((i) => [i.kind, i.id, i.windowX, i.width]))}`);
    const y = Math.round(member.windowY + member.height / 2);
    let row, xs;
    for (const offset of [member.width / 2, member.width - 12, 12]) {
      await inspect("point", { x: Math.round(member.windowX + offset), y });
      row = await driver.hits("w1", range(member.windowX, member.width), [y]);
      xs = row.filter(([, , h]) => /^SolaraUI\.StripIconButton/.test(h)).map(([x]) => x);
      if (xs.length) break;
    }
    assert.ok(xs.length, `a Hide in Group button on the member: ${JSON.stringify([...new Set(row.map(([, , h]) => h.split(" < ")[0]))])}`);
    let first = xs.at(-1);
    while (xs.includes(first - 1)) first -= 1;
    const x = Math.round((first + xs.at(-1)) / 2);
    await counted("strip tuck", async () => {
      await inspect("point", { x, y });
      const result = await app.probe("input.click", { windowId: "w1", x, y, asKey: true });
      assert.match(result.hit, /StripIconButton/);
      await sleep(450);
    });
    const w = (await state()).windows.w1;
    const active = { id: w.activeTabIds[w.profileId], profile: w.profileId };
    assert.equal(active.id, "f", `tucked to the last-used default-profile tab outside the group: ${JSON.stringify(active)}`);
    await layout("sidebar");
  });

} finally {
  await app?.quit();
  if (!keep) rmSync(join(scratch, "data"), { recursive: true, force: true });
}
process.exit(rep.summary() ? 0 : 1);
