import { menuShown, watchMenus } from "@solara/shell";
import { pointerOnCard, watchPointerOnCard } from "../sidebar/hover";
import { sidebarUi, useSidebarUi } from "../sidebar/state";
import { usePages } from "./pageState";
import { currentWindowPreferences, nativeAddressBarInSidebar, watchWindowPreferences } from "./windowLayout";

export function peekHeld(windowId: string): boolean {
  if (menuShown()) return true;
  const ui = sidebarUi();
  if (ui.renaming?.windowId === windowId || ui.iconPicker?.windowId === windowId) return true;
  if (ui.hover?.windowId === windowId && pointerOnCard()) return true;
  const window = currentWindowPreferences(windowId);
  if (window?.downloadsOpen) return true;
  const tabId = window && nativeAddressBarInSidebar(window) ? window.activeTabId : null;
  return !!tabId && !!usePages.getState().popover[tabId];
}

export function watchPeekHolds(windowId: string, changed: () => void): () => void {
  const stops = [watchMenus(changed), watchPointerOnCard(changed), useSidebarUi.subscribe(changed), watchWindowPreferences(windowId, changed), usePages.subscribe(changed)];
  return () => stops.forEach((stop) => stop());
}

export function followPeekHold(windowId: string, floating: boolean, set: (held: boolean) => void): () => void {
  set(floating && peekHeld(windowId));
  return floating ? watchPeekHolds(windowId, () => set(peekHeld(windowId))) : () => {};
}
