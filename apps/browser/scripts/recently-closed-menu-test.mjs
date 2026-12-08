import assert from "node:assert/strict";
import { resolve, join } from "node:path";
import { launch, session, sleep } from "../../../scripts/lib/instance.mjs";

const [appPath, output] = process.argv.slice(2);
assert.ok(appPath && output, "usage: node recently-closed-menu-test.mjs <Debug app> <fresh output directory>");
const layout = process.env.SOLARA_NATIVE_WINDOW_LAYOUT ?? "1";
const archived = { profileId: "default", url: "about:blank#archive", title: "Archived Tab" };
const app = await launch(resolve(appPath), {
  data: join(resolve(output), "data"), fresh: true, keepData: true, onboarded: true,
  env: { SOLARA_NATIVE_WINDOW_LAYOUT: layout },
  session: session({
    tabs: [{ id: "a" }, { id: "b" }],
    settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
    closedTabs: [{ kind: "tab", id: "older", tab: archived, windowId: "w1", index: 0, closedAt: 10 }],
    closedWindows: [{
      kind: "window", id: "archived-window", window: { profileId: "default", sidebarOpen: true },
      tabs: [{ ...archived, active: true }], groups: [], closedAt: 20,
    }],
    closedGroups: [{
      kind: "group", id: "archived-group", group: { id: "group", name: "Archived Group", pinned: false },
      tabs: [archived], windowId: "w1", index: 0, closedAt: 30,
    }],
  }),
});

const menu = async () => (await app.probe("history.menu", { windowId: "w1" })).items;
const titles = (rows) => rows.map(({ title }) => title);
async function waitFor(label, read, matches) {
  const deadline = Date.now() + 8000;
  let last;
  do {
    assert.ok(app.alive, "fixture exited");
    try {
      last = await read();
    } catch (error) {
      if (!["notReady", "windowGone"].includes(error.code)) throw error;
    }
    if (matches(last)) return last;
    await sleep(100);
  } while (Date.now() < deadline);
  assert.fail(`${label}: ${JSON.stringify(last)}`);
}

try {
  const read = () => app.snapshot({ windowId: "w1", fields: ["windows.id", "windows.shell", "windows.selectedTabId", "tabs.title", "tabs.url"] });
  const { windows: [window] } = await app.waitForSnapshot(
    { windowId: "w1", fields: ["windows.shell"] }, ({ windows }) => !!windows[0]?.shell);
  assert.equal(window.shell.contract.nativeLayout, layout === "1");
  const rows = await waitFor("archived rows", menu, (rows) => titles(rows).includes("Archived Group (1 Tab)"));
  assert.deepEqual(titles(rows).slice(3), [
    "Recently Closed", "Window (1 Tab)", "Archived Tab", "-", "Recently Closed Groups", "Archived Group (1 Tab)",
  ]);
  assert.equal(rows.find(({ title }) => title === "Show History…").key, "y");

  const restored = await app.probe("history.menu", { windowId: "w1", item: "Archived Tab" });
  assert.equal(restored.performed, true);
  await waitFor("restored tab leaves History", menu, (rows) => !titles(rows).includes("Archived Tab"));
  const tab = await waitFor("restored tab", async () => {
    const snapshot = await read();
    return snapshot.tabs.length === 3 && snapshot.tabs.find((tab) =>
      tab.id === snapshot.windows[0]?.selectedTabId && tab.url === archived.url);
  }, Boolean);

  const close = await app.probe("input.key", { windowId: "w1", key: "w", keyCode: 13, modifiers: ["command"], focus: "window" });
  assert.ok(["menu", "window"].includes(close.handledBy));
  await waitFor("restored tab closes", read, ({ tabs }) => tabs.length === 2 && tabs.every(({ id }) => id !== tab.id));
  const reclosed = tab.title || tab.url;
  const changed = await waitFor("native close enters History", menu, (rows) => titles(rows).includes(reclosed));
  assert.deepEqual(titles(changed).slice(3, 6), ["Recently Closed", reclosed, "Window (1 Tab)"]);
  assert.equal(changed.find(({ title }) => title === "Show History…").key, "y");
  assert.deepEqual(titles(await menu()), titles(changed));
  assert.equal((await app.probe("storeUnavailable.state")).reactNativeStarted, false);
  console.log(`PASS History menu hydration, native restore and close, and shortcut retention in layout ${layout}`);
} finally {
  await app.quit();
}
