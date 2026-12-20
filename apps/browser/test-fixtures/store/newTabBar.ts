import type { BrowserState } from "./workspaceTypes";

import { splitOf } from "./splits";
import type { Tab } from "./types";

export const newTabOpensBar = (s: Pick<BrowserState, "settings">) => s.settings.newTabOpens === "commandBar";

export function isUnopenedEmptyTab(s: Pick<BrowserState, "splits">, tab: Tab | undefined): tab is Tab {
  return !!tab && !tab.pinned && !tab.url && !tab.navigation && !tab.adoptId && !splitOf(s as BrowserState, tab.id);
}

export const hiddenEmptyCard = (s: BrowserState, tab: Tab) => tab.newTabPlaceholder === true || (!tab.pinned && newTabOpensBar(s) && isUnopenedEmptyTab(s, tab));
