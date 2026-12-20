import { onPanePopoversChanged, panePopovers, setPanePopover } from "@solara/settings";
import type { CrashInfo, MediaAccess, NavigationState, SecurityInfo } from "@solara/solaracore";
import { createStore as create } from "zustand/vanilla";
import { shallow as shallowEqual } from "zustand/vanilla/shallow";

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
