import { readWorkspaceTab } from "../store/workspaceReads";
import { nativeWorkspaceCommand } from "@solara/settings";
import { type PageEngine, type PageCreated, type StoreReportDisposition, type WebViewProps } from "@solara/solaracore";
import { reportsKnownHistory } from "./layout/backAction";
import { isPageCurrent, type PageIdentity } from "@solara/store";
import { webviews } from "../lib/webviews";
import { isQuitting } from "../lib/native";
import { patchPage, pageOf, setBrowserId, setPopover, usePages } from "./layout/pageState";
import { closeFolderPanelIn } from "./sidebar/tileFolderUi";

export type PageSession = {
  tabId: string;
  identity: PageIdentity | null;
  engine: PageEngine;
  pending: string | null;
  lastPage: string | null;
  fromNewTab: boolean;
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

export function newPageSession(tabId: string, engine: PageEngine, _handoff: { seq?: number } | null): PageSession {
  const t = readWorkspaceTab(tabId);
  const navigation = t?.navigation;
  const adoptId = t?.adoptId;
  return {
    tabId,
    identity: null,
    engine,
    pending: navigation?.url ?? (adoptId ? (t?.url ?? null) : null),
    lastPage: null,
    fromNewTab: pageOf(tabId).wasNewTab && !adoptId,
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
  sessions.set(session.tabId, session);
  return true;
}

export function acceptPageReport(session: PageSession, report: StoreReportDisposition): boolean {
  if (report.kind !== "reserved") return false;
  return observePageIdentity(session, { tabId: session.tabId, sessionGeneration: report.sessionGeneration, registrationGeneration: report.registrationGeneration });
}

export function pageEventHandlers(session: PageSession, { identityChecked = false } = {}): PageEventHandlers {
  const { tabId } = session;
  const tab = () => readWorkspaceTab(tabId);
  const prewarmOnly = () => !tab()?.navigation && !tab()?.adoptId;

  const handlers: PageEventHandlers = {
    onPageCreated: (created: PageCreated) => { observePageIdentity(session, created); },
    onReady: (browserId) => {
      setBrowserId(tabId, browserId);
      if (tab()?.muted) void webviews.get(tabId)?.setMuted(true);
    },
    onNavigationChange: ({ url: reported, isLoading, themeColorSource, initialDocumentAccessed, committedInitial, rendererCrashed }) => {
      const url = initialDocumentAccessed && committedInitial ? "about:blank" : reported;
      if (isBlank(url)) {
        const current = tab();
        const target = session.pending ?? (session.lastPage === null ? current?.navigation?.url ?? null : null);
        if (target === null && !current?.navigation && !current?.adoptId) return;
        const untouched = committedInitial === undefined
          ? reported === "" && !(current?.openerId && current?.adoptId)
          : committedInitial && !initialDocumentAccessed;
        if (target !== null && !target.startsWith("about:") && untouched) return;
      }
      session.pending = null;
      if (reportsKnownHistory(url, isLoading) && !pageOf(tabId).historyKnown) patchPage(tabId, { historyKnown: true });
      if (session.fromNewTab && url && !isBlank(url)) patchPage(tabId, { backToNewTab: true });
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
    onDownloadNavigation: ({ committedUrl }) => {
      session.pending = null;
      const t = tab();
      if (!t) return;
      if (committedUrl) {
        return;
      }
      patchPage(tabId, { backToNewTab: false });
    },
    onZoom: () => {},
    onFindResult: () => {},
    onFavicon: () => {},
    onMedia: ({ muted }) => {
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
    onPageFocus: () => {},
    onPagePress: () => {},
    onWindowClose: () => {},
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
    },
    onActivateRequest: () => {},
  };
  if (identityChecked) return handlers;
  return Object.fromEntries(Object.entries(handlers).map(([name, handler]) => [name, (...args: unknown[]) => {
    if (name !== "onPageCreated" && session.identity && !isPageCurrent(session.identity)) return;
    (handler as (...values: unknown[]) => void)(...args);
  }])) as PageEventHandlers;
}
