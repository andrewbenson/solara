import { createContext, useContext } from "react";
import { useBrowser } from "./browser";
import { activeTabId, IDLE_LIVE } from "./model";
import type { Tab, TabLive } from "./types";

export const WindowContext = createContext<string | null>(null);

export function useWindowId(): string {
  return useContext(WindowContext) ?? useBrowser.getState().ui.focusedWindowId ?? "";
}

export const PageProfileContext = createContext<string | null>(null);

export const useIsActiveTab = (tabId: string) =>
  useBrowser((s) => {
    const tab = s.tabs[tabId];
    return !!tab && activeTabId(s, tab.windowId, tab.profileId) === tabId;
  });

export const useTab = (tabId: string | undefined): Tab | undefined => useBrowser((s) => (tabId ? s.tabs[tabId] : undefined));

export function useTabLive(tabId: string | undefined): TabLive;
export function useTabLive<T>(tabId: string | undefined, select: (live: TabLive) => T): T;
export function useTabLive<T>(tabId: string | undefined, select?: (live: TabLive) => T) {
  return useBrowser((s) => {
    const live = (tabId && s.live[tabId]) || IDLE_LIVE;
    return select ? select(live) : live;
  });
}
