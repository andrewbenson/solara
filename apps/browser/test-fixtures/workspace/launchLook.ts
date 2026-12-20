import { explicitWorkspaceFixture } from "../../test-fixtures/test-native/workspaceFixture";
import { readDocument } from "@solara/shell";
import { useBrowser, type BrowserState } from "./legacyWorkspace";

import { pageKey } from "../../test-fixtures/lib/favicons";

const DOCUMENT = "launch-look.json";
const VERSION = 2;
const COLOR_LENGTH_LIMIT = 64;
const RESTORED_THEME_GRACE_MS = 1500;

type RestoredTheme = { tab: string; page: string; color: string };
type LaunchLook = { version: typeof VERSION; themes: RestoredTheme[]; favicons: object };

const restored = new Map<string, { page: string; color: string }>();
const settling = new Map<string, ReturnType<typeof setTimeout>>();

function readLaunchLook(): LaunchLook | null {
  try {
    const json = readDocument(DOCUMENT);
    const look = json ? (JSON.parse(json) as Partial<LaunchLook>) : null;
    if (look?.version !== VERSION || !Array.isArray(look.themes) || !look.favicons || typeof look.favicons !== "object") return null;
    return look as LaunchLook;
  } catch (error) {
    console.warn(`Couldn't read ${DOCUMENT}`, error);
    return null;
  }
}

const isRestoredTheme = (t: unknown): t is RestoredTheme => {
  const r = t as RestoredTheme | null;
  return !!r && typeof r.tab === "string" && typeof r.page === "string" && typeof r.color === "string" && r.color.length <= COLOR_LENGTH_LIMIT;
};

export function restoreLaunchLook() {
  const look = readLaunchLook();
  if (!look) return;
  if (explicitWorkspaceFixture()) return;
  const s = useBrowser.getState();
  const live: BrowserState["live"] = {};
  for (const theme of look.themes.filter(isRestoredTheme)) {
    const tab = s.tabs[theme.tab];
    const now = s.live[theme.tab];
    if (!tab || !now || now.themeColor || pageKey(tab.url) !== theme.page) continue;
    restored.set(theme.tab, { page: theme.page, color: theme.color });
    live[theme.tab] = { ...now, themeColor: theme.color };
  }
  if (Object.keys(live).length) useBrowser.setState((now) => ({ live: { ...now.live, ...live } }));
}

const onBlank = (url: string) => !url || url === "about:blank";

function releaseRestoredTheme(tabId: string) {
  restored.delete(tabId);
  clearTimeout(settling.get(tabId));
  settling.delete(tabId);
}

function settleRestoredTheme(tabId: string) {
  if (settling.has(tabId)) return;
  settling.set(
    tabId,
    setTimeout(() => {
      settling.delete(tabId);
      if (!restored.delete(tabId)) return;
      if (!explicitWorkspaceFixture()) useBrowser.getState().updateLive(tabId, { themeColor: null });
    }, RESTORED_THEME_GRACE_MS),
  );
}

export function restoredThemeColor(tabId: string, url: string, reported: string | null | undefined, isLoading: boolean): string | null {
  if (explicitWorkspaceFixture()) return reported ?? null;
  const held = restored.get(tabId);
  if (!held) return reported ?? null;
  if (reported || (!onBlank(url) && pageKey(url) !== held.page)) {
    releaseRestoredTheme(tabId);
    return reported ?? null;
  }
  if (!isLoading && !onBlank(url)) settleRestoredTheme(tabId);
  return held.color;
}
