import { readWorkspaceTab } from "../store/workspaceReads";
import { replicaDetached } from "../store/replicaMode";
import { nativeWorkspaceCommand } from "@solara/settings";
import { type PageEngine, type PageCreated, type StoreReportDisposition, type WebViewProps } from "@solara/solaracore";
import { reportsKnownHistory } from "./layout/backAction";
import { isPageCurrent, type PageIdentity } from "@solara/store";
import { nativeOwnsWorkspace } from "../store/nativeStore";
import { focus, switchToTab } from "../lib/actions";
import { adoptIconPage, noteFavicon, noteIconPage, shouldDropFavicon } from "../lib/favicons";
import { restoredThemeColor } from "../lib/launchLook";
import { takeStartedNavigation } from "../lib/earlyNavigate";
import { isQuitting } from "../lib/native";
import { noteIssued, webviews } from "../lib/webviews";
import { handoffLoaded } from "../lib/pageHandoff";
import { useBrowser } from "../store/browser";
import { navigationTo } from "../store/model";
import { splitOf } from "../store/splits";
import type { Tab } from "../store/types";
import { patchPage, pageOf, setBrowserId, setPopover, usePages } from "./layout/pageState";
import { closeFolderPanelIn } from "./sidebar/tileFolderUi";

export type PageSession = {
  tabId: string;
  factsOwner: "js" | "native";
  identity: PageIdentity | null;
  engine: PageEngine;
  pending: string | null;
  lastPage: string | null;
  adopted: string | null;
  fromNewTab: boolean;
  arrived: boolean;
  loadsOnCreateSeq: number | undefined;
};

export type PageEventName =
  | "onPageCreated"
  | "onReady"
  | "onNavigationChange"
  | "onLoadError"
  | "onDownloadNavigation"
  | "onZoom"
  | "onFindResult"
  | "onFavicon"
  | "onMedia"
  | "onStatus"
  | "onCrashed"
  | "onUnresponsive"
  | "onResponsive"
  | "onFullscreen"
  | "onMediaAccess"
  | "onSecurity"
  | "onContentBlocked"
  | "onPageFocus"
  | "onPagePress"
  | "onWindowClose"
  | "onCommand"
  | "onPageMessage"
  | "onDiscarded"
  | "onActivateRequest";

export type PageEventHandlers = Required<Pick<WebViewProps, PageEventName>>;

