import { fixtureProbe } from "./driver-b-probe.mjs";
import { pageProbe } from "./page-probe.mjs";
import { sleep } from "./instance.mjs";

export function mediaProbe(app, windowId = "w1", timeout = 5000) {
  const drive = (action, args = {}) => fixtureProbe(app, { action, windowId, ...args }, { timeout });
  const workspace = async () => (await drive("workspaceSnapshot")).data;
  const rows = async (kind, id = windowId) => JSON.parse((await drive("mediaRows", { kind, windowId: id })).json);
  const surfaces = (id = windowId) => drive("mediaSurfaces", { windowId: id });
  const act = async (id, command) => {
    if (command.startsWith("hit:")) {
      const [x, y] = command.slice(4).split(",").map(Number);
      return (await drive("hit", { windowId: id, x, y })).hit;
    }
    if (command.startsWith("mouse:")) {
      const [, phase, point] = command.split(":");
      const [x, y] = point.split(",").map(Number);
      return (await drive("windowMouse", { windowId: id, phase, x, y })).result;
    }
    return (await drive("fixtureWindow", { windowId: id, command })).result;
  };
  const hover = async (id, [x, y]) => {
    await drive("pointer", { windowId: id, x, y });
    return act(id, `mouse:moved:${x},${y}`);
  };
  const click = async (id, point) => {
    await hover(id, point);
    await sleep(60);
    await act(id, `mouse:down:${point.join(",")}`);
    await sleep(60);
    return act(id, `mouse:up:${point.join(",")}`);
  };
  const switchTab = async (tabId) => {
    const { windowId } = (await workspace()).tabs[tabId];
    await pageProbe(app).activate(windowId, tabId);
    await drive("focusWindow", { windowId });
  };
  return { drive, workspace, rows, surfaces, act, hover, click, switchTab };
}
