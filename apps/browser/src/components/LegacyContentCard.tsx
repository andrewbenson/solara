import { WebView, type PageEngine } from "@solara/solaracore";
import { littleSolaraShellActive, NativePage, nativeToolbarAvailable, tabPool, windowPaneRootsActive, windowShellActive, pageMountSuccessor, type WindowPageMounts } from "@solara/settings";
import { memo, useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState, useSyncExternalStore, type ComponentProps } from "react";
import { StyleSheet, View, type NativeSyntheticEvent, type ViewProps } from "react-native";
import { requireNativeViewManager } from "expo-modules-core";
import { isQuitting } from "../lib/native";
import { layout, useTheme } from "../lib/theme";
import { opaqueCard } from "../lib/opaqueCard";
import { handOff, takeHandOff, wantsPage } from "../lib/tabPages";
import { noteGone } from "../lib/tabLifecycle";
import { usePrewarm } from "../lib/preload";
import { pagesPooledIn } from "../lib/pagesPool";
import { persistEngine } from "../lib/engines";
import { tabEngine } from "../store/engines";
import { webviewRef } from "../lib/webviews";
import { useBrowser, type BrowserState } from "../store/browser";
import { nativeOwnsWorkspace, nativeWrite } from "../store/nativeStore";
import { setPageProgress } from "../store/pageProgress";
import { shallowEqual, useProfilesValue, useStoreWhile, useTabValue } from "../store/tabWatch";
import { useWindowId } from "../store/hooks";
import { activeTabId, engineProfile, isIncognitoProfile, wake } from "../store/model";
import { needsPage } from "../store/pageSession";
import { removeTabs } from "../store/tabs";
import { splitOf } from "../store/splits";
import type { Tab } from "../store/types";
import { NativeBookmarksBar } from "./bookmarks/NativeBookmarksBar";
import { POPOVER_MARGIN } from "./layout/controls";
import { NO_TOOLBAR, splitGeometry, toolbarGeometry, type Rect, type ToolbarGeometry } from "./layout/geometry";
import { patchPage, useFullscreenTab, usePages } from "./layout/pageState";
import { useTabDrag } from "./layout/tabDrag";
import { useNativePanePromptsTheme } from "./layout/nativePaneOverlays";
import { useFormColors } from "./settings/controls";
import { SplitFallback } from "./layout/SplitFallback";
import { useWindowShell } from "./layout/ShellBackdrop";
import { dropPaneStatusStyle, dropPopoversOverCard, paneRootDrawn, publishPaneStatusStyle, publishPopoversOverCard, subscribePaneFeed } from "./layout/paneFeed";
import { nativeSplitPanes } from "./layout/nativeSplitChrome";
import { SplitToolbarPageFacts, useSplitToolbarTheme } from "./layout/SplitToolbarPageFacts";
import { dockMoving, useDockMotion, usePeekEdge } from "./layout/dockMotion";
import { FrozenPage } from "./layout/frozenPage";
import { holderOf } from "../store/pinShare";
import { setCardAnchor, setUrlAnchor, useCardAnchors, useNativePopoverAnchors, useAddressBarInSidebar, useNativeWindowPreferences, useToolbarExtensionsWidths, useWindowReplicaFallback } from "./layout/windowLayout";
import { acceptPageReport, currentPageContext, followNavigation, newPageSession, pageEventHandlers, releasePageSession } from "./pageEvents";
import { NewTabPage } from "./NewTabPage";
import { SmallWindowCard } from "./SmallWindowCard";
import { NativeDisplayShareBand } from "./media/NativeDisplayShareBand";
import { Toolbar, ToolbarBackdrop, urlFieldRight } from "./Toolbar";
import { WindowToolbar } from "./WindowToolbar";
import { useToolbarSidebarToggle } from "./layout/nativeToolbarPresentation";
import { useNativeWindowAnchors } from "./layout/shellLayout";
import { PeekOverlay } from "./peek/PeekOverlay";
import { PooledPageProps } from "./PooledPageProps";
import { dismissPeek } from "./peek/actions";
import { useContentServices } from "./ContentServices";
import { PageOverlays, BesidePeekPopovers } from "./PaneContent";


