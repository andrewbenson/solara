import { useSyncExternalStore } from "react";
import { pageCommandReceipt, pageNavigationEntries, nativeEngineBackAvailable, onEngineBackChanged, nativeWorkspaceCommand, windowNativeLayoutGeneration, publishSettingsTopic } from "@solara/settings";
import { addNativeSettingsHandlers } from "../settings/nativeSettings";
import { create } from "zustand";
import { publishPageContext } from "../pageEvents";
import { useBrowser } from "../../store/browser";
import { changedIds } from "../../store/changes";
import { backSelection } from "../../store/openers";
import { useShallow } from "zustand/react/shallow";
import { backAction, knownHistoryFor, type BackAction } from "./backAction";
import { internalPageOf, tabDestination } from "../pages/urls";
import { pageOf, patchPage, usePage } from "./pageState";

const store = () => useBrowser.getState();

const livePageId = (tabId: string) => store().tabs[tabId]?.pageIn ?? tabId;

const subscribeEngineBack = (notify: () => void) => {
  const subscription = onEngineBackChanged(notify);
  return () => subscription?.remove();
};

export function useBackState(tabId: string): { pageId: string; action: BackAction; canGoForward: boolean; engineBack: boolean } {
  const { pageId, opener, canGoBack, canGoForward, hasLive } = useBrowser(useShallow((s) => backSelection(s, tabId)));
  const newTabShown = usePage(pageId, (p) => !!p.newTabShown);
  const engineBack = useSyncExternalStore(subscribeEngineBack, () => nativeEngineBackAvailable(pageId));
  const backToNewTab = usePage(pageId, (p) => p.backToNewTab);
  const historyKnown = usePage(pageId, knownHistoryFor(opener));
  return { pageId, canGoForward, engineBack, action: backAction({ newTabShown, canGoBack, engineBack, backToNewTab, historyKnown: hasLive && historyKnown, opener }) };
}

export function useHistoryAvailability(tabId: string) {
  const { action, canGoForward } = useBackState(tabId);
  const shown = usePage(tabId, (p) => !!p.newTabShown);
  return { back: action !== "none", forward: shown || canGoForward };
}

export function goBack(tabId: string): void {
  nativeWorkspaceCommand("back", JSON.stringify({ tabId }), null);
}

export function goForward(tabId: string): void {
  nativeWorkspaceCommand("forward", JSON.stringify({ tabId }), null);
}

function showNewTab(tabId: string, keep?: { url: string; title: string }) {
  const tab = store().tabs[tabId];
  if (!tab?.url) return;
  patchPage(tabId, { newTabShown: { url: keep?.url ?? tab.url, title: keep?.title ?? tab.title, favicon: tab.favicon }, status: "" });
  publishPageContext(tabId);
  const internal = internalPageOf(tabDestination(tab)) !== null;
  store().updateTab(tabId, { url: "", title: "", favicon: null, ...(internal ? { navigation: null } : {}) });
}

function hideNewTab(tabId: string) {
  const kept = pageOf(tabId).newTabShown;
  if (!kept) return;
  patchPage(tabId, { newTabShown: null });
  publishPageContext(tabId);
  store().updateTab(tabId, { url: kept.url, title: kept.title, favicon: kept.favicon });
}

useBrowser.subscribe((s, prev) => {
  for (const id of changedIds(s.tabs, prev.tabs)) {
    const tab = s.tabs[id];
    const before = prev.tabs[id];
    if (!tab || !before) continue;
    if (!tabDestination(before) && internalPageOf(tabDestination(tab)) && !pageOf(id).backToNewTab) patchPage(id, { backToNewTab: true });
  }
});

export type HistoryItem = {
  key: string;
  title: string;
  url: string;
  offset: number | "newTab";
  fromOffset?: number;
};

