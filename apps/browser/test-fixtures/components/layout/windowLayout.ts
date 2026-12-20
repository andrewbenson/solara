import { nativeSidebarShell } from "../sidebar/sidebarShell";
import { switchOn } from "../../lib/killSwitches";
import { LIGHTS_CENTER, TOP_STRIP_LIGHTS_CENTER } from "./dockMotion";
import type { BrowserState } from "../../store/workspaceTypes";
import { sidebarUsesIconRail } from "../../store/sidebarRail";
export function addressBarInSidebar(s: BrowserState, windowId: string): boolean {
  const w = s.windows[windowId];
  return (
    !!w &&
    s.settings.addressBar === "sidebar" &&
    (!w.sidebarOpen || !sidebarUsesIconRail(w, s.settings, nativeSidebarShell(windowId))) &&
    (w.sidebarOpen || switchOn("sidebarSlide")) &&
    (w.tabLayout ?? s.settings.tabLayout) === "sidebar"
  );
}

export function nativeAddressBarInSidebar(value: WindowLayoutPreferences): boolean {
  return value.addressBar && (value.sidebarOpen || switchOn("sidebarSlide"));
}

export function openingLightsCenter(s: BrowserState, windowId: string): [number, number] | null {
  const w = s.windows[windowId];
  if (!w) return null;
  if ((w.tabLayout ?? s.settings.tabLayout) === "top") return [...TOP_STRIP_LIGHTS_CENTER];
  return [...LIGHTS_CENTER];
}
