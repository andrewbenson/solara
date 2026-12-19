#!/usr/bin/env node
import { workspace, command } from "../../../scripts/lib/workspace-probe.mjs";
import assert from "node:assert/strict";
import { sidebarSession, assertSidebarPosition } from "./sidebar-position-test.mjs";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg || resolve(appArg).startsWith("/Applications/")) {
  console.error("usage: node sidebar-rename-test.mjs <Debug Solara.app under apps/browser/build-*> [--no-sheets] [--keep-data]");
  process.exit(2);
}
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-sidebar-rename-"));
const rep = reporter(join(scratch, "sidebar-rename-test.log"), { name: "sidebar-rename-test" });
const ids = ["t0", "t1", "t2"];
const tabs = ids.map((id) => ({ id, url: `data:text/html,<title>Tab ${id}</title>`, title: `Tab ${id}` }));

let app = await launch(resolve(appArg), {
  data: join(scratch, "data"),
  session: session(sidebarSession({ profiles: ["Personal"], windows: [{ id: "w1", tabIds: ids, activeTabIds: { default: "t0" }, frame: [60, 60, 1200, 800] }], tabs })),
  probe: true,
});
const state = () => workspace(app);
const drive = (method, ...args) => command(app, method, ...args);
const fixture = (action, args = {}, windowId = "w1") => app.probe("sidebar.groupFixture", { action, windowId, ...args });
const renaming = async (windowId = "w1") => (await fixture("editing", {}, windowId)).id;
const tabCount = async () => (await state()).windows.w1.tabIds.length;
const measure = async (id, windowId = "w1") => (await app.probe("sidebar.row", { windowId, id })).frame;
const mouse = (event, x, y, count, windowId) => fixture("mouse", { event, x, y, count, sheetWindow: null }, windowId);
const press = (x, y) => app.probe("input.click", { windowId: "w1", x, y, asKey: true });
const typeKeys = async (windowId, text) => {
  for (const key of text) {
    await fixture("renameKey", { key }, windowId);
    await sleep(10);
  }
};

const until = async (what, test, ms = 3000) => {
  const end = Date.now() + ms;
  for (;;) {
    if (await test()) return;
    if (Date.now() > end) throw new Error(`timed out waiting for ${what}`);
    await sleep(40);
  }
};
const untilSnapshot = async (what, accept, ms = 5000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    if (!app.alive) throw new Error(`${what}: the owned app exited`);
    if (end - Date.now() < 1000) break;
    last = await app.snapshot({ windowId: "w1" }, { timeout: 1000 }).catch((error) => ({ error: error.message }));

      if (!last.error && last.consistent && Date.now() < end && await accept(last) && Date.now() < end) return last;

    await sleep(100);
  }
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};
const assertNativeRename = async (id, title, count) => {
  const snapshot = await untilSnapshot(`native rename of ${id}`, (state) => state.tabs.some((tab) => tab.id === id && tab.customTitle === title) &&
    state.windows.some((window) => window.id === "w1" && window.tabIds.length === count));
  assert.equal(snapshot.tabs.find((tab) => tab.id === id)?.customTitle, title);
  assert.equal(snapshot.windows.find((window) => window.id === "w1")?.tabIds.length, count);
};

const nativeGroup = async (id) => { const g = (await state()).groups[id]; return g ? { name: g.name, collapsed: !!g.collapsed } : null; };
const doubleClick = async (id) => {
  const row = await measure(id);
  assert.ok(row, `row ${id} measured`);
  const x = Math.round(row.x + Math.min(row.width / 2, 70)), y = Math.round(row.y + row.height / 2);
  await fixture("point", { x, y });
  for (const n of [1, 2]) {
    await mouse("down", x, y, n);
    await sleep(40);
    await mouse("up", x, y, n);
    await sleep(60);
  }
};
const startRename = async (id) => {
  await doubleClick(id);
  await until(`the field on ${id}`, async () => (await renaming()) === id);
  await sleep(200);
};