export async function historyItems(asked: string, direction: -1 | 1, max = 15): Promise<HistoryItem[]> {
  const tabId = livePageId(asked);
  const page = pageOf(tabId);
  const list = await pageNavigationEntries(asked);
  const current = list.findIndex((e) => e.current);
  if (page.newTabShown) {
    if (direction < 0) return [];
    const items: HistoryItem[] = [];
    for (let i = Math.max(current, 0); i < list.length && items.length < max; i++) {
      const e = list[i]!;
      items.push({ key: String(i), title: e.title || e.url, url: e.url, offset: i - current });
    }
    if (!items.length) items.push({ key: "kept", title: page.newTabShown.title || page.newTabShown.url, url: page.newTabShown.url, offset: 0 });
    return items;
  }
  const items: HistoryItem[] = [];
  if (current >= 0) {
    for (let i = current + direction; i >= 0 && i < list.length && items.length < max; i += direction) {
      const e = list[i]!;
      items.push({ key: String(i), title: e.title || e.url, url: e.url, offset: i - current });
    }
  }
  if (direction < 0 && page.backToNewTab && items.length < max) items.push({ key: "newTab", title: "New Tab", url: "", offset: "newTab", fromOffset: -Math.max(0, current) });
  return items;
}

export async function goToHistoryItem(tabId: string, item: HistoryItem, current = () => true, document?: string | null): Promise<void> {
  if (!current()) return;
  const newTab = item.offset === "newTab";
  const offset = typeof item.offset === "number" ? item.offset : item.fromOffset ?? 0;
  nativeWorkspaceCommand("historyItem", JSON.stringify({ tabId, offset, newTab, document }), null);
}

let nativeMenuRequest = 0;
let compatibilityMenuRequest = 0;

type HistoryMenu = {
  tabId: string;
  direction: -1 | 1;
  items: HistoryItem[];
  instance: number;
  pageId: string;
  document: string | null;
  current: () => boolean;
};
export const useHistoryMenu = create<{ menu: HistoryMenu | null }>(() => ({ menu: null }));

export async function openHistoryMenu(tabId: string, direction: -1 | 1) {
  const windowId = store().tabs[tabId]?.windowId;
  const generation = windowId ? windowNativeLayoutGeneration(windowId) : 0;
  if (generation > 0) {
    publishSettingsTopic("pane.navigationMenu", { windowId, tabId, generation, direction, request: ++nativeMenuRequest });
    return;
  }
  const instance = ++compatibilityMenuRequest;
  const pageId = livePageId(tabId);
  const document = pageCommandReceipt(pageId);
  const tab = store().tabs[pageId];
  const current = () => instance === compatibilityMenuRequest && livePageId(tabId) === pageId &&
    store().tabs[tabId]?.windowId === windowId && store().tabs[pageId]?.windowId === tab?.windowId &&
    store().tabs[pageId]?.navigation?.seq === tab?.navigation?.seq && store().tabs[pageId]?.url === tab?.url &&
    pageCommandReceipt(pageId) === document;
  const items = await historyItems(tabId, direction);
  if (!items.length || !current()) return;
  useHistoryMenu.setState({ menu: { tabId, direction, items, instance, pageId, document, current } });
}

export const closeHistoryMenu = () => useHistoryMenu.setState({ menu: null });


addNativeSettingsHandlers({
  "pane.historyPresentation": (tabId: string, windowId: string, sourceUrl: string, showing: boolean,
    document?: string | null, firstUrl?: string | null, firstTitle?: string | null) => {
    const tab = store().tabs[tabId];
    if (tab?.windowId !== windowId || tab.url !== sourceUrl || pageCommandReceipt(tabId) !== (document ?? null)) return false;
    if (showing && !pageOf(tabId).backToNewTab) return false;
    if (showing) showNewTab(tabId, typeof firstUrl === "string" ? { url: firstUrl, title: firstTitle ?? "" } : undefined);
    else hideNewTab(tabId);
    return true;
  },
});
