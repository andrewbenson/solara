#!/usr/bin/env node
import assert from "node:assert/strict";
import { sidebarSession, assertSidebarPosition } from "./sidebar-position-test.mjs";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg || resolve(appArg).startsWith("/Applications/")) {
  console.error("usage: node pin-rows-test.mjs <Debug Solara.app under apps/browser/build-*> [--native] [--keep-data]");

  process.exit(2);
}
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-pin-rows-"));
const rep = reporter(join(scratch, "pin-rows-test.log"), { name: "pin-rows-test" });
const ids = ["a", "b", "c", "d"];
const tabs = ids.map((id) => ({ id, url: `data:text/html,<title>Tab ${id}</title>`, title: `Tab ${id}` }));
const fixture = sidebarSession({
  profiles: ["Personal"],
  windows: [{ id: "w1", tabIds: ids, activeTabIds: { default: "a" }, frame: [60, 60, 1200, 800] }],
  tabs,
});
fixture.groups = { g: { id: "g", windowId: "w1", profileId: "default", name: "Grp", icon: null, color: null, collapsed: false, pinned: false, tabIds: ["b", "c"] } };

const app = await launch(resolve(appArg), {
  data: join(scratch, "data"),
  session: session(fixture),
  probe: true, onboarded: true, ready: false,
});
const windowId = "w1";
const probe = (action, args = {}) => app.probe("sidebar.driver", { action, windowId, ...args });
const nativeView = () => probe("pins");
const until = async (what, read, accept, ms = 5000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    if (!app.alive) throw new Error(`${what}: the owned app exited`);
    last = await read().catch((error) => ({ error: error.message }));
    if (last && !last.error && accept(last)) return last;
    await sleep(80);
  }
  throw new Error(`${what}: never matched (${JSON.stringify(last)})`);
};
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const expectView = (what, wanted) => until(what, nativeView,
  (view) => Object.entries(wanted).every(([key, value]) => same(view[key], value)));
const select = async (active, selection) => {
  await probe("select", { active, selection });
  await until(`${active} active`, nativeView, (value) => value.active === active && same(value.selection, selection));
};
const viaPalette = async () => assert.equal((await probe("pinPalette")).handled, true);
const viaMenu = () => app.probe("input.key", { windowId, key: "d", keyCode: 2, modifiers: ["command"], focus: "window" });

try {
  await sleep(2500);
  await assertSidebarPosition(app);
  await expectView("the fixture", { rows: [], list: ["a", "b", "c", "d"], group: ["b", "c"] });
  assert.equal((await app.probe("storeUnavailable.state")).reactNativeStarted, false);

  await rep.check("the palette's Move to Pinned takes a grouped tab to the rows, and Move out of Pinned puts it back in its group", async () => {
    await select("c", []);
    await viaPalette();
    await expectView("c in the rows", { rows: ["c"], list: ["a", "b", "d"] });
    await select("c", []);
    await viaPalette();
    await expectView("c back in its group", { rows: [], list: ["a", "b", "c", "d"], group: ["b", "c"] });
  });

  await rep.check("the menu's Move to Pinned on a selection, and back in order", async () => {
    await select("a", ["a", "d"]);
    await viaMenu();
    await expectView("a and d in the rows", { rows: ["a", "d"], list: ["b", "c"] });
    await select("a", ["a", "d"]);
    await viaMenu();
    await expectView("a and d back", { rows: [], list: ["a", "b", "c", "d"], group: ["b", "c"] });
  });

  await rep.check("neighbours pinned one at a time come back in their order", async () => {
    for (const id of ["d", "c"]) {
      await select(id, [id]);
      await viaPalette();
      await until(`${id} in the rows`, nativeView, (v) => v.rows.includes(id));
    }
    await select("c", ["c", "d"]);
    await viaMenu();
    await expectView("c and d back", { rows: [], list: ["a", "b", "c", "d"], group: ["b", "c"] });
  });

  await rep.check("on a tile, Move out of Pinned unpins it rather than making it a row", async () => {
    await probe("pinTile", { tabId: "d" });
    await expectView("d a tile", { pinned: ["d"], rows: [] });
    assert.equal((await app.probe("storeUnavailable.state")).reactNativeStarted, false);
    await select("d", []);
    await viaPalette();
    await expectView("d unpinned", { pinned: [], rows: [] });
  });
} finally {
  await app.quit();
}
const passed = rep.summary();
if (!keep && passed) rmSync(scratch, { recursive: true, force: true });
else console.log(`data: ${scratch}`);
process.exit(passed ? 0 : 1);
