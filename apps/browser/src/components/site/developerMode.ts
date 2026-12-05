import { developerModeOf, isDeveloperMode, NO_DEVELOPER_MODE, developerHostOf, type DeveloperModeState } from "../../lib/developerMode";
import { create } from "zustand";
import { useBrowser } from "../../store/browser";
import { useTabLive } from "../../store/hooks";
import { incognitoOriginal, isIncognitoProfile } from "../../store/model";
import type { Settings } from "../../store/settings";

const ownerOf = (profileId: string) => (isIncognitoProfile(profileId) ? incognitoOriginal(profileId) : profileId);

const sanitized = new WeakMap<object, DeveloperModeState>();

export function developerModeFor(settings: Pick<Settings, "developerMode">, profileId: string): DeveloperModeState {
  const raw: unknown = settings.developerMode?.[ownerOf(profileId)];
  if (!raw || typeof raw !== "object") return NO_DEVELOPER_MODE;
  let state = sanitized.get(raw);
  if (!state) sanitized.set(raw, (state = developerModeOf(raw)));
  return state;
}

const tabOf = (tabId: string | undefined) => (tabId ? useBrowser.getState().tabs[tabId] : undefined);

export function tabInDeveloperMode(tabId: string | undefined): boolean {
  const tab = tabOf(tabId);
  return !!tab && isDeveloperMode(tab.url, developerModeFor(useBrowser.getState().settings, tab.profileId));
}

export function canToggleDeveloperModeFor(tabId: string | undefined): boolean {
  const tab = tabOf(tabId);
  return !!tab && !isIncognitoProfile(tab.profileId) && !!developerHostOf(tab.url);
}

export function useTabDeveloperMode(tabId: string | undefined): boolean {
  return useBrowser((s) => {
    const tab = tabId ? s.tabs[tabId] : undefined;
    return !!tab && isDeveloperMode(tab.url, developerModeFor(s.settings, tab.profileId));
  });
}

export const useUrlEdit = create<{ tabId: string | null; request: number }>(() => ({ tabId: null, request: 0 }));

export function endUrlEdit(tabId: string) {
  if (useUrlEdit.getState().tabId === tabId) useUrlEdit.setState({ tabId: null });
}

export function useToolbarSiteColor(tabId: string | undefined): string | null {
  const extend = useBrowser((s) => s.settings.extendWebsiteColor);
  const hasUrl = useBrowser((s) => !!(tabId && s.tabs[tabId]?.url));
  const themeColor = useTabLive(tabId, (l) => l.themeColor);
  const developer = useTabDeveloperMode(tabId);
  return extend && hasUrl && !developer ? (themeColor ?? null) : null;
}