export function LegacyContentCard({ small }: { small: boolean }) {
  const windowId = useWindowId();
  const selection = useNativeWindowPreferences(windowId, (value) => value && ({
    activeId: value.activeTabId ?? undefined,
    split: value.split ?? undefined,
    peekId: value.peekTabId ?? undefined,
    visibleTabIds: value.paneTabIds,
    mounts: value.pageMounts,
    newTabOpensCommandBar: value.newTabOpensCommandBar,
  }));
  const fallback = useWindowReplicaFallback((state) => {
    const activeId = activeTabId(state, windowId);
    const split = splitOf(state, activeId);
    return { activeId, split, peekId: state.peeks[windowId]?.tabId,
      newTabOpensCommandBar: state.settings.newTabOpens === "commandBar" };
  });
  const { activeId, split, peekId, newTabOpensCommandBar } = selection ?? fallback ?? {};
  const replicaMounts = useReplicaPageMounts(windowId, small);
  const mounts = selection?.mounts ?? replicaMounts;
  const fullscreenTab = useFullscreenTab(windowId);
  const addressInSidebar = useAddressBarInSidebar();
  const showSidebarButton = useToolbarSidebarToggle(windowId);
  const [frozenBar, setFrozenBar] = useState<{ tabId: string; height: number } | null>(null);
  const frozenBarRef = useRef(frozenBar);
  const updateFrozenBar = useCallback((tabId: string, height: number) => {
    const old = frozenBarRef.current;
    if (height === 0 ? old === null : old?.tabId === tabId && old.height === height) return;
    const next = height === 0 ? null : { tabId, height };
    frozenBarRef.current = next;
    setFrozenBar(next);
  }, []);
  const [size, setSize] = useState({ width: 0, height: 0 });
  const [measuredOrigin, setOrigin] = useState<{ x: number; y: number } | null>(null);
  const nativeAnchors = useNativeWindowAnchors(windowId);
  const nativePopovers = useNativePopoverAnchors((state) => nativeAnchors ? state[windowId] : undefined);
  const nativeContent = useCardAnchors((state) => nativeAnchors ? state[windowId] : undefined);
  const origin = useMemo(() => nativeContent ? { x: nativeContent.left, y: nativeContent.top } : measuredOrigin, [nativeContent, measuredOrigin]);
  const container = useRef<View>(null);
  useContentServices();
  const peekFullscreen = !!peekId && fullscreenTab === peekId;
  const shell = useWindowShell();
  const [paneRoots] = useState(() => windowPaneRootsActive(windowId));
  const [pooled] = useState(() => pagesPooledIn(windowId));
  const cardTheme = useTheme();
  useNativePanePromptsTheme(true, windowId, cardTheme, useFormColors());
  useSplitToolbarTheme(windowId, cardTheme, pooled ? undefined : { fullscreenTab: fullscreenTab ?? null, covered: !!peekId, toolbar: !addressInSidebar && !small, small });
  useEffect(() => {
    if (fullscreenTab && peekId && !peekFullscreen) dismissPeek(windowId);
  }, [fullscreenTab, peekId, peekFullscreen, windowId]);

  const { panes } = useMemo(() => {
    const full: Rect = { x: 0, y: 0, width: size.width, height: size.height };
    if (fullscreenTab) {
      const under = split?.tabIds.includes(fullscreenTab) ? splitGeometry(split, size.width, size.height).panes : {};
      return { panes: { ...under, [fullscreenTab]: full }, dividers: [] };
    }
    if (split) return splitGeometry(split, size.width, size.height);
    const visible = selection ? selection.visibleTabIds[0] : activeId;
    return { panes: visible ? { [visible]: full } : {}, dividers: [] };
  }, [split, selection?.visibleTabIds, activeId, fullscreenTab, size.width, size.height]);

  useEffect(() => {
    if (pooled || nativeOwnsWorkspace()) return;
    const s = useBrowser.getState();
    for (const id of Object.keys(panes)) {
      const t = s.tabs[id];
      if (!t || !needsPage(t)) continue;
      const holder = holderOf(s, id);
      s.updateTab(id, holder ? { pageIn: holder.id, unloaded: undefined } : wake(t));
    }
  }, [panes, pooled, windowId]);

  const leaving = useTabDrag((d) => (!pooled && d.windowId === windowId && d.tabIds.length && (d.outside || !!(d.lifted ?? d.onPage)) ? d.tabIds : null));
  const [nativeSuccessor, setNativeSuccessor] = useState<{
    leaving: string[];
    value: Awaited<ReturnType<typeof pageMountSuccessor>>;
  } | null>(null);
  useEffect(() => {
    if (!leaving || !nativeOwnsWorkspace()) return;
    let mounted = true;
    void pageMountSuccessor(windowId, leaving).then((value) => {
      if (mounted) setNativeSuccessor({ leaving, value });
    }, () => {});
    return () => { mounted = false; };
  }, [leaving, windowId]);
  const replicaSuccessor = useMemo(() => {
    if (!leaving || nativeOwnsWorkspace()) return null;
    const state = useBrowser.getState();
    const tabId = activeTabId(removeTabs(state, leaving, false), windowId);
    return tabId && tabId !== activeTabId(state, windowId) ? { tabId, split: splitOf(state, tabId) ?? null } : null;
  }, [leaving, windowId]);
  const successor = nativeSuccessor?.leaving === leaving ? nativeSuccessor.value : replicaSuccessor;
  const warmSplits = useMemo(() => {
    const splits = mounts?.warmSplits ?? [];
    return successor?.split && !splits.some((split) => split.id === successor.split?.id) ? [...splits, successor.split] : splits;
  }, [mounts, successor]);
  const warmPanes = useMemo(() => {
    const out: Record<string, Rect> = {};
    if (pooled) return out;
    const warmIds = mounts?.warmTabIds ?? NO_TABS;
    const ids = successor && mounts?.entries[successor.tabId] ? [...warmIds, successor.tabId] : warmIds;
    for (const id of ids) out[id] = { x: 0, y: 0, width: size.width, height: size.height };
    for (const split of warmSplits) Object.assign(out, splitGeometry(split, size.width, size.height).panes);
    return out;
  }, [pooled, mounts, successor, warmSplits, size.width, size.height]);
  const shown = (mounts?.orderedTabIds ?? NO_TABS).filter((id) => panes[id] || !pooled && mounts?.entries[id]?.retained);

  const geometryFor = (rect: Rect | undefined): ToolbarGeometry => {
    if (addressInSidebar || small) return NO_TOOLBAR;
    const leading = !!rect && rect.x === 0 && rect.y === 0;
    return toolbarGeometry({ sidebarButton: leading && showSidebarButton });
  };

  const focusedRect = activeId ? panes[activeId] : undefined;
  useEffect(() => {
    if (nativeAnchors || !origin || !focusedRect || addressInSidebar || small) return;
    const g = geometryFor(focusedRect);
    const place = (extensionsWidth = 0) =>
      setUrlAnchor(windowId, {
        left: origin.x + focusedRect.x + g.urlLeft,
        top: origin.y + focusedRect.y,
        width: focusedRect.width - g.urlLeft - urlFieldRight(!!split, extensionsWidth),
      });
    place(useToolbarExtensionsWidths.getState()[windowId]);
    return useToolbarExtensionsWidths.subscribe((w, prev) => {
      if (w[windowId] !== prev[windowId]) place(w[windowId]);
    });
  }, [nativeAnchors, origin, focusedRect?.x, focusedRect?.y, focusedRect?.width, addressInSidebar, !!split, showSidebarButton]);

  useEffect(() => {
    if (!nativeAnchors && origin && size.width > 0) setCardAnchor(windowId, { left: origin.x, top: origin.y, width: size.width, height: size.height });
  }, [nativeAnchors, origin, size.width, size.height, windowId]);

  const settled = useRef<{ width: number; height: number } | null>(null);
  const measure = (width: number, height: number) => {
    setSize({ width, height });
    if (!nativeAnchors) container.current?.measureInWindow((x, y) => setOrigin({ x, y }));
  };
  useEffect(
    () =>
      useDockMotion.subscribe((m) => {
        if (m.moving[windowId] || !settled.current) return;
        const { width, height } = settled.current;
        settled.current = null;
        measure(width, height);
      }),
    [windowId],
  );

  const windowToolbar = !split && !fullscreenTab && !addressInSidebar && !small;
  const peekEdge = usePeekEdge(windowId);
  const activeRect = activeId ? panes[activeId] : undefined;
  const popoversOverCard = peekEdge !== undefined && addressInSidebar && !small && !fullscreenTab && origin && activeRect ? activeId : undefined;
  const [feedOwner] = useState(() => ({}));
  useLayoutEffect(() => {
    if (paneRoots) publishPopoversOverCard(windowId, feedOwner, popoversOverCard);
  }, [paneRoots, windowId, popoversOverCard]);
  useEffect(() => () => dropPopoversOverCard(windowId, feedOwner), [windowId]);

  return (
    <View
      nativeID="solara-page-content"
      ref={container}
      pointerEvents={pooled ? "box-none" : "auto"}
      style={{ flex: 1 }}
      onLayout={(e) => {
        const { width, height } = e.nativeEvent.layout;
        if (size.width > 0 && dockMoving(windowId) && !split) settled.current = { width, height };
        else measure(width, height);
      }}
    >
      {size.width > 0 &&
        shown.map((tabId) => {
          const page = mounts?.entries[tabId];
          if (!page) return null;
          const rect = panes[tabId];
          return (
            <TabPane
              key={`${tabId}|${page.profileId}`}
              tabId={tabId}
              windowId={windowId}
              rect={rect}
              fills={!!rect && rect.x === 0 && rect.y === 0 && rect.width === size.width && rect.height === size.height}
              fullWidth={size.width}
              fullHeight={size.height}
              focused={tabId === activeId}
              inActiveSplit={!!split?.tabIds.includes(tabId)}
              fullscreen={tabId === fullscreenTab}
              covered={!!fullscreenTab && tabId !== fullscreenTab}
              geometry={geometryFor(rect)}
              toolbar={!addressInSidebar && !small}
              small={small}
              mounted={!pooled && page.retained}
              blank={page.blank}
              emptyCard={page.blank && newTabOpensCommandBar === true}
              warm={warmPanes[tabId]}
              warmInSplit={warmSplits.some((split) => split.tabIds.includes(tabId))}
              neighbour={page.neighbour}
              updateFrozenBar={updateFrozenBar}
              windowToolbar={windowToolbar}
              popovers={tabId !== popoversOverCard}
              peekShown={!!peekId}
              nativePane={shell && nativeSplitPanes && !!split?.tabIds.includes(tabId)}
              paneRoots={paneRoots}
              pooled={pooled}
            />
          );
        })}
      {size.width > 0 && windowToolbar && activeId && panes[activeId] && (
        <WindowToolbar windowId={windowId} tabId={activeId} geometry={geometryFor(panes[activeId])} />
      )}
      {size.width > 0 && !split && !fullscreenTab && (
        <FrozenPage windowId={windowId} tabId={activeId} top={(!addressInSidebar && !small ? layout.toolbarHeight : 0) + (frozenBar?.tabId === activeId ? frozenBar?.height ?? 0 : 0)} />
      )}
      {shell && nativeSplitPanes && split && size.width > 0 &&
        split.tabIds.map((tabId) => <SplitToolbarPageFacts key={tabId} tabId={tabId} />)}
      {size.width > 0 && popoversOverCard && origin && activeRect && peekEdge !== undefined && (
        <BesidePeekPopovers
          tabId={popoversOverCard}
          left={Math.max(activeRect.x, peekEdge - origin.x) + POPOVER_MARGIN}
          top={activeRect.y + POPOVER_MARGIN}
          room={size.width}
          placements={nativePopovers}
          origin={origin}
        />
      )}
      {!shell && <SplitFallback windowId={windowId} peekRight={peekEdge} />}
      {(!fullscreenTab || peekFullscreen) && !small && !pooled && (
        <PeekOverlay
          windowId={windowId}
          width={size.width}
          height={size.height}
          origin={origin}
          fullscreen={peekFullscreen}
          page={(tabId, sourceId) => <PeekPage tabId={tabId} sourceId={sourceId} windowId={windowId} fullscreen={peekFullscreen} pooled={pooled} />}
        />
      )}
    </View>
  );
}

