import type { BrowserState } from "./workspaceTypes";

export type PeekPoint = { x: number; y: number };
export type Peek = { tabId: string; sourceId: string; sourcePage: string; from: PeekPoint | null };

export type PeekSlice = {
  peeks: Record<string, Peek>;

  openPeek(sourceTabId: string, url: string, from?: PeekPoint | null): string;
  closePeek(windowId: string): void;
  peekToTab(windowId: string, options?: { activate?: boolean }): string | undefined;
};

type PeekState = Pick<BrowserState, "peeks" | "tabs">;

export const peekTabId = (s: Pick<BrowserState, "peeks">, windowId: string): string | undefined => s.peeks[windowId]?.tabId;

export function isPeekTab(s: PeekState, id: string | undefined): boolean {
  const tab = id ? s.tabs[id] : undefined;
  return !!tab && s.peeks[tab.windowId]?.tabId === id;
}
