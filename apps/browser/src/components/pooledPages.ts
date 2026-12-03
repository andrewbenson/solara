import { pooledWebViewHandle, unwrapPageEvent, type PageEngine, type ViewEventPayload } from "@solara/solaracore";
import { isPageCurrent } from "@solara/store";
import type { PooledPageIdentity, PooledPresentationName, TabPool } from "@solara/settings";
import { holdModuleEvent } from "../lib/nativeEvents";
import { notePooledPage, webviewRef } from "../lib/webviews";
import { setPageProgress } from "../store/pageProgress";
import { clearTransientPageFacts, newPageSession, observePageIdentity, pageEventHandlers, publishPageContext, releasePageSession, type PageEventHandlers, type PageSession } from "./pageEvents";

type PooledPage = {
  session: PageSession;
  handlers: PageEventHandlers;
  register: ReturnType<typeof webviewRef>;
};

const pooled = new Map<string, PooledPage>();

function pageIdentity({ tabId, sessionGeneration, registrationGeneration }: PooledPageIdentity): PooledPageIdentity | undefined {
  if (typeof sessionGeneration !== "string" || !sessionGeneration || !Number.isSafeInteger(registrationGeneration) || registrationGeneration <= 0) return;
  return { tabId, sessionGeneration, registrationGeneration };
}

function pageCreated(pool: TabPool, engine: PageEngine, seq: number, identity: PooledPageIdentity, contextRevision?: number) {
  const { tabId, registrationGeneration, sessionGeneration } = identity;
  if (!isPageCurrent(identity)) return;
  const existing = pooled.get(tabId)?.session;
  const previous = existing?.identity;
  if (existing && previous?.sessionGeneration === sessionGeneration && previous.registrationGeneration === registrationGeneration) {
    if (observePageIdentity(existing, identity, contextRevision)) publishPageContext(tabId);
    return;
  }
  pageGone(tabId);
  if (previous) clearTransientPageFacts(tabId);
  const session = newPageSession(tabId, engine, seq < 0 ? null : { seq });
  if (!observePageIdentity(session, identity, contextRevision)) return;
  const register = webviewRef(tabId);
  register(pooledWebViewHandle((method, args) => pool.pageCall(tabId, method, args, registrationGeneration)));
  notePooledPage(tabId, true);
  pooled.set(tabId, { session, handlers: pageEventHandlers(session), register });
  publishPageContext(tabId);
}

function pageGone(tabId: string) {
  const page = pooled.get(tabId);
  if (!page) return;
  pooled.delete(tabId);
  notePooledPage(tabId, false);
  page.register(null);
  releasePageSession(page.session);
  setPageProgress(tabId, 0);
}

function withCurrentPage<K extends PooledPresentationName>(identity: PooledPageIdentity, name: K, callback: (handlers: PageEventHandlers) => void) {
  const page = pooled.get(identity.tabId);
  if (!page) return;
  holdModuleEvent(`top${name.slice(2)}`, () => {
    const current = page.session.identity;
    if (pooled.get(identity.tabId) === page && current?.sessionGeneration === identity.sessionGeneration
      && current.registrationGeneration === identity.registrationGeneration && isPageCurrent(identity)) callback(page.handlers);
  });
}