function useReplicaPageMounts(windowId: string, small: boolean): WindowPageMounts | null {
  const select = useMemo(() => {
    let previous: BrowserState | undefined;
    let mounts: WindowPageMounts | null = null;
    return (state: BrowserState) => {
      if (previous === state) return mounts;
      previous = state;
      const window = state.windows[windowId];
      if (!window) return mounts = null;
      const tabs = window.tabIds.flatMap((id) => state.tabs[id] ? [state.tabs[id]!] : []);
      const index = window.incognito ? -1 : state.profileOrder.indexOf(window.profileId);
      const warmTabIds = index < 0 ? NO_TABS : [state.profileOrder[index - 1], state.profileOrder[index + 1]]
        .flatMap((profile) => profile && window.activeTabIds[profile] ? [window.activeTabIds[profile]!] : []);
      mounts = {
        orderedTabIds: tabs.sort((a, b) => a.createdAt - b.createdAt).map((tab) => tab.id),
        entries: Object.fromEntries(tabs.map((tab) => [tab.id, {
          profileId: tab.profileId, blank: !tab.url, retained: wantsPage(tab), neighbour: tab.profileId !== window.profileId,
        }])),
        warmTabIds,
        warmSplits: warmTabIds.flatMap((id) => splitOf(state, id) ?? []),
        small,
        showSidebarButton: state.settings.showSidebarButton !== false,
      };
      return mounts;
    };
  }, [windowId, small]);
  return useWindowReplicaFallback(select);
}

