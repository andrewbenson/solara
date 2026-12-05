import { useEffect, useRef, type RefObject } from "react";
import { NativeSidebarAddressBarView, setSidebarAddressBar } from "@solara/settings";
import { StyleSheet } from "react-native";
import { layout, useTheme } from "../../lib/theme";
import { useWindowId } from "../../store/hooks";
import { currentWindowPreferences, setUrlAnchor, useAddressBarInSidebar, useNativeWindowPreferences } from "../layout/windowLayout";
import { useNativeToolbarModel } from "../NativeToolbar";
import { closeHistoryMenu, openHistoryMenu, useHistoryMenu } from "../layout/history";
import { addNativeSettingsHandlers } from "../settings/nativeSettings";

const HOST_ROOM = 84;

type AddressBarHandlers = { onAnchors: (anchors: Record<string, [number, number, number, number]>) => void };

const addressBarHandlers = new Map<string, RefObject<AddressBarHandlers>>();

addNativeSettingsHandlers({
  "sidebar.historyMenu": (windowId: string, tabId: string, side: "back" | "forward") => {
    if (!addressBarHandlers.has(windowId) || currentWindowPreferences(windowId)?.activeTabId !== tabId) return;
    const direction = side === "back" ? -1 : 1;
    const open = useHistoryMenu.getState().menu;
    if (open?.tabId === tabId && open.direction === direction) closeHistoryMenu();
    else void openHistoryMenu(tabId, direction);
  },
  "sidebar.addressAnchors": (windowId: string, anchors: Record<string, [number, number, number, number]>) => {
    addressBarHandlers.get(windowId)?.current?.onAnchors(anchors);
  },
});

const noFocusHandle = () => null;
const SIDEBAR_GEOMETRY = { sidebarButton: null, back: 0, forward: 0, reload: 0, urlLeft: 0 };

export function SidebarHeaderTools({ width }: { width: number }) {
  const windowId = usePublishedSidebarAddressBar(width);
  return <NativeSidebarAddressBarView windowId={windowId} style={StyleSheet.absoluteFill} />;
}

export function SidebarAddressBarState({ width }: { width: number }) {
  usePublishedSidebarAddressBar(width);
  return null;
}

function usePublishedSidebarAddressBar(width: number): string {
  const windowId = useWindowId();
  const selected = useNativeWindowPreferences(windowId, (value) => value?.activeTabId);
  const tabId = selected ?? "";
  const inSidebar = useAddressBarInSidebar();
  const theme = useTheme();
  const extensionLimit = Math.max(1, Math.floor((width - 2 * layout.sidebarInset - 10 - 3 - HOST_ROOM + 2) / 30));
  const look = { resting: theme.pinnedResting, stroke: theme.pinnedRestingStroke, hover: theme.tabHover, placeholder: theme.placeholder, prompt: "Search or enter address" };
  const model = useNativeToolbarModel({ tabId, geometry: SIDEBAR_GEOMETRY, windowId, inSplit: false, focused: true, sidebar: { extensionLimit, look } }, noFocusHandle);
  const handlers = useRef<AddressBarHandlers>({ onAnchors: () => undefined });
  handlers.current = {
    onAnchors: ({ field }) => {
      if (field && field[2] && inSidebar) setUrlAnchor(windowId, { left: field[0], top: field[1], width: field[2], sidebar: { height: field[3] } });
    },
  };
  useEffect(() => {
    addressBarHandlers.set(windowId, handlers);
    return () => {
      if (addressBarHandlers.get(windowId) === handlers) addressBarHandlers.delete(windowId);
    };
  }, [windowId]);
  useEffect(() => setSidebarAddressBar(windowId, model.json), [windowId, model.json]);
  useEffect(() => () => setSidebarAddressBar(windowId, null), [windowId]);
  return windowId;
}