export function startPooledPages(pool: TabPool) {
  const listen = <K extends PooledPresentationName>(name: K, present: (handlers: PageEventHandlers, payload: ViewEventPayload<K>) => void) =>
    pool.addListener(name, (event) => {
      const identity = pageIdentity(event);
      if (identity) withCurrentPage(identity, name, (handlers) => present(handlers, event.payload as ViewEventPayload<K>));
    });
  const subscriptions = [
    pool.addListener("onPageCreated", (event) => {
      const identity = pageIdentity(event);
      if (identity) pageCreated(pool, event.payload.engine, event.payload.seq, identity, event.contextRevision);
    }),
    pool.addListener("onPageGone", (event) => {
      const identity = pageIdentity(event);
      if (!identity) return;
      const current = pooled.get(identity.tabId)?.session.identity;
      if (current?.sessionGeneration === identity.sessionGeneration && current.registrationGeneration === identity.registrationGeneration)
        pageGone(identity.tabId);
    }),
    pool.addListener("onPageIssue", (event) => {
      const identity = pageIdentity(event);
      if (identity) withCurrentPage(identity, "onPageIssue", (handlers) =>
        handlers.onPageIssue({ ...(event.payload as ViewEventPayload<"onPageIssue">), ...identity }));
    }),
    listen("onReady", (handlers, payload) => handlers.onReady(...unwrapPageEvent("onReady", payload))),
    listen("onNavigationChange", (handlers, payload) => handlers.onNavigationChange(...unwrapPageEvent("onNavigationChange", payload))),
    listen("onDownloadNavigation", (handlers, payload) => handlers.onDownloadNavigation(...unwrapPageEvent("onDownloadNavigation", payload))),
    listen("onLoadError", (handlers, payload) => handlers.onLoadError(...unwrapPageEvent("onLoadError", payload))),
    listen("onProgress", (handlers, payload) => handlers.onProgress(...unwrapPageEvent("onProgress", payload))),
    listen("onMedia", (handlers, payload) => handlers.onMedia(...unwrapPageEvent("onMedia", payload))),
    listen("onPasswordPrompt", (handlers, payload) => handlers.onPasswordPrompt(...unwrapPageEvent("onPasswordPrompt", payload))),
    listen("onAutofillPrompt", (handlers, payload) => handlers.onAutofillPrompt(...unwrapPageEvent("onAutofillPrompt", payload))),
    listen("onStatus", (handlers, payload) => handlers.onStatus(...unwrapPageEvent("onStatus", payload))),
    listen("onCrashed", (handlers, payload) => handlers.onCrashed(...unwrapPageEvent("onCrashed", payload))),
    listen("onUnresponsive", (handlers, payload) => handlers.onUnresponsive(...unwrapPageEvent("onUnresponsive", payload))),
    listen("onResponsive", (handlers, payload) => handlers.onResponsive(...unwrapPageEvent("onResponsive", payload))),
    listen("onFullscreen", (handlers, payload) => handlers.onFullscreen(...unwrapPageEvent("onFullscreen", payload))),
    listen("onMediaAccess", (handlers, payload) => handlers.onMediaAccess(...unwrapPageEvent("onMediaAccess", payload))),
    listen("onSecurity", (handlers, payload) => handlers.onSecurity(...unwrapPageEvent("onSecurity", payload))),
    listen("onContentBlocked", (handlers, payload) => handlers.onContentBlocked(...unwrapPageEvent("onContentBlocked", payload))),
    listen("onDiscarded", (handlers, payload) => handlers.onDiscarded(...unwrapPageEvent("onDiscarded", payload))),
    listen("onPageMessage", (handlers, payload) => handlers.onPageMessage(...unwrapPageEvent("onPageMessage", payload))),
  ];
  let stopped = false;
  void pool.livePages?.().then((live) => {
    if (stopped) return;
    for (const page of live) {
      if (pooled.has(page.tabId)) continue;
      const identity = pageIdentity(page);
      if (!identity) continue;
      pageCreated(pool, page.engine, -1, identity, page.contextRevision);
      const { ready, navigation } = page;
      if (ready) withCurrentPage(identity, "onReady", (handlers) => handlers.onReady(...unwrapPageEvent("onReady", ready)));
      if (navigation) withCurrentPage(identity, "onNavigationChange", (handlers) =>
        handlers.onNavigationChange(...unwrapPageEvent("onNavigationChange", navigation as ViewEventPayload<"onNavigationChange">)));
    }
  });
  return () => {
    stopped = true;
    for (const subscription of subscriptions) subscription.remove();
    for (const tabId of [...pooled.keys()]) pageGone(tabId);
  };
}
