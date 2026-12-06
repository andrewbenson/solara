import { readWorkspaceTab } from "../../store/workspaceReads";
import { nativeForwardOverlay, watchWorkspaceProjection } from "@solara/store";
import { onPanePopoversChanged, panePopovers, setPanePopover } from "@solara/settings";
import type { CrashInfo, MediaAccess, NavigationState, SecurityInfo } from "@solara/solaracore";
import { create } from "zustand";
import { shallow as shallowEqual } from "zustand/vanilla/shallow";
import { useNativeWindowPreferences } from "./windowLayout";

export type PageState = {
  status: string;
  crashed: CrashInfo | null;
  unresponsive: boolean;
  fullscreen: boolean;
  security: SecurityInfo | null;
  blocked: number;
  themeColorSource: NavigationState["themeColorSource"];
  mediaAccess: MediaAccess | null;
  wasNewTab: boolean;
  backToNewTab: boolean;
  iconPage: string | null;
  historyKnown: boolean;
};

const IDLE_PAGE: PageState = {
  status: "",
  crashed: null,
  unresponsive: false,
  fullscreen: false,
  security: null,
  blocked: 0,
  themeColorSource: null,
  mediaAccess: null,
  wasNewTab: false,
  backToNewTab: false,
  iconPage: null,
  historyKnown: false,
};

type Store = {
  pages: Record<string, PageState>;
  browsers: Record<number, string>;
  popover: Record<string, "siteControls" | "popups" | "zoom" | null>;
};

export const usePages = create<Store>()(() => ({ pages: {}, browsers: {}, popover: panePopovers() }));

function applyPopoverSnapshot(popover: Store["popover"]) {
  usePages.setState((state) => shallowEqual(state.popover, popover) ? state : { popover });
}

onPanePopoversChanged(applyPopoverSnapshot);


export function patchPage(tabId: string, patch: Partial<PageState>) {
  usePages.setState((s) => {
    const current = s.pages[tabId] ?? IDLE_PAGE;
    for (const key in patch) {
      if (!Object.is(current[key as keyof PageState], patch[key as keyof PageState])) {
        return { pages: { ...s.pages, [tabId]: { ...current, ...patch } } };
      }
    }
    return s;
  });
}

export const pageOf = (tabId: string | undefined): PageState => (tabId && usePages.getState().pages[tabId]) || IDLE_PAGE;

export function usePage<T>(tabId: string | undefined, select: (p: PageState) => T): T {
  return usePages((s) => select((tabId && s.pages[tabId]) || IDLE_PAGE));
}

export function setBrowserId(tabId: string, browserId: number) {
  usePages.setState((s) => {
    const browsers = { ...s.browsers };
    for (const [id, tab] of Object.entries(browsers)) if (tab === tabId) delete browsers[Number(id)];
    browsers[browserId] = tabId;
    return { browsers };
  });
}


export const tabForBrowser = (browserId: number): string | undefined => usePages.getState().browsers[browserId];

export function setPopover(tabId: string, popover: Store["popover"][string]) {
  applyPopoverSnapshot(setPanePopover(tabId, popover));
}

export function useFullscreenTab(windowId: string): string | undefined {
  const fullscreen = usePages((s) => {
    let ids = "";
    for (const id in s.pages) if (s.pages[id]!.fullscreen) ids += `${id}\n`;
    return ids;
  });
  const native = useNativeWindowPreferences(windowId, (value) => {
    if (!fullscreen || !value) return undefined;
    const ids = fullscreen.split("\n");
    if (value.peekTabId && ids.includes(value.peekTabId)) return value.peekTabId;
    return value.paneTabIds.find((id) => ids.includes(id));
  });
  return native;
}

function dropPageState(gone: Set<string>) {
  if (!gone.size) return;
  usePages.setState(({ pages, browsers, popover }) => ({
    pages: Object.fromEntries(Object.entries(pages).filter(([id]) => !gone.has(id))),
    browsers: Object.fromEntries(Object.entries(browsers).filter(([, id]) => !gone.has(id))),
    popover: Object.fromEntries(Object.entries(popover).filter(([id]) => !gone.has(id))),
  }));
}

export function watchPageStateLifetime() {
  return watchWorkspaceProjection(({ tabs, removed, reset }) => {
    const { pages, browsers, popover } = usePages.getState();
    dropPageState(new Set(reset ? [...Object.keys(pages), ...Object.values(browsers), ...Object.keys(popover)] : removed));
    if (reset) return;
    for (const tabId of tabs) {
      if (!pages[tabId]?.status) continue;
      const tab = readWorkspaceTab(tabId);
      if (tab && !tab.url && nativeForwardOverlay(tabId)) patchPage(tabId, { status: "" });
    }
  });
}

export function browserIdOf(tabId: string | undefined): number {
  if (!tabId) return 0;
  for (const [browserId, tab] of Object.entries(usePages.getState().browsers)) if (tab === tabId) return Number(browserId);
  return 0;
}
