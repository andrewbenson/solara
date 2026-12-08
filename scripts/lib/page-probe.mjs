export function pageProbe(app) {
  const run = (action, args = {}) => app.probe("page.driver", { action, ...args });
  return {
    run,
    waitForWindows: (...windowIds) => app.waitForSnapshot({}, ({ windows }) =>
      windowIds.every(id => windows.some(window => window.id === id && window.chromeWindowNumber != null))),
    openTab: async (windowId, url) => (await run("openTab", { windowId, url })).id,
    openNewTab: (windowId) => run("openNewTab", { windowId }),
    activate: (windowId, tabId) => run("activate", { windowId, tabId }),
    navigate: (tabId, url) => run("navigate", { tabId, url }),
    closeTab: (windowId, tabId) => run("closeTab", { windowId, tabId }),
    openLittle: async (url) => (await run("openLittle", { url })).id,
    closeWindow: (windowId) => run("closeWindow", { windowId }),
    setting: (name, value) => run("setting", { name, value }),
    personalize: (windowId, mode = "state", argument = null) => run("personalize", { windowId, mode, argument }),
    personalizeState: (windowId) => run("personalizeState", { windowId }),
    magnet: (windowId) => run("magnet", { windowId }),
    downloads: async () => (await run("downloads")).items,
  };
}
