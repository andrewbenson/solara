export const workspace = (app) => app.probe("workspace.commands", { action: "state" });
export const command = (app, method, ...args) => app.probe("workspace.commands", { action: "dispatch", method, args }).then(reply => reply.result);
export const registrations = (app) => app.probe("layout.fixture", { action: "registrations" });
export const closeDriver = (app, action, args = {}) => app.probe("window.closeDriver", { action, ...args });
export const profileFixture = (app, action, profile = "default", args = {}) =>
  app.probe("profiles.fixture", { action, profile, ...args }, { timeout: 30000 });
export const profileStats = (app, argument) => app.probe("settings.ui", { action: "profileStats", argument });
export async function gesture(app, windowId, x, y, steps, interrupt = "none") {
  const { pageCount, ...receipt } = await app.probe("gesture.fixture", { windowId, x, y, steps, interrupt }, { timeout: 15000 });
  for (let page = 1; page < pageCount; page++) {
    const next = await app.probe("gesture.receipt", { startNs: receipt.startNs, page });
    receipt.events.push(...next.events);
    receipt.acks.push(...next.acks);
  }
  return receipt;
}
export const pager = (app, windowId, action = "read") => app.probe("pager.fixture", { windowId, action });

export function stripTools(app) {
  const request = (action, args = {}, windowId = "w1") =>
    app.probe("strip.fixture", { action, windowId, ...args }).then(r => r.value);
  const strip = (action = "read", item = "", x = 0, y = 0, id) => request(action, { item, x, y }, id);
  const scan = async (kind, xs, y, id = "w1") => {
    const values = [];
    for (let i = 0; i < xs.length; i += 128) {
      values.push(...await request("scan", { kind, xs: xs.slice(i, i + 128), y }, id));
    }
    return values;
  };
  const file = (windowId, phase, x, y, payload = {}) => request("file", { phase, x, y, payload }, windowId);
  const win = async id => (await closeDriver(app, "inventory")).windows.find(w => w.id === id)?.number;
  const act = async (id, event) => {
    if (event.startsWith("hit:")) {
      const [x, y] = event.slice(4).split(",").map(Number);
      return (await scan("hit", [x], y, id))[0];
    }
    return (await closeDriver(app, "event", { number: await win(id), event })).value;
  };
  const postDrag = (id, path, delay = 0) => request("drag", {
    points: path.split(";").map(p => p.split(",").map(Number)), delay,
  }, id);
  return { strip, scan, act, file, win, postDrag, request };
}
