import { fixtureProbe } from "./driver-b-probe.mjs";
import { settingsProbe } from "./settings-probe.mjs";

export async function historyProbe(app) {
  const state = await app.waitForSnapshot({}, (s) => s.windows.some((w) => w.chromeWindowNumber));
  const windowId = state.windows.find((w) => w.chromeWindowNumber).id;
  const call = (action, args = {}) => fixtureProbe(app, { windowId, action, ...args });
  const settings = settingsProbe(app);
  return {
    windowId, call, settings,
    open: () => call("historyOpen"),
    navigate: (tabId, url) => call("historyNavigate", { tabId, url }),
    select: async (tabId, url) => (await call("historySelect", { tabId, url })).ok,
    mutate: async (operation, url = null) => (await call("historyMutation", { operation, url })).ok,
    page: async (query, cursor = null, limit = 100, engine = "") =>
      (await call("historyPage", { engine, query, cursor, limit })).page,
    pages: async () => JSON.parse((await call("libraryViews")).pages).pages,
    seed: (rows, engine = "") => call("historyImport", { engine, payload: { rows } }),
    entries: async () => (await call("historyQuery", { payload: {} })).entries,
    ensure: async (engine) => (await call("historyEnsure", { engine })).loaded,
  };
}
