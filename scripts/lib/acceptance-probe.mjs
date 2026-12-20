import { fixtureProbe } from "./driver-b-probe.mjs";
import { pageProbe } from "./page-probe.mjs";

export function acceptanceProbe(current) {
  const probe = (action, args = {}) => fixtureProbe(current(), { action, ...args }, { timeout: 60000 });
  const read = async (select = state => state) => select((await probe("workspaceSnapshot")).data);
  const windowFor = tabId => read(s => tabId ? s.tabs[tabId]?.windowId : s.windowOrder[0]);
  const drive = async (action, args = {}) => probe(action, { windowId: args.windowId ?? await windowFor(args.tabId), ...args });
  const command = async (name, ...args) => JSON.parse((await drive("commandFixture", { name, arguments: args })).json);
  const page = async (tabId, method, ...args) => {
    const { value } = await drive("fixturePage", { tabId, method, arguments: args });
    return method === "evaluate" && typeof value === "string" ? JSON.parse(value) : value;
  };
  const mounted = async tabId => {
    const windowId = await windowFor(tabId);
    return !!windowId && (await drive("pageMapping", { windowId, tabId })).mounted;
  };
  const browserOf = async tabId => {
    const windowId = await windowFor(tabId);
    return windowId && (await drive("pageMapping", { windowId, tabId })).browserId || null;
  };
  const activate = async tabId => pageProbe(current()).activate(await windowFor(tabId), tabId);
  const closeTab = async tabId => pageProbe(current()).closeTab(await windowFor(tabId), tabId);
  const closeWindow = windowId => command("closeWindow", windowId);
  const focus = windowId => drive("focusWindow", { windowId });
  const split = async (ids, orientation = "horizontal") => (await drive("splitTabs", { windowId: await windowFor(ids[0]), ids, orientation })).id;
  const engine = async (method, ...args) => (await probe("engineFixture", { method, arguments: args })).value;
  const promptWindow = tabId => read(s => s.tabs[tabId]?.windowId ?? s.windowOrder[0]);
  const promptState = async (tabId, kind) => (await drive("promptState", { windowId: await promptWindow(tabId), tabId }))[kind] ?? null;
  const promptAnswer = async (tabId, kind, id, answer, option = "") =>
    (await drive("promptAnswer", { windowId: await promptWindow(tabId), tabId, kind, id, answer, option })).ok;
  const openWindow = options => command("createWindow", options);
  const openUrls = async (urls, windowId) => {
    for (const url of urls) await command("newTab", windowId, { url });
  };
  const fieldValues = async windowId => {
    const tabId = await read(s => s.windows[windowId]?.activeTabIds[s.windows[windowId].profileId]);
    const panel = await drive("bar", { windowId, operation: "state" });
    const hero = await drive("bar", { windowId, tabId, operation: "state" });
    return [panel.typed, hero.typed].filter(value => value != null);
  };
  return { probe, drive, read, command, windowFor, page, mounted, browserOf, activate, closeTab, closeWindow, focus, split,
    engine, promptState, promptAnswer, openWindow, openUrls, fieldValues };
}
