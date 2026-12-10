import { copyFileSync } from "node:fs";
import { join } from "node:path";

export function extensionsProbe(app, homeWindowId) {
  const run = (action, args = {}, windowId = homeWindowId) => app.probe("driver.b", { action, windowId, ...args });
  const command = async (action, args, windowId) => {
    const result = await run(action, args, windowId);
    if (result.error) throw new Error(result.error);
    return result;
  };
  return {
    run,
    install: (path) => run("extensionInstall", { path }),
    uninstall: (id) => run("extensionUninstall", { id }),
    refresh: () => run("extensionRefresh"),
    catalog: () => run("extensionCatalog"),
    popup: (target) => run("extensionPopup", { target }),
    pin: (id) => command("extensionPin", { id }),
    open: (windowId, tabId, id, requiresActive = false) => command("extensionOpen", { id, tabId, requiresActive }, windowId),
    toolbar: (tabId, windowId) => run("extensionToolbar", { tabId }, windowId),
    menu: (source, choice, args) => run("extensionMenu", { source, choice, ...args }),
    hit: async (windowId, x, y) => (await run("hit", { x, y }, windowId)).hit,
    mouse: (windowId, phase, x, y) => run("windowMouse", { phase, x, y }, windowId),
    async capture(windowId, path, target) {
      const { artifact } = await app.probe("view.capture", { windowId, target });
      copyFileSync(join(app.probeData ?? app.data, artifact), path);
    },
  };
}
