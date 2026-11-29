import { dropNativeMeasuredWidth, setNativeMeasuredWidths } from "./measuredWidths";
import { WindowLayoutAnchorFeed, windowLayoutPreferences, type WindowLayoutAnchors, type WindowLayoutPreferences, type WindowPageMounts } from "@solara/settings";
import { nativeSidebarShell } from "../sidebar/sidebarShell";
import { useState, useSyncExternalStore } from "react";
import { useShallow } from "zustand/react/shallow";
import { create } from "zustand";
import { switchOn } from "../../lib/killSwitches";
import { LIGHTS_CENTER, TOP_STRIP_LIGHTS_CENTER } from "./dockMotion";
import { layout } from "../../lib/theme";
import { batchStoreUpdates, useBrowser, type BrowserState } from "../../store/browser";
import { useWindowId } from "../../store/hooks";
import { activeTabId } from "../../store/model";
import { shallowEqual } from "../../store/tabWatch";
import { nativeOwnsWorkspace, nativeStoreRev } from "../../store/nativeStore";
import { sidebarUsesIconRail, sidebarWidthOf } from "../../store/sidebarRail";

type PreferenceReceipt = WindowLayoutPreferences | { generation: number; ended: true };
const useNativePreferences = create<Record<string, PreferenceReceipt>>()(() => ({}));

export function applyWindowLayoutPreferences(windowId: string, json: string) {
  acceptWindowLayoutPreferences(windowId, JSON.parse(json) as WindowLayoutPreferences);
}

export function adoptSelectedWindowPreferences(state: BrowserState, previous: BrowserState) {
  if (!nativeOwnsWorkspace() || state.windows === previous.windows) return;
  const revision = nativeStoreRev();
  for (const [windowId, window] of Object.entries(state.windows)) {
    const before = previous.windows[windowId];
    if (!before || before === window) continue;
    const selected = activeTabId(state, windowId) ?? null;
    if (selected === (activeTabId(previous, windowId) ?? null)) continue;
    const value = windowLayoutPreferences(windowId);
    if (value?.revision === revision && value.activeTabId === selected) acceptWindowLayoutPreferences(windowId, value);
  }
}

function acceptWindowLayoutPreferences(windowId: string, next: WindowLayoutPreferences) {
  const previous = useNativePreferences.getState()[windowId];
  if (!previous || next.generation > previous.generation || next.generation === previous.generation && !("ended" in previous) && next.revision > previous.revision) {
    if (previous && !("ended" in previous) && previous.generation === next.generation) {
      if (sameTabIds(previous.paneTabIds, next.paneTabIds)) next.paneTabIds = previous.paneTabIds;
      if (previous.split && next.split && JSON.stringify(previous.split) === JSON.stringify(next.split)) next.split = previous.split;
      if (samePageMounts(previous.pageMounts, next.pageMounts)) next.pageMounts = previous.pageMounts;
    }
    batchStoreUpdates(() => useNativePreferences.setState({ [windowId]: next }));
  }
}

function sameTabIds(before: string[], after: string[]) {
  return before.length === after.length && before.every((id, index) => id === after[index]);
}

function samePageMounts(before: WindowPageMounts | null, after: WindowPageMounts | null) {
  return before === after || !!before && !!after && before.small === after.small && before.showSidebarButton === after.showSidebarButton
    && sameTabIds(before.warmTabIds, after.warmTabIds)
    && JSON.stringify(before.warmSplits) === JSON.stringify(after.warmSplits)
    && sameTabIds(before.orderedTabIds, after.orderedTabIds)
    && before.orderedTabIds.every((id) => {
      const a = before.entries[id], b = after.entries[id];
      return a === b || !!a && !!b && shallowEqual(a, b);
    });
}

export function endWindowLayoutPreferences(windowId: string, generation: number) {
  const previous = useNativePreferences.getState()[windowId];
  if (!previous || previous.generation <= generation) {
    batchStoreUpdates(() => useNativePreferences.setState({ [windowId]: { generation, ended: true } }));
  }
}

const noWindowPreferenceSubscription = () => () => {};

export function useWindowLayoutPreferences() {
  const windowId = useWindowId();
  const native = useNativeWindowPreferences(windowId, (value) => value && ({
    topTabs: value.topTabs,
    sidebarOpen: value.sidebarOpen,
    sidebarWidth: value.sidebarWidth,
    savedSidebarWidth: value.savedSidebarWidth,
    addressBar: nativeAddressBarInSidebar(value),
  }));
  const fallback = useWindowReplicaFallback((s) => ({
    topTabs: (s.windows[windowId]?.tabLayout ?? s.settings.tabLayout) === "top",
    sidebarOpen: s.windows[windowId]?.sidebarOpen ?? true,
    sidebarWidth: sidebarWidthOf(s.windows[windowId], s.settings, nativeSidebarShell(windowId)),
    savedSidebarWidth: sidebarWidthOf(s.windows[windowId], s.settings, false),
    addressBar: addressBarInSidebar(s, windowId),
  }));
  return native ?? fallback ?? { topTabs: false, sidebarOpen: true, sidebarWidth: layout.sidebarWidth, savedSidebarWidth: layout.sidebarWidth, addressBar: false };
}

export function useWindowReplicaFallback<T>(select: (state: BrowserState) => T): T | null {
  const readsReplica = !nativeOwnsWorkspace();
  const selectFallback = useShallow(select);
  return useSyncExternalStore(
    readsReplica ? useBrowser.subscribe : noWindowPreferenceSubscription,
    () => readsReplica ? selectFallback(useBrowser.getState()) : null,
  );
}