try {
  await sleep(2500);
  await assertSidebarPosition(app);
  const last = await measure("t2");
  const blank = { x: last.x + 60, y: Math.round(last.y + last.height + 160) };

  await rep.check("a click on the empty sidebar keeps the typed name, closes the field and opens no tab", async () => {
    const before = await tabCount();
    await startRename("t1");
    await typeKeys("w1", "Renamed");
    await sleep(200);
    const click = await press(blank.x, blank.y);
    rep.say(`clicked ${JSON.stringify(click)}`);
    await until("the field to close", async () => (await renaming()) === null);
    assert.equal(((await state()).tabs.t1.customTitle), "Renamed");
    await sleep(500);
    assert.equal(await tabCount(), before, "no new tab");
    await assertNativeRename("t1", "Renamed", before);
  });

  await rep.check("a second click there right after opens no tab either", async () => {
    const before = await tabCount();
    await startRename("t2");
    await typeKeys("w1", "Second");
    await sleep(200);
    await press(blank.x, blank.y);
    await press(blank.x, blank.y);
    await until("the field to close", async () => (await renaming()) === null);
    assert.equal(((await state()).tabs.t2.customTitle), "Second");
    await sleep(500);
    assert.equal(await tabCount(), before, "no new tab");
    await assertNativeRename("t2", "Second", before);
  });

  await rep.check("a click on another row keeps the typed name and selects that row", async () => {
    const before = await tabCount();
    const row = await measure("t2");
    await startRename("t1");
    await typeKeys("w1", "Away");
    await sleep(200);
    await press(Math.round(row.x + row.width / 2), Math.round(row.y + row.height / 2));
    await until("the field to close", async () => (await renaming()) === null);
    assert.equal(((await state()).tabs.t1.customTitle), "Away");
    await until("t2 to be the active tab", async () => (Object.values((await state()).windows.w1.activeTabIds).includes("t2")));
    assert.equal(await tabCount(), before, "no new tab");
    await assertNativeRename("t1", "Away", before);
  });

  await rep.check("Esc still cancels", async () => {
    await startRename("t0");
    await typeKeys("w1", "Nope");
    await sleep(200);
    await typeKeys("w1", "\u001b");
    await until("the field to close", async () => (await renaming()) === null);
    assert.equal(((await state()).tabs.t0.customTitle ?? null), null);
    await assertNativeRename("t0", null, await tabCount());
  });
  await rep.check("Return commits the typed name, trimmed", async () => {
    const before = await tabCount();
    await startRename("t2");
    await typeKeys("w1", "  Ret  ");
    await sleep(150);
    await typeKeys("w1", "\r");
    await until("the field to close", async () => (await renaming()) === null);
    assert.equal(((await state()).tabs.t2.customTitle), "Ret");
    await assertNativeRename("t2", "Ret", before);
  });
} finally {
  await app.quit();
}

{
  const fixture3 = sidebarSession({
    profiles: ["Personal"],
    windows: [
      { id: "w1", tabIds: ["a1", "a2", "a3"], activeTabIds: { default: "a1" }, frame: [60, 60, 1200, 800] },
      { id: "w2", tabIds: ["b1", "b2"], activeTabIds: { default: "b1" }, frame: [300, 120, 1000, 700] },
    ],
    tabs: [...["a1", "a2", "a3"].map((id) => ({ id, windowId: "w1", url: `data:text/html,<title>Tab ${id}</title>`, title: `Tab ${id}` })), ...["b1", "b2"].map((id) => ({ id, windowId: "w2", url: `data:text/html,<title>Tab ${id}</title>`, title: `Tab ${id}` }))],
  });
  fixture3.groups = { g: { id: "g", windowId: "w1", profileId: "default", name: "Grp", icon: null, color: null, collapsed: false, pinned: false, tabIds: ["a3"] } };
  app = await launch(resolve(appArg), { data: join(scratch, "data3"), session: session(fixture3), probe: true });
  try {
    await sleep(2500);

    const windowNumber = async (width) => (await app.snapshot()).windows.find(w => w.frame.width === width)?.chromeWindowNumber;
    const numbers = { w1: await windowNumber(1200), w2: await windowNumber(1000) };
    rep.log(`window numbers ${JSON.stringify(numbers)}`);
    const doubleClickIn = async (windowId, id) => {
      const row = await measure(id, windowId);
      assert.ok(row, `row ${id} in ${windowId}`);
      const x = Math.round(row.x + Math.min(row.width / 2, 70)), y = Math.round(row.y + row.height / 2);
      await fixture("point", { x, y }, windowId);
      for (const n of [1, 2]) {
        await mouse("down", x, y, n, windowId);
        await sleep(40);
        await mouse("up", x, y, n, windowId);
        await sleep(60);
      }
    };
    const mirror = async () => {
      const first = await renaming("w1"), second = await renaming("w2");
      return second ? "w2:" + second : first ? "w1:" + first : null;
    };

    await rep.check("a double-click on a group's header starts its rename, and Escape ends it", async () => {
      await doubleClickIn("w1", "g");
      await until("the group's field", async () => (await mirror()) === "w1:g");
      await typeKeys("w1", "\u001b");
      await until("the field to close", async () => (await mirror()) === null);
      assert.equal(((await state()).groups.g.name), "Grp");
    });

    await rep.check("quick begin and end several times leaves no field, and the next begin opens one", async () => {
      for (let i = 0; i < 4; i++) {
        await doubleClickIn("w1", "a2");
        await typeKeys("w1", "\u001b");
      }
      await sleep(800);
      assert.equal(await mirror(), null);
      await doubleClickIn("w1", "a2");
      await until("a2's field", async () => (await mirror()) === "w1:a2");
      await typeKeys("w1", "\u001b");
      await until("the field to close", async () => (await mirror()) === null);
    });

    await rep.check("renames in two windows at once: ending one keeps the other's", async () => {
      await doubleClickIn("w1", "a1");
      await until("a1's field", async () => (await mirror()) === "w1:a1");
      await doubleClickIn("w2", "b1");
      await until("b1's field", async () => (await mirror()) === "w2:b1");
      await typeKeys("w2", "\u001b");
      await until("w1's rename mirrored again", async () => (await mirror()) === "w1:a1");
      await typeKeys("w1", "Both");
      await typeKeys("w1", "\r");
      await until("the field to close", async () => (await mirror()) === null);
      assert.equal(((await state()).tabs.a1.customTitle), "Both");
      assert.equal(((await state()).tabs.b1.customTitle ?? null), null);
    });
  } finally {
    await app.quit();
  }
}

