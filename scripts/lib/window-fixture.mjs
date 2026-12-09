import { sleep } from "./instance.mjs";

export function windowFixture(app, windowId) {
  const command = (action, args = {}, options) => app.probe("window.fixture", { action, windowId, ...args }, options);
  const view = (options) => command("view", {}, options);
  return {
    command,
    view,
    open: async (options = {}) => (await command("open", { options })).tabId,
    activate: (tabId) => command("activate", { tabId }),
    navigate: (tabId, url) => command("navigate", { tabId, url }),
    select: (tabIds) => command("select", { tabIds }),
    settings: (settings) => command("settings", { settings }),
    async until(label, predicate, timeout = 8000) {
      const deadline = Date.now() + timeout;
      let last;
      while (Date.now() < deadline) {
        if (!app.alive) throw new Error(`${label}: the owned instance exited`);
        const projection = await view({ timeout: Math.min(1000, deadline - Date.now()) }).catch(() => null);
        if (projection) {
          last = projection;
          const result = predicate(projection);
          if (result) return result;
        }
        await sleep(100);
      }
      throw new Error(`${label}: deadline (last snapshot ${JSON.stringify(last)})`);
    },
  };
}
