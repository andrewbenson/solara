import { readWorkspace } from "./workspaceReads";
import { requireOptionalNativeModule } from "expo-modules-core";
import { encodeCommand } from "@solara/store";
import { windowNativeLayout } from "@solara/settings";
import { nativeOwnsWorkspace, nativeWrite } from "./nativeStore";
import { type Settings } from "./settings";
import type { BrowserWindow } from "./types";

export const SIDEBAR_RAIL_WIDTH = 84;
export const SIDEBAR_DEFAULT_WIDTH = 190;
export const SIDE_PANEL_DEFAULT_WIDTH = 360;

export const nativeSidebarRailSupported = requireOptionalNativeModule<{ sidebarRail?: boolean }>("SolaraApp")?.sidebarRail === true;

type SidebarWindow = Pick<BrowserWindow, "sidebarWidth" | "sidebarIconsOnly" | "sidePanelWidth" | "kind"> | undefined;
export type WindowSidebarPatch = Pick<BrowserWindow, "sidebarWidth" | "sidebarIconsOnly" | "sidePanelWidth">;

export function sidebarIconsOnlyOf(window: SidebarWindow, settings: Pick<Settings, "sidebarIconsOnly">): boolean {
  return window?.sidebarIconsOnly ?? settings.sidebarIconsOnly ?? false;
}

export function sidebarUsesIconRail(window: SidebarWindow, settings: Pick<Settings, "sidebarWidth" | "sidebarIconsOnly">, nativeShell: boolean, supported = nativeSidebarRailSupported): boolean {
  return window?.kind !== "small" && supported && nativeShell && (sidebarIconsOnlyOf(window, settings) || (window?.sidebarWidth ?? settings.sidebarWidth ?? SIDEBAR_DEFAULT_WIDTH) <= 42.5);
}

export function sidebarWidthOf(window: SidebarWindow, settings: Pick<Settings, "sidebarWidth" | "sidebarIconsOnly">, nativeShell: boolean, supported = nativeSidebarRailSupported): number {
  return sidebarIconsOnlyOf(window, settings) && supported && nativeShell ? SIDEBAR_RAIL_WIDTH : (window?.sidebarWidth ?? settings.sidebarWidth ?? SIDEBAR_DEFAULT_WIDTH);
}

export function sidePanelWidthOf(window: SidebarWindow, settings: Pick<Settings, "extensionSidePanelWidth">): number {
  return window?.sidePanelWidth ?? settings.extensionSidePanelWidth ?? SIDE_PANEL_DEFAULT_WIDTH;
}

export function setWindowSidebar(windowId: string, patch: WindowSidebarPatch) {
  return nativeWrite(encodeCommand("setWindowSidebar", [windowId, patch]));
}

export function setSidebarIconsOnly(windowId: string, on: boolean) {
  return setWindowSidebar(windowId, { sidebarIconsOnly: on });
}

export function toggleSidebarIconsOnly(windowId: string) {
  const s = readWorkspace("windows", "settings");
  return setSidebarIconsOnly(windowId, !sidebarIconsOnlyOf(s.windows[windowId], s.settings));
}

export function commitSidebarWidth(windowId: string, width: number, nativeShell = true) {
  return setWindowSidebar(windowId, { sidebarWidth: width, ...(nativeShell ? { sidebarIconsOnly: false } : {}) });
}

export function sidebarPositionSupported(windowId?: string): boolean {
  const app = requireOptionalNativeModule<{ apiVersion?: number; sidebarPosition?: boolean }>("SolaraApp");
  return app?.apiVersion === 159 && app.sidebarPosition === true && nativeOwnsWorkspace() && (windowId === undefined || windowNativeLayout(windowId));
}

export function sidebarPositionOf(window: Pick<BrowserWindow, "sidebarPosition"> | undefined, settings: Pick<Settings, "sidebarPosition" | "fileOwn">): "left" | "right" {
  const value = settings.fileOwn?.covered.includes("sidebarPosition") ? settings.sidebarPosition : window?.sidebarPosition ?? settings.sidebarPosition;
  return value === "right" ? "right" : "left";
}

export function setSidebarPosition(windowId: string | null, position: "left" | "right") {
  if (position !== "left" && position !== "right") throw new Error("invalid sidebar position");
  if (!sidebarPositionSupported(windowId ?? undefined)) return;
  return nativeWrite(encodeCommand("setSidebarPosition", [windowId, position]));
}
