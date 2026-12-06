import type { ClosedTab, Tab, TabLive, TabSnapshot } from "./types";

export type NewTabOptions = {
  url?: string;
  background?: boolean;
  adoptId?: string;
  openerId?: string;
  profileId?: string;
  pinned?: boolean;
  snapshot?: Partial<TabSnapshot>;
  index?: number;
  wakeAdoptId?: string;
  newTabCommand?: boolean;
};

let pinHandoff: (tabId: string, commit: () => void) => void = (_, commit) => commit();
export const setPinHandoff = (handoff: typeof pinHandoff) => {
  pinHandoff = handoff;
};

export type TabsSlice = {
  tabs: Record<string, Tab>;
  live: Record<string, TabLive>;
  closedTabs: ClosedTab[];

  newTab(windowId: string, options?: NewTabOptions): string;
  settleNewTab(id: string): void;
  closeTab(id: string, successor?: string): void;
  closeTabs(ids: string[], options?: CloseOptions): void;
  activate(id: string): void;
  handOffPin(id: string): void;
  activateIndex(windowId: string, index: number): void;
  cycle(windowId: string, delta: 1 | -1): void;
  navigate(id: string, input: string, options?: { userInitiated?: boolean }): void;
  updateTab(id: string, patch: Partial<Tab>, live?: Partial<TabLive>): void;
  updateLive(id: string, patch: Partial<TabLive>): void;
  navigated(id: string, page: { url: string; title: string }, live: Partial<TabLive>): void;
  faviconChanged(id: string, favicon: string): void;
  duplicateTab(id: string): string | undefined;
  togglePin(id: string): void;
  moveTab(id: string, toIndex: number): void;
  moveTabBy(id: string, delta: 1 | -1): void;
};

export type CloseOptions = { lastClosesWindow?: boolean; windowClosedByChrome?: boolean; successor?: string };
