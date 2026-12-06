import { replicaDetached } from "./replicaMode";
import { useNativeTabProjection } from "./workspaceReads";
import { createContext, useContext } from "react";
import { useBrowser } from "./browser";
import { IDLE_LIVE } from "./model";
import type { TabLive } from "./types";

export const WindowContext = createContext<string | null>(null);

export function useWindowId(): string {
  return useContext(WindowContext) ?? "";
}

export const PageProfileContext = createContext<string | null>(null);

export function useTabLive(tabId: string | undefined): TabLive;
export function useTabLive<T>(tabId: string | undefined, select: (live: TabLive) => T): T;
export function useTabLive<T>(tabId: string | undefined, select?: (live: TabLive) => T) {
  if (replicaDetached) return useNativeTabProjection(tabId ?? "", (_tab, live) => select ? select(live ?? IDLE_LIVE) : live ?? IDLE_LIVE,
    (a, b) => Object.is(a, b) || JSON.stringify(a) === JSON.stringify(b));
  return useBrowser((s) => {
    const live = (tabId && s.live[tabId]) || IDLE_LIVE;
    return select ? select(live) : live;
  });
}
