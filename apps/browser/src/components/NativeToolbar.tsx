import { create } from "zustand";
import { NativeToolbarView, onPopupCountsChanged, popupCounts, type ToolbarClick } from "@solara/settings";
import { WindowDragRegion } from "@solara/shell";
import { memo, useCallback, useEffect, useMemo, useRef } from "react";
import { useShallow } from "zustand/react/shallow";
import { findNodeHandle, Image, StyleSheet, View, type NativeSyntheticEvent } from "react-native";
import { layout, useTheme } from "../lib/theme";
import { nativeForwardOverlay } from "@solara/store";
import { useNativeTabProjection } from "../store/workspaceReads";
import { type ToolbarGeometry } from "./layout/geometry";
import { closeHistoryMenu, goBack, goForward, openHistoryMenu, useHistoryMenu } from "./layout/history";
import { usePage, usePages } from "./layout/pageState";
import { toolbarPalette } from "./layout/toolbarColors";
import { setToolbarExtensionsWidth } from "./layout/windowLayout";
import { endUrlEdit, useUrlEdit } from "./site/developerMode";
import { claimFocusTag, urlEditFocus } from "../lib/focusClaims";
import { insecureLevel } from "./Toolbar";
import { UPDATE_PILL_SHORT_TEXT, UPDATE_PILL_TEXT, updatePillTooltip, usePendingUpdate } from "../lib/pendingUpdate";



const LIGHT_STRIPES = require("../../assets/developer-stripes-light.png");
const DARK_STRIPES = require("../../assets/developer-stripes-dark.png");
const usePopupCounts = create<Record<string, number>>(() => popupCounts());
onPopupCountsChanged((counts) => usePopupCounts.setState(counts, true));

type NativeToolbarProps = {
  tabId: string;
  geometry: ToolbarGeometry;
  windowId: string;
  inSplit: boolean;
  focused: boolean;
  bare?: boolean;
  windowToolbar?: boolean;
  sidebar?: { extensionLimit: number; look: { resting: string; stroke: string; hover: string; placeholder: string; prompt: string } };
};

const ToolbarHostView = memo(NativeToolbarView);

export const NativeToolbar = memo(function NativeToolbar(props: NativeToolbarProps) {
  const view = useRef<View>(null);
  const focusHandle = useCallback(() => findNodeHandle(view.current), []);
  const { json, onClick, onAnchors } = useNativeToolbarModel(props, focusHandle);
  const clicked = useCallback((e: NativeSyntheticEvent<ToolbarClick>) => void onClick(e.nativeEvent), [onClick]);
  const anchored = useCallback((e: NativeSyntheticEvent<{ anchors: Record<string, [number, number, number, number]> }>) =>
    onAnchors(e.nativeEvent.anchors), [onAnchors]);

  return (
    <View style={{ height: layout.toolbarHeight }}>
      <WindowDragRegion style={StyleSheet.absoluteFill} />
      <View ref={view} collapsable={false} style={StyleSheet.absoluteFill} pointerEvents="box-none">
        <ToolbarHostView
          style={StyleSheet.absoluteFill}
          input={json}
          onToolbarClick={clicked}
          onToolbarAnchors={anchored}
        />
      </View>
    </View>
  );
});

export function useToolbarPageFacts(tabId: string) {
  const fullscreenTabs = usePages(useShallow((s) => Object.keys(s.pages).filter((id) => s.pages[id]?.fullscreen)));
  const historyHeld = useHistoryMenu((s) => s.menu?.tabId === tabId);
  const insecure = usePage(tabId, insecureLevel);
  const editing = useUrlEdit((u) => u.tabId === tabId);
  const editRequest = useUrlEdit((u) => u.tabId === tabId ? u.request : 0);
  useEffect(() => () => endUrlEdit(tabId), [tabId]);
  const popups = usePopupCounts((counts) => counts[tabId] ?? 0);
  const capture = usePage(tabId, (p) => p.mediaAccess);
  const newTabShown = useNativeTabProjection(tabId, (tab) => !tab?.url && nativeForwardOverlay(tabId) !== null);
  const nativeBackToNewTab = useNativeTabProjection(tabId, (_tab, _live, _engine, back) => back);
  const guestBackToNewTab = usePage(tabId, (p) => p.backToNewTab);
  const backToNewTab = nativeBackToNewTab ?? guestBackToNewTab;
  const hasOpener = useNativeTabProjection(tabId, (tab) => !!tab?.openerId);
  const historyKnown = usePage(tabId, (p) => hasOpener && p.historyKnown);
  const popover = usePages((p) => p.popover[tabId] ?? null);
  return { fullscreenTabs, historyHeld, insecure, editing, editRequest, popups, capture, popover, newTabShown, backToNewTab, historyKnown };
}

export function useToolbarUpdate() {
  const pending = usePendingUpdate();
  return useMemo(() => pending ? { text: UPDATE_PILL_TEXT, short: UPDATE_PILL_SHORT_TEXT, tooltip: updatePillTooltip(pending) } : null, [pending]);
}

export function toolbarStyle(theme: ReturnType<typeof useTheme>) {
  return {
    card: theme.card, palette: toolbarPalette(theme, null), accent: theme.accent, dark: !!theme.dark,
    lightStripes: Image.resolveAssetSource(LIGHT_STRIPES)?.uri ?? null,
    darkStripes: Image.resolveAssetSource(DARK_STRIPES)?.uri ?? null,
  };
}

export async function toolbarFallbackClick(windowId: string, tabId: string, c: ToolbarClick, focusHandle: () => number | null) {
  if (c.tabId !== undefined && c.tabId !== tabId) return;
  if (c.id === "urlEdit") {
    if (c.kind === "focus") return claimFocusTag(windowId, urlEditFocus(tabId), focusHandle);
    endUrlEdit(tabId);
    return;
  }
  if (c.id === "back" || c.id === "forward") {
    const direction = c.id === "back" ? -1 : 1;
    if (c.kind === "menu") {
      const open = useHistoryMenu.getState().menu;
      if (open?.tabId === tabId && open.direction === direction) return closeHistoryMenu();
      return void openHistoryMenu(tabId, direction);
    }
    closeHistoryMenu();
    if (!c.meta && c.kind !== "middle" && !c.shift) return direction < 0 ? goBack(tabId) : goForward(tabId);
    return;
  }
}

export function useNativeToolbarModel({ tabId, geometry, windowId, focused, bare, windowToolbar, sidebar }: NativeToolbarProps, focusHandle: () => number | null) {
  const theme = useTheme();
  const facts = useToolbarPageFacts(tabId);
  const update = useToolbarUpdate();
  const json = JSON.stringify({
    windowId, tabId, geometry, bare: !!bare, windowToolbar: !!windowToolbar,
    ...toolbarStyle(theme), ...facts, sidebar: sidebar?.look, extensionLimit: sidebar?.extensionLimit, hints: {}, update,
  });
  const onClick = useCallback((click: ToolbarClick) => toolbarFallbackClick(windowId, tabId, click, focusHandle), [windowId, tabId, focusHandle]);
  const canWriteAnchors = !sidebar && focused;
  const onAnchors = useCallback(({ toolbarExtensionsWidth }: Record<string, [number, number, number, number]>) => {
    if (toolbarExtensionsWidth && canWriteAnchors) setToolbarExtensionsWidth(windowId, toolbarExtensionsWidth[2]);
  }, [windowId, canWriteAnchors]);

  return { json, onClick, onAnchors };
}