const TabPane = memo(function TabPane({
  tabId,
  windowId,
  rect,
  fills,
  fullWidth,
  fullHeight,
  focused,
  inActiveSplit,
  fullscreen,
  covered,
  geometry,
  toolbar,
  small,
  mounted,
  blank: isNewTab,
  emptyCard,
  warm,
  warmInSplit,
  neighbour,
  updateFrozenBar,
  windowToolbar,
  popovers,
  peekShown,
  nativePane,
  paneRoots,
  pooled,
}: {
  tabId: string;
  windowId: string;
  rect: Rect | undefined;
  fills: boolean;
  fullWidth: number;
  fullHeight: number;
  focused: boolean;
  inActiveSplit: boolean;
  fullscreen: boolean;
  covered: boolean;
  geometry: ToolbarGeometry;
  toolbar: boolean;
  small: boolean;
  mounted: boolean;
  blank: boolean;
  emptyCard: boolean;
  warm: Rect | undefined;
  warmInSplit: boolean;
  neighbour: boolean;
  updateFrozenBar: (tabId: string, height: number) => void;
  windowToolbar: boolean;
  popovers: boolean;
  peekShown: boolean;
  nativePane: boolean;
  paneRoots: boolean;
  pooled: boolean;
}) {
  const theme = useTheme();
  const visible = !!rect;
  const live = visible || !!warm;
  const Overlays = paneRoots ? LegacyPaneOverlays : PageOverlays;
  const [feedOwner] = useState(() => ({}));
  const newTabShown = useStoreWhile(usePages, live, (s) => !!s.pages[tabId]?.newTabShown);
  const inSplit = visible ? inActiveSplit : !!warm && warmInSplit;
  const frame = rect ?? warm ?? { x: 0, y: 0, width: fullWidth, height: fullHeight };
  useEffect(() => {
    if (visible && isNewTab && !mounted) patchPage(tabId, { wasNewTab: true });
  }, [visible, isNewTab, mounted]);
  const prewarmed = usePrewarm(!pooled && visible && isNewTab && !emptyCard && !mounted && !small && !inSplit);
  const toolbarVisible = toolbar && !fullscreen;
  const [presentation, setPresentation] = useState<LegacyToolbarFrame | null>(null);
  const toolbarTop = toolbarVisible ? layout.toolbarHeight : 0;
  const shellActive = windowShellActive(windowId);
  const onToolbarFrame = useCallback(({ nativeEvent: frame }: NativeSyntheticEvent<LegacyToolbarFrame>) => {
    if (frame.tabId !== tabId) return;
    const onFrame = !pooled && frame.onFrame;
    const strip = !shellActive && frame.strip;
    const unchanged = frame.top === toolbarTop && frame.viewport === toolbarTop && frame.bookmarksHeight === 0 && !onFrame && !strip;
    setPresentation((old) => {
      if (unchanged) return null;
      if (old?.tabId === tabId && old.top === frame.top && old.viewport === frame.viewport
        && old.bookmarksHeight === frame.bookmarksHeight && old.onFrame === onFrame && old.strip === strip) return old;
      return { ...frame, onFrame, strip };
    });
  }, [tabId, pooled, shellActive, toolbarTop]);
  const bookmarkFrame = presentation?.tabId === tabId && !covered && !fullscreen && !inSplit && !small;
  const bookmarksHeight = bookmarkFrame ? presentation.bookmarksHeight : 0;
  useLayoutEffect(() => {
    if (visible && focused) updateFrozenBar(tabId, bookmarksHeight);
  }, [visible, focused, tabId, bookmarksHeight, updateFrozenBar]);
  const shownTop = toolbarTop + bookmarksHeight;
  const current = toolbarVisible && visible && !covered && presentation?.tabId === tabId ? presentation : { top: shownTop, viewport: shownTop, onFrame: false, strip: false };
  const statusStyle = current.top === current.viewport ? undefined : { transform: [{ translateY: current.viewport - current.top }] };
  const nativeRailChrome = current.onFrame;
  useLayoutEffect(() => {
    if (paneRoots) publishPaneStatusStyle(tabId, feedOwner, statusStyle);
  }, [paneRoots, tabId, feedOwner, current.top, current.viewport]);
  useEffect(() => () => dropPaneStatusStyle(tabId, feedOwner), [tabId]);

  const [nativeSmall] = useState(() => small && littleSolaraShellActive(windowId));

  const paintsCard = visible && !fullscreen && !nativePane && !pooled && !(windowToolbar && nativeRailChrome);

  return (
    <SmallWindowCard
      nativeSmall={nativeSmall}
      windowId={windowId}
      tabId={tabId}
      paints={paintsCard}
      radius={fullscreen ? 0 : layout.cardRadius}
      pointerEvents={!visible || covered ? "none" : pooled ? "box-none" : "auto"}
      onTouchStart={() => {
        if (!visible || focused) return;
        if (nativeOwnsWorkspace()) nativeWrite({ name: "activateVisiblePane", args: [windowId, tabId] });
        else useBrowser.getState().activate(tabId);
      }}
      style={{
        position: "absolute",
        ...(fills ? { left: 0, top: 0, right: 0, bottom: 0 } : { left: frame.x, top: frame.y, width: frame.width, height: frame.height }),
        borderRadius: nativeSmall ? undefined : fullscreen ? 0 : layout.cardRadius,
        overflow: nativeSmall ? undefined : "hidden",
        opacity: covered ? 0 : 1,
        backgroundColor: !nativeSmall && paintsCard ? theme.card : undefined,
      }}
    >
      {toolbarVisible && visible && !nativePane && !windowToolbar && (
        <View pointerEvents="box-none" style={toolbarFrame}>
          <Toolbar tabId={tabId} geometry={geometry} windowId={windowId} inSplit={inSplit} focused={focused || !inSplit} />
        </View>
      )}
      {toolbarVisible && visible && !nativePane && windowToolbar && !shellActive && !current.strip && (
        <View pointerEvents="none" style={toolbarFrame}>
          <ToolbarBackdrop tabId={tabId} windowId={windowId} />
        </View>
      )}
      {visible && <LegacyToolbarGeometry windowId={windowId} tabId={tabId} onToolbarFrame={onToolbarFrame} style={geometryFeedFrame} />}
      <View pointerEvents={pooled ? "box-none" : "auto"} style={[pageGroupFrame, { top: current.top - bookmarksHeight }, windowToolbar && nativeRailChrome && visible && !nativePane && !pooled ? { backgroundColor: theme.card, borderRadius: layout.cardRadius } : null]}>
        {bookmarksHeight > 0 && (visible ? <NativeBookmarksBar windowId={windowId} height={bookmarksHeight} /> : <View style={{ height: bookmarksHeight }} />)}
        <View pointerEvents={pooled ? "box-none" : "auto"} style={{ height: Math.max(0, frame.height - current.viewport) }}>
          {visible && !fullscreen && !(nativeSplitPanes && pooled) && <NativeDisplayShareBand windowId={windowId} tabId={tabId} />}
          <View pointerEvents={pooled ? "box-none" : "auto"} style={{ flex: 1 }}>
            {pooled && tabPool && <PooledPageProps pool={tabPool} tabId={tabId} />}
            {!pooled && (mounted || prewarmed) && <TabWebView windowId={windowId} tabId={tabId} visible={visible && !newTabShown && !isNewTab} warm={!!warm && !newTabShown && !isNewTab} neighbour={neighbour} />}
            {visible && isNewTab && !small && !nativePane && (inSplit ? <SplitFallback windowId={windowId} tabId={tabId} /> : emptyCard ? null : <NewTabPage key={tabId} windowId={windowId} tabId={tabId} toolbar={toolbar} />)}
            {visible && <NativePage internalTabId={tabId} style={StyleSheet.absoluteFill} />}
            {visible && (
              <Overlays
                tabId={tabId}
                windowId={windowId}
                geometry={geometry}
                toolbar={toolbar}
                fullscreen={fullscreen}
                newTabShown={newTabShown}
                statusStyle={statusStyle}
                popovers={popovers}
                cliPill={!peekShown && (fullscreen || focused || !inSplit)}
              />
            )}
          </View>
        </View>
      </View>
    </SmallWindowCard>
  );
});

