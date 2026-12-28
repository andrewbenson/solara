import assert from "node:assert/strict";
import { sidebarSession, assertSidebarPosition } from "./sidebar-position-test.mjs";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session } from "../../../scripts/lib/instance.mjs";
import { fixturePage } from "../../../scripts/lib/fixture-html.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error("usage: node sidebar-click-test.mjs <Debug Solara.app> [--port=<DevTools port>] [--keep-data]\n\nOne click on a sidebar tab or pinned tile opens it, through AppKit's event path: as its hover card appears, under another tile's appearing card, after a New Tab and after closing a pinned tab.");
  process.exit(2);
}
const appPath = resolve(appArg);
const port = args.find((a) => a.startsWith("--port="))?.slice(7);
const keep = args.includes("--keep-data");
if (keep) process.env.AC_KEEP_DATA = "1";
const scratch = mkdtempSync(join(tmpdir(), "ac-sidebar-click-"));
const data = join(scratch, "data");
const rep = reporter(join(scratch, "sidebar-click-test.log"), { name: "sidebar-click-test" });

const server = createServer((req, res) => {
  const name = req.url.slice(1) || "root";
  res.writeHead(200, { "content-type": "text/html" });
  res.end(fixturePage(name, { bodyStyle: "font:40px sans-serif" }));
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const url = (name) => `http://127.0.0.1:${server.address().port}/${name}`;
const tab = (id, extra = {}) => ({ id, url: url(id), title: id.toUpperCase(), ...extra });
const fixture = session(sidebarSession({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [
    tab("p1", { pinned: true, pinnedUrl: url("p1") }),
    tab("p2", { pinned: true, pinnedUrl: url("p2") }),
    tab("pr", { pinned: true, pinnedUrl: url("pr"), pinnedAsRow: true }),
    tab("a"), tab("b"), tab("c"),
  ],
}));

let app = null;
const selected = async () => (await app.snapshot({ windowId: "w1", fields: ["windows.selectedTabId"] })).windows[0]?.selectedTabId;
const press = (key, keyCode) => app.probe("input.key", { windowId: "w1", key, keyCode, modifiers: ["command"] });
const clickTab = async (id) => {
  const { frame } = await app.probe("sidebar.row", { windowId: "w1", id });
  assert.ok(frame?.width > 0 && frame.height > 0, `${id} has a visible native row`);
  assert.equal((await app.probe("input.click", { windowId: "w1",
    x: frame.x + Math.min(frame.width / 2, 60), y: frame.y + frame.height / 2 })).delivered, true);
  await selectedByNative(id);
  return selected();
};
const selectedByNative = async (id) => {
  const { windows: [window] } = await app.waitForSnapshot(
    { windowId: "w1", fields: ["windows.selectedTabId", "windows.tabIds"] },
    ({ windows }) => windows[0]?.selectedTabId === id, { timeout: 5000 });
  assert.ok(window.tabIds.includes(id), `${id} belongs to the native window`);
};

async function asCardMounts(hoverId, clickId, rounds) {
  const misses = [];
  let clicked = 0;
  for (let tries = 0; clicked < rounds && tries < rounds * 4; tries++) {
    assert.equal(await clickTab("c"), "c", "c opens before each round");
    await selectedByNative("c");
    await app.probe("sidebar.driver", { action: "pointer", windowId: "w1", x: -1, y: 1 });
    const r = await app.probe("sidebar.hoverClick", { windowId: "w1", hoverId, clickId });
    if (!r.fading) continue;
    const state = await app.waitForSnapshot({ windowId: "w1", fields: ["windows.selectedTabId"] },
      ({ windows }) => windows[0]?.selectedTabId !== r.before, { timeout: 3000 }).catch(() => null);
    r.shown = state?.windows[0]?.selectedTabId;
    rep.log(`${hoverId} -> ${clickId}: ${JSON.stringify(r)}`);
    if (r.card !== hoverId || r.before === clickId || !r.fading) continue;
    clicked++;
    if (r.shown !== clickId) misses.push(r.shown);
    if (r.shown === clickId) await selectedByNative(clickId);
  }
  assert.equal(clicked, rounds, `a click reached ${clickId} while ${hoverId}'s card faded in on ${clicked} of ${rounds} rounds`);
  assert.deepEqual(misses, [], `${misses.length} of ${rounds} clicks on ${clickId} did nothing`);
  return `${rounds} clicks`;
}

try {
  app = await launch(appPath, { data, port, session: fixture, onboarded: true });
  rep.log(`instance: pid ${app.pid}, DevTools port ${app.port}, data ${data}`);
  await selectedByNative("a");
  await assertSidebarPosition(app);

  for (const id of ["p1", "p2", "pr", "a"])
    await rep.check(`a click on ${id} in the frame its hover card appears opens it`, () => asCardMounts(id, id, 4));
  await rep.check("a click on p2 while p1's card fades in over it opens p2", () => asCardMounts("p1", "p2", 4));

  await rep.check("after a New Tab, each tab opens on its first click", async () => {
    await clickTab("a");
    const archive = async () => (await app.snapshot({ fields: ["root.closedTabIds"] })).closedTabIds;
    const closed = await archive();
    await press("t", 17);
    const placeholderIn = ({ tabs, windows }) => tabs.find(tab => tab.id === windows[0]?.selectedTabId && tab.newTabPlaceholder);
    const placeholder = placeholderIn(await app.waitForSnapshot({
      windowId: "w1", fields: ["tabs.newTabPlaceholder", "windows.selectedTabId"],
    }, placeholderIn));
    await selectedByNative(placeholder.id);
    assert.ok((await app.probe("sidebar.row", { windowId: "w1", id: "a" })).frame, "native sidebar rows are observed");
    assert.equal((await app.probe("sidebar.row", { windowId: "w1", id: placeholder.id })).frame, null,
      "the selected placeholder has no duplicate ordinary row");
    for (const id of ["b", "a", "p1", "pr", "c"]) {
      assert.equal(await clickTab(id), id, `${id} after a New Tab`);
      await selectedByNative(id);
    }
    await app.waitForSnapshot({ windowId: "w1", fields: ["tabs.id"] },
      ({ tabs }) => tabs.every(({ id }) => id !== placeholder.id));
    assert.deepEqual(await archive(), closed, "discard does not add a reopen entry");
  });

  await rep.check("a closed pinned tab opens on its first click", async () => {
    for (const id of ["p1", "pr"]) {
      assert.equal(await clickTab(id), id);
      await selectedByNative(id);
      await press("w", 13);
      await app.waitForSnapshot({ windowId: "w1", fields: ["windows.selectedTabId", "windows.tabIds"] },
        ({ windows }) => windows[0]?.selectedTabId !== id && windows[0]?.tabIds.includes(id));
      assert.equal(await clickTab("b"), "b");
      await selectedByNative("b");
      assert.equal(await clickTab(id), id, `${id} after closing it`);
      await selectedByNative(id);
    }
  });
} finally {
  await app?.quit();
  server.close();
  if (!keep) rmSync(data, { recursive: true, force: true });
  else rep.say(`data: ${data}`);
}
process.exit(rep.summary() ? 0 : 1);
