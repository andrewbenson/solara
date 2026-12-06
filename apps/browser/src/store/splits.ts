import type { BrowserState } from "./workspaceTypes";

import { isPinnedRow } from "./model";

import type { SplitView } from "./types";

export type SplitsSlice = {
  splits: Record<string, SplitView>;

  createSplit(tabIds: string[], orientation?: SplitView["orientation"]): string;
  openSplitPane(windowId: string, options?: OpenPaneOptions): OpenPaneResult;
  replaceSplitPane(paneTabId: string, tabId: string): void;
  removeTabFromSplit(tabId: string): void;
  separateSplit(splitId: string): void;
  updateSplit(id: string, patch: { sizes?: number[]; stackSizes?: [number, number] }): void;
  flipSplit(splitId: string): void;
  toggleSplitOrientation(splitId: string): void;
  movePane(tabId: string, delta: 1 | -1): void;
  focusPane(windowId: string, delta: 1 | -1): void;
  toggleTabLayout(windowId: string): void;
};

export type SplitSide = "left" | "right" | "top" | "bottom";
export type OpenPaneOptions = {
  tabId?: string;
  url?: string;
  anchorTabId?: string;
  side?: SplitSide;
  background?: boolean;
  adoptId?: string;
  inPlaceOf?: string;
};
export type OpenPaneResult = { ok: true; tabId: string; splitId: string } | { ok: false; reason: "max" | "invalid" };

type SplitSlot = string[];

export function slotsOf(split: Pick<SplitView, "tabIds" | "stack">): SplitSlot[] {
  const slots: SplitSlot[] = [];
  for (let i = 0; i < split.tabIds.length; i++) {
    if (split.stack?.index === i) slots.push([split.tabIds[i]!, split.tabIds[++i]!]);
    else slots.push([split.tabIds[i]!]);
  }
  return slots;
}

export function splitOf(s: Pick<BrowserState, "splits">, tabId: string | undefined): SplitView | undefined {
  if (!tabId) return undefined;
  for (const v of Object.values(s.splits)) if (v.tabIds.includes(tabId)) return v;
  return undefined;
}

export function splitRowPanes(s: Pick<BrowserState, "tabs">, split: SplitView | undefined): string[] {
  if (!split) return [];
  const unpinned = split.tabIds.filter((id) => s.tabs[id] && !s.tabs[id]!.pinned);
  if (unpinned.length >= 2) return unpinned;
  const rows = split.tabIds.filter((id) => isPinnedRow(s.tabs[id]));
  return rows.length >= 2 ? rows : [];
}