const sheets = !args.includes("--no-sheets");
if (sheets) {
  const group = (id, name, tabIds, extra = {}) => ({ id, name, tabIds, collapsed: true, ...extra });
  const fixture2 = sidebarSession({
    profiles: ["Personal"],
    windows: [
      { id: "w1", tabIds: ["tile", "a", "b", "c"], activeTabIds: { default: "a" }, frame: [60, 60, 1200, 800] },
      { id: "w9", tabIds: ["z"], activeTabIds: { default: "z" }, frame: [400, 200, 900, 640] },
    ],
    tabs: [{ id: "tile", windowId: "w1", url: "data:text/html,<title>Tile</title>", title: "Tile", pinned: true }, ...["a", "b", "c"].map((id) => ({ id, windowId: "w1", url: `data:text/html,<title>Tab ${id}</title>`, title: `Tab ${id}` })), { id: "z", windowId: "w9", url: "data:text/html,<title>Z</title>", title: "Z" }],
  });
  fixture2.groups = { outer: { id: "outer", windowId: "w1", profileId: "default", name: "Outer", icon: null, color: null, collapsed: true, pinned: false, tabIds: ["b"] }, inner: { id: "inner", windowId: "w1", profileId: "default", name: "Inner", icon: null, color: null, collapsed: true, pinned: false, parentId: "outer", tabIds: ["c"] } };
  app = await launch(resolve(appArg), { data: join(scratch, "data2"), session: session(fixture2), probe: true });
  try {
    await sleep(2500);
    assert.equal((await fixture("enableSheets")).enabled, true, "real sheets in this test instance");
    const begin = async (kind, id) => (await fixture("beginRename", { kind, id })).accepted;
    const sheet = () => fixture("sheet");
    const untilSheet = async (what, want) => {
      const end = Date.now() + 6000;
      for (;;) {
        const info = await sheet();
        if (want(info)) return info;
        if (Date.now() > end) throw new Error(`timed out waiting for ${what}: ${JSON.stringify(info.sheetText ?? null)}`);
        await sleep(100);
      }
    };
    const sheetKey = (info, chars, code) => fixture(code === 53 ? "escape" : "confirm", { sheetWindow: info.sheetWindow });
    const groups = async () => { const g = (await state()).groups; return { outer: g.outer?.collapsed ?? null, inner: g.inner?.collapsed ?? null, innerName: g.inner?.name ?? null }; };

    await rep.check("renaming a tab inside collapsed nested groups expands them and opens its field", async () => {
      assert.deepEqual(await groups(), { outer: true, inner: true, innerName: "Inner" });
      assert.equal(await begin("tab", "c"), true);
      await until("c's field", async () => (await renaming()) === "c");
      assert.deepEqual(await groups(), { outer: false, inner: false, innerName: "Inner" });
      await until("native groups expanded", async () => { const o = await nativeGroup("outer"), i = await nativeGroup("inner"); return o && i && !o.collapsed && !i.collapsed; });
      await typeKeys("w1", "\u001b");
      await until("the field to close", async () => (await renaming()) === null);
    });

    await rep.check("a group's inline rename trims the name", async () => {
      assert.equal(await begin("group", "inner"), true);
      await until("the group's field", async () => (await renaming()) === "inner");
      await typeKeys("w1", "  Work  ");
      await typeKeys("w1", "\r");
      await until("the field to close", async () => (await renaming()) === null);
      assert.equal((await groups()).innerName, "Work");
      await until("the native group name", async () => (await nativeGroup("inner"))?.name === "Work");
    });

    await rep.check("a pinned tile renames in a sheet: Escape keeps it, Update applies the field", async () => {
      assert.equal(await begin("tab", "tile"), true);
      let info = await untilSheet("the Rename Tab sheet", (i) => i.sheet);
      rep.log(`tile sheet ${JSON.stringify(info.sheetText)}`);
      for (const t of ["Rename Tab", "Update", "Cancel"]) assert.ok(info.sheetText.includes(t), `${t}: ${JSON.stringify(info.sheetText)}`);
      assert.equal(await renaming(), null, "no inline field for a tile");
      await sheetKey(info, "\\u001b", 53);
      await untilSheet("the sheet gone", (i) => !i.sheet);
      assert.equal(((await state()).tabs.tile.customTitle ?? null), null);
      assert.equal(await begin("tab", "tile"), true);
      info = await untilSheet("the Rename Tab sheet again", (i) => i.sheet);
      assert.equal(await begin("tab", "tile"), true);
      await sleep(400);
      assert.equal((await sheet()).sheetWindow, info.sheetWindow, "one sheet at a time");
      await sheetKey(info, "\\r", 36);
      await untilSheet("the sheet gone", (i) => !i.sheet);
      await until("the tile renamed", async () => (((await state()).tabs.tile.customTitle ?? null)) === "Tile");
    });

    await rep.check("a rename while a close sheet is up opens nothing", async () => {
      await drive("updateSettings", { warnBeforeClosingWindow: true });
      await sleep(300);
      await fixture("windowMenu");
      const info = await untilSheet("the close sheet", (i) => i.sheet);
      rep.log(`close sheet ${JSON.stringify(info.sheetText)}`);
      assert.ok(info.sheetText.some((t) => /^Close \d+ tabs?\?$/.test(t)), JSON.stringify(info.sheetText));
      assert.equal(await begin("tab", "tile"), true);
      await sleep(500);
      const during = await sheet();
      assert.equal(during.sheetWindow, info.sheetWindow, "still only the close sheet");
      assert.ok(!during.sheetText.includes("Rename Tab"), JSON.stringify(during.sheetText));
      await sheetKey(info, "\\u001b", 53);
      await untilSheet("the sheet gone", (i) => !i.sheet);
      await sleep(800);
      assert.equal((await sheet()).sheet, "", "no rename sheet afterwards");
      assert.ok((!!(await state()).windows.w1), "Cancel kept the window");
      await drive("updateSettings", { warnBeforeClosingWindow: false });
    });

    await rep.check("the palette's Rename Tab opens the inline field and commits", async () => {
      await drive("activate", "b");
      await sleep(400);
      await fixture("renameMenu");
      await until("b's field from the palette", async () => (await renaming()) === "b", 4000);
      await typeKeys("w1", "Paletted");
      await typeKeys("w1", "\r");
      await until("the field to close", async () => (await renaming()) === null);
      assert.ok((((await state()).tabs.b.customTitle ?? "")).endsWith("Paletted"));
    });

    await rep.check("with top tabs, a group renames in a Rename Group sheet", async () => {
      await drive("toggleTabLayout", "w1");
      await sleep(1500);
      assert.equal(await begin("group", "outer"), true);
      const info = await untilSheet("the Rename Group sheet", (i) => i.sheet);
      rep.log(`group sheet ${JSON.stringify(info.sheetText)}`);
      for (const t of ["Rename Group", "Update", "Cancel"]) assert.ok(info.sheetText.includes(t), `${t}: ${JSON.stringify(info.sheetText)}`);
      await sheetKey(info, "\\u001b", 53);
      await untilSheet("the sheet gone", (i) => !i.sheet);
      assert.equal(((await state()).groups.outer.name), "Outer");
      await drive("toggleTabLayout", "w1");
      await sleep(1200);
    });

    await rep.check("the Rename menu command goes through the same path", async () => {
      await drive("activate", "a");
      await until("a active", async () => (Object.values((await state()).windows.w1.activeTabIds).includes("a")));
      await sleep(300);
      await fixture("renameMenu");
      await until("the active tab's field", async () => (await renaming()) === "a", 4000);
      await typeKeys("w1", "\u001b");
      await until("the field to close", async () => (await renaming()) === null);
    });
  } finally {
    await app.quit();
  }
}
const passed = rep.summary();
if (!keep && passed) rmSync(scratch, { recursive: true, force: true });
else console.log(`data: ${scratch}`);
process.exit(passed ? 0 : 1);