function subscribeLegacyPaneOverlays(listener: () => void) {
  const stopBrowser = useBrowser.subscribe(listener);
  const stopPane = subscribePaneFeed(listener);
  return () => {
    stopBrowser();
    stopPane();
  };
}

const LegacyPaneOverlays = memo(function LegacyPaneOverlays(props: ComponentProps<typeof PageOverlays>) {
  const show = useSyncExternalStore(subscribeLegacyPaneOverlays, () => {
    const state = useBrowser.getState();
    if (state.tabs[props.tabId]?.windowId !== props.windowId) return false;
    const active = activeTabId(state, props.windowId);
    const visible = props.fullscreen || active === props.tabId || splitOf(state, active)?.tabIds.includes(props.tabId) === true;
    return visible && !paneRootDrawn(props.tabId);
  });
  return show ? <PageOverlays {...props} /> : null;
});

const pageGroupFrame = { position: "absolute", left: 0, right: 0 } as const;
const toolbarFrame = { ...pageGroupFrame, top: 0, height: layout.toolbarHeight };
const geometryFeedFrame = { position: "absolute", width: 0, height: 0 } as const;
type LegacyToolbarFrame = { tabId: string; top: number; viewport: number; onFrame: boolean; strip: boolean; bookmarksHeight: number };
const LegacyToolbarGeometry = requireNativeViewManager<ViewProps & {
  windowId: string;
  tabId: string;
  onToolbarFrame(e: NativeSyntheticEvent<LegacyToolbarFrame>): void;
}>("SolaraAutoHide");

