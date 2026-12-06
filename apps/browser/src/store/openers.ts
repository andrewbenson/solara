import type { BrowserState } from "./workspaceTypes";

import { inPinnedContainer } from "./model";

import { isPeekTab } from "./peek";
import { splitOf } from "./splits";

export function backClosesToOpener(s: Pick<BrowserState, "tabs" | "groups" | "splits" | "peeks">, tabId: string): string | undefined {
  const tab = s.tabs[tabId];
  const opener = tab?.openerId ? s.tabs[tab.openerId] : undefined;
  if (!tab || !opener || opener.windowId !== tab.windowId || opener.profileId !== tab.profileId) return undefined;
  if (inPinnedContainer(s, tab.id) || isPeekTab(s, tab.id) || splitOf(s, tab.id)) return undefined;
  return opener.id;
}

export type BackSelection = { pageId: string; opener: string | undefined; canGoBack: boolean; canGoForward: boolean; hasLive: boolean };

export function backSelection(s: Pick<BrowserState, "tabs" | "groups" | "splits" | "peeks" | "live">, tabId: string): BackSelection {
  const pageId = s.tabs[tabId]?.pageIn ?? tabId;
  const opener = backClosesToOpener(s, tabId);
  const live = s.live[pageId];
  return { pageId, opener, canGoBack: !!live?.canGoBack, canGoForward: !!s.live[tabId]?.canGoForward, hasLive: !!opener && !!live };
}
