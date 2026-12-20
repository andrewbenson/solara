import { appUrlOrigin, displayHost } from "@solara/core";
import { nativeEngineProfile } from "@solara/store";
import type { BrowserState } from "./workspaceTypes";
import { DEFAULT_PROFILE_ID } from "./settings";
import type { BrowserWindow, Profile, Tab, TabLive } from "./types";

export const isIncognitoProfile = (profileId: string) => profileId.startsWith("incognito:");
export const incognitoOriginal = (profileId: string) => {
  const at = profileId.indexOf("@");
  return at < 0 ? DEFAULT_PROFILE_ID : profileId.slice(at + 1);
};

export const engineProfile = (profileId: string): string => {
  const native = nativeEngineProfile(profileId);
  if (native !== null) return native;
  if (isIncognitoProfile(profileId)) {
    const at = profileId.indexOf("@");
    return `${at < 0 ? profileId : profileId.slice(0, at)}@${engineProfile(incognitoOriginal(profileId))}`;
  }
  return profileId === DEFAULT_PROFILE_ID ? "" : profileId;
};

export const IDLE_LIVE: TabLive = {
  discarded: false,
  isLoading: false,
  canGoBack: false,
  canGoForward: false,
  playingAudio: false,
  themeColor: null,
};

export const isPinnedRow = (t: Pick<Tab, "pinned" | "pinnedAsRow"> | undefined): boolean => !!t?.pinned && !!t.pinnedAsRow;

export type PinSection = "tile" | "row" | "none";
export const pinSection = (t: Pick<Tab, "pinned" | "pinnedAsRow"> | undefined): PinSection => (!t?.pinned ? "none" : t.pinnedAsRow ? "row" : "tile");

export function inPinnedContainer(s: Pick<BrowserState, "tabs" | "groups">, id: string): boolean {
  const tab = s.tabs[id];
  if (!tab) return false;
  if (tab.pinned) return true;
  for (const g of Object.values(s.groups)) if (g.pinned && g.tabIds.includes(id)) return true;
  return false;
}

export function viewTabIds(s: BrowserState, windowId: string, profileId?: string): string[] {
  const w = s.windows[windowId];
  if (!w) return [];
  const profile = profileId ?? w.profileId;
  return w.tabIds.filter((id) => s.tabs[id]?.profileId === profile);
}

export function activeTabId(s: Pick<BrowserState, "windows" | "tabs">, windowId: string, profileId?: string): string | undefined {
  const w = s.windows[windowId];
  if (!w) return undefined;
  const id = w.activeTabIds[profileId ?? w.profileId];
  return id && s.tabs[id]?.windowId === windowId ? id : undefined;
}

export function bookmarkProfileId(s: Pick<BrowserState, "profiles" | "settings">, window: BrowserWindow | undefined): string {
  const id = window?.incognito ? window.originalProfileId : window?.profileId;
  return id && s.profiles[id] ? id : s.settings.defaultProfileId;
}

export function resolveWindowId(s: Pick<BrowserState, "windows" | "windowOrder" | "ui">, id?: string | null): string | undefined {
  if (id && s.windows[id]) return id;
  const main = (w: string) => !!s.windows[w] && s.windows[w]!.kind !== "small";
  return s.ui.focusOrder.find(main) ?? s.windowOrder.find(main);
}

export function tabLayoutOf(s: Pick<BrowserState, "windows" | "windowOrder" | "ui" | "settings">, windowId?: string | null): "sidebar" | "top" {
  const id = resolveWindowId(s, windowId);
  return (id && s.windows[id]!.tabLayout) || s.settings.tabLayout;
}

export function tabLabel(t: Pick<Tab, "url" | "title" | "customTitle">): string {
  if (t.customTitle) return t.customTitle;
  if (!t.url) return "New Tab";
  const app = appUrlOrigin(t.url);
  if (app) return app;
  try {
    const u = new URL(t.url);
    if (u.protocol === "file:") return t.title || decodeURIComponent(u.pathname.split("/").pop() ?? "");
    return displayHost(u.hostname).replace(/^www\./, "") || t.title || t.url;
  } catch {
    return t.title || t.url;
  }
}

export function findLast<T>(list: readonly T[], test: (item: T) => boolean): T | undefined {
  for (let i = list.length - 1; i >= 0; i--) if (test(list[i]!)) return list[i];
  return undefined;
}
