import { setWindowSidebar, type WindowSidebarPatch } from "./sidebarRail";

import type { BrowserWindow, ClosedWindow, Frame, ParkedPins } from "./types";

export type CreateWindowOptions = {
  newTabCommand?: boolean;
  profileId?: string;
  incognito?: boolean;
  url?: string;
  adoptId?: string;
  tabIds?: string[];
  frame?: Frame | null;
  small?: boolean;
  linkPointer?: [number, number];
  background?: boolean;
  chromeWindow?: string;
};

export type WindowsSlice = {
  windows: Record<string, BrowserWindow>;
  windowOrder: string[];
  closedWindows: ClosedWindow[];
  setWindowSidebar(windowId: string, patch: WindowSidebarPatch): void;
  parkedPins: Record<string, ParkedPins>;

  createWindow(options?: CreateWindowOptions): string;
  closeWindow(id: string): void;
  forgetClosedWindow(id: string): void;
  setWindowKeptOnClose(id: string, on: boolean): void;
  setWindowFrame(id: string, frame: Frame): void;
  setWindowFullScreen(id: string, on: boolean): void;
  toggleSidebar(windowId: string): void;
  switchProfile(windowId: string, profileId: string): void;
  moveTabsToWindow(tabIds: string[], windowId: string | null): string | undefined;
  moveTabToProfile(tabId: string, profileId: string): void;
  mergeAllWindows(windowId: string): void;
  reopenClosed(windowId?: string | null): void;
  reopenClosedTab(windowId?: string | null): void;
  reopenClosedWindow(): void;
  restoreClosed(entryId: string, windowId?: string | null): void;
};
