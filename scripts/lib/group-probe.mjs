import { sleep } from "./instance.mjs";
import { windowFixture } from "./window-fixture.mjs";

export function groupProbe(app) {
  const sidebar = (action, args = {}, windowId = "w1") => app.probe("sidebar.driver", { action, windowId, ...args });
  const state = () => app.probe("workspace.commands", { action: "state" });
  const fixture = windowFixture(app, "w1");
  const inspect = (action, args = {}, windowId = "w1") => app.probe("sidebar.groupFixture", { action, windowId, ...args });
  const point = async (windowId, x, y) => {
    await inspect("point", { x, y }, windowId);
    await sleep(450);
  };
  const hits = async (windowId, xs, ys, sheetWindow = null) =>
    (await inspect("hits", { xs, ys, sheetWindow }, windowId)).hits;
  return {
    sidebar, state, fixture, inspect, point, hits,
    async click(windowId, x, y) {
      await point(windowId, x, y);
      for (const event of ["down", "up"]) {
        await inspect("mouse", { x, y, event, sheetWindow: null }, windowId);
        await sleep(event === "down" ? 40 : 450);
      }
    },
    async group(tabIds, name) {
      const { id } = await sidebar("createGroup", { tabIds, name });
      await sleep(1300);
      return id;
    },
    async header(windowId, groupId) {
      await sidebar("startDragProbe", {}, windowId);
      const view = await app.snapshot({ windowId, tabDrag: true });
      return view.windows.find((w) => w.id === windowId).sidebarDrag.items.find((item) =>
        item.kind === "group" && (item.groupId === groupId || String(item.key).includes(groupId)));
    },
    async stripItems() {
      const view = await app.snapshot({ windowId: "w1", topStrip: true });
      return view.windows.find((w) => w.id === "w1").topStrip.items.items;
    },
    async layout(tabLayout) {
      await fixture.settings({ tabLayout });
      await sleep(tabLayout === "top" ? 1800 : 1200);
    },
  };
}