function PeekPage({ tabId, sourceId, windowId, fullscreen, pooled }: { tabId: string; sourceId: string; windowId: string; fullscreen: boolean; pooled: boolean }) {
  return (
    <>
      {!pooled && <TabWebView windowId={windowId} tabId={tabId} visible warm={false} neighbour={false} peekOf={sourceId} />}
      <PageOverlays tabId={tabId} windowId={windowId} geometry={NO_TOOLBAR} toolbar={false} fullscreen={fullscreen} newTabShown={false} cliPill peek />
    </>
  );
}

const NO_TABS: string[] = [];
const webViewTab = (t: Tab | undefined) => ({ navigation: t?.navigation, adoptId: t?.adoptId, profileId: t?.profileId ?? "", shownUrl: t?.url ?? "" });


type TabWebViewProps = { windowId: string; tabId: string; visible: boolean; warm: boolean; neighbour: boolean; peekOf?: string };

const TabWebView = memo(function TabWebView(props: TabWebViewProps) {
  const engine = useBrowser((s) => tabEngine(s, props.tabId));
  return <EngineWebView key={engine} engine={engine} {...props} />;
});

function EngineWebView({ windowId, tabId, visible, warm, neighbour, peekOf, engine }: TabWebViewProps & { engine: PageEngine }) {
  const { navigation, adoptId, profileId, shownUrl } = useTabValue(tabId, webViewTab, shallowEqual);
  const tab = () => useBrowser.getState().tabs[tabId];
  const store = () => useBrowser.getState();
  const ref = useMemo(() => webviewRef(tabId), [tabId]);
  const pageColor = useProfilesValue(profileId, (profiles) => (isIncognitoProfile(profileId) ? "incognito" : (profiles[profileId]?.color ?? "plum")));
  const theme = useTheme();
  const backdrop = useMemo(() => opaqueCard(theme), [theme.card, theme.windowTint[0], theme.windowTint[1]]);

  const [session] = useState(() => newPageSession(tabId, engine, nativeOwnsWorkspace() ? null : takeHandOff(tabId, engine)));
  const handlers = useMemo(() => pageEventHandlers(session), [session]);

  const contextKey = usePages((s) => {
    const page = s.pages[tabId];
    return `${!!page?.wasNewTab}|${page?.newTabShown?.url ?? ""}`;
  });
  const pageContext = useMemo(() => ({ ...currentPageContext(tabId), windowId }), [windowId, tabId, navigation?.seq, contextKey]);
  const seq = navigation?.seq;
  useEffect(() => {
    if (session.factsOwner === "js") followNavigation(session, navigation);
  }, [seq]);
  useEffect(() => {
    if (session.factsOwner === "js") persistEngine(tabId, engine);
    return () => {
      releasePageSession(session);
      if (session.factsOwner === "js") noteGone(tabId);
    };
  }, []);
  const mountedProfile = useRef(profileId);
  useLayoutEffect(
    () => () => {
      if (session.factsOwner === "native") return;
      const t = tab();
      const sameEngine = tabEngine(store(), tabId) === engine;
      if (wantsPage(t) && sameEngine && engineProfile(t.profileId) === engineProfile(mountedProfile.current) && !isQuitting()) handOff(tabId, engineProfile(t.profileId), engine);
      else setPageProgress(tabId, 0);
    },
    [],
  );

  return (
    <WebView
      ref={ref}
      engine={engine}
      style={StyleSheet.absoluteFill}
      url={navigation?.url ?? (adoptId ? tab()?.url : undefined)}
      profile={engineProfile(profileId)}
      adoptId={adoptId}
      transferKey={tabId}
      pageContext={pageContext}
      temporary={peekOf !== undefined}
      temporarySource={peekOf}
      visible={visible}
      warm={warm}
      neighbour={warm && neighbour}
      pageColor={pageColor}
      contentsBackgroundColor={backdrop}
      shownUrl={shownUrl}
      acceptStoreReport={(report) => acceptPageReport(session, report)}
      {...handlers}
    />
  );
}
