import { readWorkspace, readWorkspaceTab, useNativeTabProjection, useNativeWorkspaceProjection } from "../../store/workspaceReads";
import { useCallback, useSyncExternalStore } from "react";
import { pageCommandReceipt, pageNavigationEntries, nativeEngineBackAvailable, onEngineBackChanged, nativeWorkspaceCommand, windowNativeLayoutGeneration, publishSettingsTopic } from "@solara/settings";
import { nativeForwardOverlay, readTabProjection } from "@solara/store";
import { create } from "zustand";
import { backSelection } from "../../store/openers";
import { backAction, knownHistoryFor, type BackAction } from "./backAction";
import { pageOf, usePage } from "./pageState";


const livePageId = (tabId: string) => readWorkspaceTab(tabId)?.pageIn ?? tabId;

const subscribeEngineBack = (notify: () => void) => {
  const subscription = onEngineBackChanged(notify);
  return () => subscription?.remove();
};

const backProjectionChanged = () => true;
const equalBackProjection = (a: ReturnType<typeof backSelection>, b: ReturnType<typeof backSelection>) =>
  a.pageId === b.pageId && a.opener === b.opener && a.canGoBack === b.canGoBack && a.canGoForward === b.canGoForward && a.hasLive === b.hasLive;

function useBackProjection(tabId: string) {
  const read = useCallback(() => backSelection(readWorkspace("tabs", "live", "groups", "splits", "peeks"), tabId), [tabId]);
  return useNativeWorkspaceProjection(read, backProjectionChanged, equalBackProjection);
}

export function useBackState(tabId: string): { pageId: string; action: BackAction; canGoForward: boolean; engineBack: boolean } {
  const { pageId, opener, canGoBack, canGoForward, hasLive } = useBackProjection(tabId);
  const newTabShown = useNativeTabProjection(pageId, (tab) => !tab?.url && nativeForwardOverlay(pageId) !== null);
  const engineBack = useSyncExternalStore(subscribeEngineBack, () => nativeEngineBackAvailable(pageId));
  const nativeBackToNewTab = useNativeTabProjection(pageId, (_tab, _live, _engine, back) => back);
  const guestBackToNewTab = usePage(pageId, (p) => p.backToNewTab);
  const backToNewTab = nativeBackToNewTab ?? guestBackToNewTab;
  const historyKnown = usePage(pageId, knownHistoryFor(opener));
  return { pageId, canGoForward, engineBack, action: backAction({ newTabShown, canGoBack, engineBack, backToNewTab, historyKnown: hasLive && historyKnown, opener }) };
}

export function useHistoryAvailability(tabId: string) {
  const { pageId, action, canGoForward } = useBackState(tabId);
  const shown = useNativeTabProjection(pageId, (tab) => !tab?.url && nativeForwardOverlay(pageId) !== null);
  return { back: action !== "none", forward: shown || canGoForward };
}

export function goBack(tabId: string): void {
  nativeWorkspaceCommand("back", JSON.stringify({ tabId }), null);
}

export function goForward(tabId: string): void {
  nativeWorkspaceCommand("forward", JSON.stringify({ tabId }), null);
}


export type HistoryItem = {
  key: string;
  title: string;
  url: string;
  offset: number | "newTab";
  fromOffset?: number;
};

export async function historyItems(asked: string, direction: -1 | 1, max = 15): Promise<HistoryItem[]> {
  const tabId = livePageId(asked);
  const backToNewTab = readTabProjection(tabId)?.backToNewTab ?? pageOf(tabId).backToNewTab;
  const list = await pageNavigationEntries(asked);
  const current = list.findIndex((e) => e.current);
  const kept = nativeForwardOverlay(tabId);
  if (kept) {
    if (direction < 0) return [];
    const items: HistoryItem[] = [];
    for (let i = Math.max(current, 0); i < list.length && items.length < max; i++) {
      const e = list[i]!;
      items.push({ key: String(i), title: e.title || e.url, url: e.url, offset: i - current });
    }
    if (!items.length) items.push({ key: "kept", title: kept.title || kept.url, url: kept.url, offset: 0 });
    return items;
  }
  const items: HistoryItem[] = [];
  if (current >= 0) {
    for (let i = current + direction; i >= 0 && i < list.length && items.length < max; i += direction) {
      const e = list[i]!;
      items.push({ key: String(i), title: e.title || e.url, url: e.url, offset: i - current });
    }
  }
  if (direction < 0 && backToNewTab && items.length < max) items.push({ key: "newTab", title: "New Tab", url: "", offset: "newTab", fromOffset: -Math.max(0, current) });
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
  const windowId = readWorkspaceTab(tabId)?.windowId;
  const generation = windowId ? windowNativeLayoutGeneration(windowId) : 0;
  if (generation > 0) {
    publishSettingsTopic("pane.navigationMenu", { windowId, tabId, generation, direction, request: ++nativeMenuRequest });
    return;
  }
  const instance = ++compatibilityMenuRequest;
  const pageId = livePageId(tabId);
  const document = pageCommandReceipt(pageId);
  const tab = readWorkspaceTab(pageId);
  const current = () => instance === compatibilityMenuRequest && livePageId(tabId) === pageId &&
    readWorkspaceTab(tabId)?.windowId === windowId && currentPage();
  function currentPage() {
    const now = readWorkspaceTab(pageId);
    return now?.windowId === tab?.windowId && now?.navigation?.seq === tab?.navigation?.seq && now?.url === tab?.url &&
      pageCommandReceipt(pageId) === document;
  }
  const items = await historyItems(tabId, direction);
  if (!items.length || !current()) return;
  useHistoryMenu.setState({ menu: { tabId, direction, items, instance, pageId, document, current } });
}

export const closeHistoryMenu = () => useHistoryMenu.setState({ menu: null });