export function useNativeWindowPreferences<T>(windowId: string, select: (value: WindowLayoutPreferences | null) => T): T {
  const [initial] = useState(() => windowLayoutPreferences(windowId));
  return useNativePreferences(useShallow((state) => {
    const latest = state[windowId];
    if (!latest || initial && initial.generation > latest.generation) return select(initial);
    if ("ended" in latest) return select(null);
    return select(initial && initial.generation === latest.generation && initial.revision > latest.revision ? initial : latest);
  }));
}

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

export function useAddressBarInSidebar(): boolean {
  const windowId = useWindowId();
  const native = useNativeWindowPreferences(windowId, (value) => value ? nativeAddressBarInSidebar(value) : undefined);
  const fallback = useWindowReplicaFallback((s) => addressBarInSidebar(s, windowId));
  return native ?? fallback ?? false;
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

export const SIDEBAR_FIELD = { top: 46, height: layout.rowHeight, radius: 10 } as const;
export const SIDEBAR_FOOTER_DOWNLOADS = { bottom: 3 + (41 - 3 - 34) / 2, size: 34 } as const;
export function listTopGap(addressBar: boolean): number {
  return addressBar ? 6 : layout.pinnedTop - layout.sidebarHeader;
}

export const SIDEBAR_HEADER_WITH_FIELD = SIDEBAR_FIELD.top + SIDEBAR_FIELD.height;

type UrlAnchor = { left: number; top: number; width: number; sidebar?: { height: number } };

export const useUrlAnchors = create<Record<string, UrlAnchor>>()(() => ({}));

export function setUrlAnchor(windowId: string, anchor: UrlAnchor) {
  if (nativeWindowAnchorFeed.active(windowId)) return;
  writeUrlAnchor(windowId, anchor);
}

function writeUrlAnchor(windowId: string, anchor: UrlAnchor) {
  const current = useUrlAnchors.getState()[windowId];
  if (current && current.left === anchor.left && current.top === anchor.top && current.width === anchor.width && current.sidebar?.height === anchor.sidebar?.height) return;
  useUrlAnchors.setState({ [windowId]: anchor });
}

type CardAnchor = { left: number; top: number; width: number; height: number };

export const useNativeWindowBounds = create<Record<string, readonly [number, number, number, number]>>()(() => ({}));

export const useCardAnchors = create<Record<string, CardAnchor>>()(() => ({}));

export const nativeWindowAnchorFeed = new WindowLayoutAnchorFeed();
export const useNativePopoverAnchors = create<Record<string, Record<string, readonly [number, number, number, number]>>>()(() => ({}));

export function setCardAnchor(windowId: string, anchor: CardAnchor) {
  if (nativeWindowAnchorFeed.active(windowId)) return;
  writeCardAnchor(windowId, anchor);
}

function writeCardAnchor(windowId: string, anchor: CardAnchor) {
  const current = useCardAnchors.getState()[windowId];
  if (current && current.left === anchor.left && current.top === anchor.top && current.width === anchor.width && current.height === anchor.height) return;
  useCardAnchors.setState({ [windowId]: anchor });
}

export const useToolbarExtensionsWidths = create<Record<string, number>>()(() => ({}));

export function setToolbarExtensionsWidth(windowId: string, width: number) {
  if (useToolbarExtensionsWidths.getState()[windowId] === width) return;
  useToolbarExtensionsWidths.setState({ [windowId]: width });
}

export function applyNativeWindowAnchors(batch: WindowLayoutAnchors) {
  const popovers = Object.fromEntries(Object.entries(batch.anchors).filter(([name]) => name.startsWith("peekPopover:")).map(([name, rect]) => [name.slice("peekPopover:".length), rect]));
  const old = useNativePopoverAnchors.getState()[batch.windowId];
  if (JSON.stringify(old) !== JSON.stringify(popovers)) useNativePopoverAnchors.setState({ [batch.windowId]: popovers });
  setNativeMeasuredWidths({ [`profile-name|${batch.profileTitle}`]: batch.profileNameWidth, [`window-strip|${batch.windowId}`]: batch.stripAvailableWidth });
  const bounds = batch.anchors.window;
  if (bounds && JSON.stringify(useNativeWindowBounds.getState()[batch.windowId]) !== JSON.stringify(bounds)) useNativeWindowBounds.setState({ [batch.windowId]: bounds });
  const content = batch.anchors.content;
  if (content) writeCardAnchor(batch.windowId, { left: content[0], top: content[1], width: content[2], height: content[3] });
  const url = batch.anchors.url;
  if (url) writeUrlAnchor(batch.windowId, { left: url[0], top: url[1], width: url[2], ...(batch.sidebar ? { sidebar: { height: url[3] } } : {}) });
  else dropUrlAnchor(batch.windowId);
}

function dropUrlAnchor(windowId: string) {
  useUrlAnchors.setState((state) => {
    const next = { ...state };
    delete next[windowId];
    return next;
  }, true);
}

export function dropNativeWindowAnchors(windowId: string) {
  useNativeWindowBounds.setState((state) => {
    const next = { ...state };
    delete next[windowId];
    return next;
  }, true);
  useNativePopoverAnchors.setState((state) => {
    const next = { ...state };
    delete next[windowId];
    return next;
  }, true);
  dropNativeMeasuredWidth(`window-strip|${windowId}`);
  dropUrlAnchor(windowId);
  useCardAnchors.setState((state) => {
    const next = { ...state };
    delete next[windowId];
    return next;
  }, true);
}