const isBlank = (url: string) => !url || url === "about:blank";
const pageKey = (url: string) => url.replace(/#.*$/, "");

export function newPageSession(tabId: string, engine: PageEngine, handoff: { seq?: number } | null): PageSession {
  const t = readWorkspaceTab(tabId);
  const navigation = t?.navigation;
  const adoptId = t?.adoptId;
  return {
    tabId,
    factsOwner: nativeOwnsWorkspace() || replicaDetached ? "native" : "js",
    identity: null,
    engine,
    pending: navigation?.url ?? (adoptId ? (t?.url ?? null) : null),
    lastPage: null,
    adopted: null,
    fromNewTab: pageOf(tabId).wasNewTab && !adoptId,
    arrived: handoffLoaded(handoff, navigation?.seq),
    loadsOnCreateSeq: engine === "webkit" && !handoff ? navigation?.seq : undefined,
  };
}

const sessions = new Map<string, PageSession>();
export function releasePageSession(session: PageSession) {
  if (sessions.get(session.tabId) === session) {
    sessions.delete(session.tabId);
  }
}

export function clearTransientPageFacts(tabId: string) {
  patchPage(tabId, { mediaAccess: null, crashed: null, unresponsive: false, fullscreen: false });
}

export function observePageIdentity(session: PageSession, identity: PageIdentity): boolean {
  if (identity.tabId !== session.tabId || !isPageCurrent(identity)) return false;
  const changedIdentity = !session.identity || session.identity.sessionGeneration !== identity.sessionGeneration || session.identity.registrationGeneration !== identity.registrationGeneration;
  if (changedIdentity) {
    const previous = session.identity ?? sessions.get(identity.tabId)?.identity;
    if (previous && (previous.sessionGeneration !== identity.sessionGeneration || previous.registrationGeneration !== identity.registrationGeneration)) clearTransientPageFacts(identity.tabId);
    session.identity = identity;
  }
  session.factsOwner = "native";
  sessions.set(session.tabId, session);
  return true;
}

export function acceptPageReport(session: PageSession, report: StoreReportDisposition): boolean {
  if (report.kind === "rejected") return false;
  if (report.kind === "fallback") return session.factsOwner === "js";
  return observePageIdentity(session, { tabId: session.tabId, sessionGeneration: report.sessionGeneration, registrationGeneration: report.registrationGeneration });
}

export function followNavigation(session: PageSession, navigation: Tab["navigation"] | undefined) {
  if (session.factsOwner === "native" || !navigation) return;
  const { tabId } = session;
  noteIssued(tabId, navigation.seq);
  if (session.arrived) {
    session.arrived = false;
    return;
  }
  if (navigation.url === session.adopted) {
    session.adopted = null;
    return;
  }
  session.pending = navigation.url;
  if (session.loadsOnCreateSeq === navigation.seq) {
    session.loadsOnCreateSeq = undefined;
    return;
  }
  if (takeStartedNavigation(tabId, navigation.seq)) return;
  void webviews.get(tabId)?.loadUrl(navigation.url, { userInitiated: !!navigation.userInitiated });
}

export function pageEventHandlers(session: PageSession): PageEventHandlers {
  const { tabId, engine } = session;
  const tab = () => readWorkspaceTab(tabId);
  const store = () => useBrowser.getState();
  const prewarmOnly = () => !tab()?.navigation && !tab()?.adoptId;
  const activateSplitPane = () => {
    if (session.factsOwner === "native") return;
    const t = tab();
    if (t && splitOf(store(), tabId) && store().windows[t.windowId]?.activeTabIds[t.profileId] !== tabId) store().activate(tabId);
  };

  const handlers: PageEventHandlers = {
    onPageCreated: (created: PageCreated) => { observePageIdentity(session, created); },
    onReady: (browserId) => {
      setBrowserId(tabId, browserId);
      if (tab()?.muted) void webviews.get(tabId)?.setMuted(true);
    },
    onNavigationChange: ({ url: reported, title, canGoBack, canGoForward, isLoading, themeColor, themeColorSource, initialDocumentAccessed, committedInitial, rendererCrashed }) => {
      if (session.factsOwner === "js") adoptIconPage(tabId, tab()?.url);
      const url = initialDocumentAccessed && committedInitial ? "about:blank" : reported;
      const untouched = committedInitial === undefined ? reported === "" && !(tab()?.openerId && tab()?.adoptId) : committedInitial && !initialDocumentAccessed;
      const target = session.pending ?? (session.lastPage === null ? (tab()?.navigation?.url ?? null) : null);
      if (target === null && prewarmOnly()) {
        if (isBlank(url)) return;
        session.adopted = url;
        if (session.factsOwner === "js") store().updateTab(tabId, { navigation: navigationTo(url) });
      }
      if (target !== null && isBlank(url) && !target.startsWith("about:") && untouched) {
        if (session.factsOwner === "js") store().updateLive(tabId, { isLoading: true });
        return;
      }
      const shownTheme = session.factsOwner === "js" ? restoredThemeColor(tabId, url, themeColor, isLoading) : themeColor;
      session.pending = null;
      if (reportsKnownHistory(url, isLoading) && !pageOf(tabId).historyKnown) patchPage(tabId, { historyKnown: true });
      if (session.fromNewTab && url && !isBlank(url)) patchPage(tabId, { backToNewTab: true });
      if (session.factsOwner === "js") store().navigated(tabId, { url, title }, { isLoading, canGoBack, canGoForward, themeColor: shownTheme });
      if (session.factsOwner === "js" && shouldDropFavicon(tab(), url, isLoading)) store().updateTab(tabId, { favicon: null });
      const lastPage = session.lastPage;
      const recovered = rendererCrashed === false && !!pageOf(tabId).crashed;
      if (recovered || (lastPage !== null && pageKey(url) !== lastPage)) {
        setPopover(tabId, null);
        patchPage(tabId, { crashed: null, status: "" });
      }
      session.lastPage = pageKey(url);
      patchPage(tabId, { themeColorSource: themeColorSource ?? null });
    },
    onLoadError: () => {
      session.pending = null;
    },
    onDownloadNavigation: ({ committedUrl, skipped }) => {
      session.pending = null;
      const t = tab();
      if (!t) return;
      if (session.factsOwner === "js" && store().peeks[t.windowId]?.tabId === tabId && (!committedUrl || isBlank(committedUrl))) {
        store().closePeek(t.windowId);
        return;
      }
      if (session.factsOwner === "js") store().updateLive(tabId, { isLoading: false });
      if (committedUrl) {
        if (session.factsOwner === "js" && t.url !== committedUrl) store().updateTab(tabId, { url: committedUrl });
        return;
      }
      if (session.factsOwner === "js" && !skipped && (t.openerId || t.adoptId) && !pageOf(tabId).wasNewTab) {
        const s = store();
        if (!s.live[tabId]?.canGoBack && s.windows[t.windowId]?.tabIds.some((id) => id !== tabId && s.tabs[id]?.profileId === t.profileId)) return s.closeTab(tabId);
      }
      patchPage(tabId, { backToNewTab: false });
      if (session.factsOwner === "js") store().updateTab(tabId, { url: "", title: "", favicon: null });
    },
    onZoom: ({ zoom }) => { if (session.factsOwner === "js") store().updateTab(tabId, { zoom }); },
    onFindResult: ({ count, active }) => { if (session.factsOwner === "js") store().setFind(tabId, { count, active }); },
    onFavicon: (favicon) => {
      if (session.factsOwner !== "js" || !favicon) return;
      const current = tab();
      if (!current) return;
      noteIconPage(tabId, current.url);
      store().faviconChanged(tabId, favicon);
      noteFavicon(current, favicon);
    },
    onMedia: ({ playing, muted }) => {
      if (session.factsOwner === "js") store().updateLive(tabId, { playingAudio: playing });
      if (tab()?.muted && !muted) void webviews.get(tabId)?.setMuted(true);
    },
    onStatus: (status) => patchPage(tabId, { status }),
    onCrashed: (crashed) => {
      if (!isQuitting()) patchPage(tabId, { crashed, unresponsive: false, fullscreen: false, status: "" });
    },
    onUnresponsive: () => patchPage(tabId, { unresponsive: true }),
    onResponsive: () => patchPage(tabId, { unresponsive: false }),
    onFullscreen: (fullscreen) => patchPage(tabId, { fullscreen }),
    onMediaAccess: (mediaAccess) => patchPage(tabId, { mediaAccess: mediaAccess.camera || mediaAccess.microphone || mediaAccess.screen ? mediaAccess : null }),
    onSecurity: (security) => {
      if (!prewarmOnly()) patchPage(tabId, { security });
    },
    onContentBlocked: ({ count }) => patchPage(tabId, { blocked: count }),
    onPageFocus: activateSplitPane,
    onPagePress: activateSplitPane,
    onWindowClose: (withWindow) => {
      if (session.factsOwner === "js" && !isQuitting()) store().closeTabs([tabId], { lastClosesWindow: true, windowClosedByChrome: withWindow });
    },
    onCommand: ({ command, text, modifiers }) => {
      if (command === "copyLinkToHighlight") void nativeWorkspaceCommand("copyQuoteLink", JSON.stringify({ tabId }), null);
      else if (command === "escape" && usePages.getState().popover[tabId]) setPopover(tabId, null);
      else if (command === "escape") closeFolderPanelIn(tab()?.windowId);
    },
    onPageMessage: () => {},
    onDiscarded: (url) => {
      session.pending = url;
      session.fromNewTab = false;
      clearTransientPageFacts(tabId);
      patchPage(tabId, { backToNewTab: false, status: "", historyKnown: false });
      if (session.factsOwner === "js") store().updateLive(tabId, { isLoading: false, canGoBack: false, canGoForward: false, playingAudio: false });
    },
    onActivateRequest: ({ reason }) => {
      if (session.factsOwner !== "js" || isQuitting()) return;
      const t = tab();
      if (!t) return;
      if (store().windows[t.windowId]?.keptOnClose && reason !== "pictureInPicture") return;
      switchToTab(tabId);
      focus(t.windowId);
    },
  };
  return Object.fromEntries(Object.entries(handlers).map(([name, handler]) => [name, (...args: unknown[]) => {
    if (name !== "onPageCreated" && session.identity && !isPageCurrent(session.identity)) return;
    (handler as (...values: unknown[]) => void)(...args);
  }])) as PageEventHandlers;
}
