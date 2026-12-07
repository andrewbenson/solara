import { onPaneOverlayAnchorsChanged, paneOverlayAnchors, type PaneOverlayAnchors, SolaraHostedView, windowNativeLayout, windowShellActive } from "@solara/settings";
import { memo, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { create } from "zustand";
import { Animated, StyleSheet, View, type ViewStyle } from "react-native";
import { layout } from "../lib/theme";
import { panePromptsNativeIn } from "../lib/pagesPool";
import { nativeForwardOverlay } from "@solara/store";
import { useNativeTabProjection } from "../store/workspaceReads";
import { CliControlPill } from "./CliControlPill";
import { NO_TOOLBAR, splitGeometry, toolbarGeometry, type ToolbarGeometry } from "./layout/geometry";
import { patchPage, useFullscreenTab } from "./layout/pageState";
import { SadTab, StatusBubble } from "./layout/PaneOverlays";
import { useNativePanePromptsPane } from "./layout/nativePaneOverlays";
import { markPaneRootDrawn, usePaneStatusStyle } from "./layout/paneFeed";
import { nativeAddressBarInSidebar, useNativeWindowPreferences } from "./layout/windowLayout";
import { NewTabPage } from "./NewTabPage";
import { NavigationOverlays } from "./layout/SwipeOverlay";


const usePaneOverlayAnchors = create<PaneOverlayAnchors>(() => ({}));
onPaneOverlayAnchorsChanged((values) => usePaneOverlayAnchors.setState(values, true));
usePaneOverlayAnchors.setState(paneOverlayAnchors(), true);

export function PageOverlays({
  tabId,
  windowId,
  geometry,
  toolbar,
  fullscreen,
  newTabShown,
  statusStyle,
  cliPill = false,
  peek = false,
  nativePrompts = false,
}: {
  tabId: string;
  windowId: string;
  geometry: ToolbarGeometry;
  toolbar: boolean;
  fullscreen: boolean;
  newTabShown: boolean;
  statusStyle?: Animated.WithAnimatedValue<ViewStyle>;
  cliPill?: boolean;
  peek?: boolean;
  nativePrompts?: boolean;
}) {
  const zoom = useNativeTabProjection(tabId, (t) => t?.zoom ?? 1);
  const promptAnchor = usePaneOverlayAnchors((s) => s.panePrompts?.[windowId]?.includes(tabId) === true);
  const shareAnchor = usePaneOverlayAnchors((s) => s["media.sharePicker"]?.[windowId]?.includes(tabId) === true);
  const nativeCli = nativePrompts;
  const [nativeStatus] = useState(() => !peek && panePromptsNativeIn(windowId));
  useNativePanePromptsPane(windowId, tabId, nativePrompts, {
    urlLeft: geometry.urlLeft,
    newTabShown,
    popupSide: toolbar ? "right" : "left",
    ...(nativePrompts && {
      zoom,
      cliPill,
    }),
  });
  return (
    <>
      {!nativeStatus && (
        <Animated.View pointerEvents="none" style={[StyleSheet.absoluteFill, statusStyle]}>
          <StatusBubble tabId={tabId} windowId={windowId} />
        </Animated.View>
      )}
      {!nativePrompts && <SadTab tabId={tabId} nativeAllowed={!peek} />}
      {cliPill && !nativeCli && <CliControlPill tabId={tabId} style={statusStyle} nativeAllowed={!peek} />}
      {promptAnchor && <SolaraHostedView kind="panePrompts" windowId={windowId} state={tabId} pointerEvents="box-none" style={StyleSheet.absoluteFill} />}
      {shareAnchor && <SolaraHostedView kind="media.sharePicker" windowId={windowId} state={tabId} pointerEvents="box-none" style={StyleSheet.absoluteFill} />}
      {(peek || !windowShellActive(windowId)) && <SolaraHostedView kind="media.castPicker" windowId={windowId} state={tabId} pointerEvents="box-none" style={StyleSheet.absoluteFill} />}
      <NavigationOverlays tabId={tabId} windowId={windowId} geometry={geometry} peek={peek} />
    </>
  );
}

export function PaneContent({ windowId, tabId, shown, nativeFallback = false }: { windowId: string; tabId: string; shown: boolean; nativeFallback?: boolean }) {
  const width = useRef(0);
  const native = useNativeWindowPreferences(windowId, (value) => {
    if (!shown || !value) return null;
    const mounts = value.pageMounts;
    const split = mounts && value.split?.tabIds.includes(tabId) ? value.split : undefined;
    return {
      split,
      focused: !!split && value.activeTabId === tabId,
      small: mounts?.small,
      showSidebarButton: mounts?.showSidebarButton,
      peekShown: value.peekTabId != null,
      topTabs: value.topTabs,
      addressBar: nativeAddressBarInSidebar(value),
    };
  });
  const { split, focused, small, showSidebarButton, peekShown } = native ?? {};
  const fullscreenTab = useFullscreenTab(windowId);
  const topTabs = native?.topTabs ?? false;
  const addressInSidebar = native?.addressBar ?? false;
  const [nativePrompts] = useState(() => panePromptsNativeIn(windowId));
  const [nativeLayout] = useState(() => windowNativeLayout(windowId));
  const statusStyle = usePaneStatusStyle(tabId);
  const [feedOwner] = useState(() => ({}));
  const drawing = shown && !nativeFallback;
  useLayoutEffect(() => {
    if (!drawing) return;
    if (width.current > 0) markPaneRootDrawn(tabId, feedOwner, true);
    return () => markPaneRootDrawn(tabId, feedOwner, false);
  }, [tabId, drawing]);
  const newTabShown = useNativeTabProjection(tabId, (tab) => !tab?.url && nativeForwardOverlay(tabId) !== null);
  const fullscreen = fullscreenTab === tabId;
  const inSplit = !!split && !fullscreen;
  const leading = useMemo(() => {
    if (!split || fullscreen) return true;
    if (nativeLayout) return split.tabIds[0] === tabId;
    const rect = splitGeometry(split, 1000, 1000).panes[tabId];
    return !!rect && rect.x === 0 && rect.y === 0;
  }, [split, fullscreen, tabId, nativeLayout]);
  const toolbar = !addressInSidebar && !small;
  const sidebarButton = leading && !topTabs && showSidebarButton !== false;
  const geometry = useMemo(() => (!toolbar ? NO_TOOLBAR : toolbarGeometry({ sidebarButton })), [toolbar, sidebarButton]);
  return (
    <View pointerEvents="box-none" style={{ flex: 1 }} onLayout={(e) => {
      width.current = e.nativeEvent.layout.width;
      if (drawing) markPaneRootDrawn(tabId, feedOwner, width.current > 0);
    }}>
      {nativeLayout && shown && (
        <NativePageContent windowId={windowId} tabId={tabId} inSplit={inSplit} toolbar={toolbar} />
      )}
      {shown && (
        <PageOverlays
          tabId={tabId}
          windowId={windowId}
          geometry={geometry}
          toolbar={toolbar}
          fullscreen={fullscreen}
          newTabShown={newTabShown}
          statusStyle={statusStyle}
          cliPill={!peekShown && (fullscreen || focused || !inSplit)}
          nativePrompts={nativePrompts}
        />
      )}
    </View>
  );
}

const NativePageContent = memo(function NativePageContent({ windowId, tabId, inSplit, toolbar }: { windowId: string; tabId: string; inSplit: boolean; toolbar: boolean }) {
  const native = useNativeWindowPreferences(windowId, (value) => value?.pageMounts && ({
    blank: value.pageMounts.entries[tabId]?.blank === true,
    emptyCard: value.newTabOpensCommandBar,
  }));
  const { blank, emptyCard } = native ?? {};
  useEffect(() => {
    if (blank) patchPage(tabId, { wasNewTab: true });
  }, [blank, tabId]);
  return blank && !inSplit && !emptyCard ? <NewTabPage key={tabId} windowId={windowId} tabId={tabId} toolbar={toolbar} /> : null;
});
