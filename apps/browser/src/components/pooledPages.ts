import { pooledWebViewHandle, unwrapPageEvent, type PageEngine, type ViewEventPayload } from "@solara/solaracore";
import { isPageCurrent } from "@solara/store";
import type { PooledPageIdentity, PooledPresentationName, TabPool } from "@solara/settings";
import { holdModuleEvent } from "../lib/nativeEvents";
import { notePooledPage, webviewRef } from "../lib/webviews";
import { clearTransientPageFacts, newPageSession, observePageIdentity, pageEventHandlers, releasePageSession, type PageEventHandlers, type PageSession } from "./pageEvents";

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

function pageCreated(pool: TabPool, engine: PageEngine, seq: number, identity: PooledPageIdentity) {
  const { tabId, registrationGeneration, sessionGeneration } = identity;
  if (!isPageCurrent(identity)) return;
  const existing = pooled.get(tabId)?.session;
  const previous = existing?.identity;
  if (existing && previous?.sessionGeneration === sessionGeneration && previous.registrationGeneration === registrationGeneration) {
    observePageIdentity(existing, identity);
    return;
  }
  pageGone(tabId);
  if (previous) clearTransientPageFacts(tabId);
  const session = newPageSession(tabId, engine, seq < 0 ? null : { seq });
  if (!observePageIdentity(session, identity)) return;
  const register = webviewRef(tabId);
  register(pooledWebViewHandle((method, args) => pool.pageCall(tabId, method, args, registrationGeneration)));
  notePooledPage(tabId, true);
  pooled.set(tabId, { session, handlers: pageEventHandlers(session, { identityChecked: true }), register });
}

function pageGone(tabId: string) {
  const page = pooled.get(tabId);
  if (!page) return;
  pooled.delete(tabId);
  notePooledPage(tabId, false);
  page.register(null);
  releasePageSession(page.session);
}

function withCurrentPage(identity: PooledPageIdentity, name: PooledPresentationName, callback: (handlers: PageEventHandlers) => void, eventSeq?: number) {
  const page = pooled.get(identity.tabId);
  if (!page) return;
  const navigationEventSeq = name === "onNavigationChange" ? eventSeq : undefined;
  if (name === "onNavigationChange" && !Number.isSafeInteger(navigationEventSeq)) return;
  holdModuleEvent(`top${name.slice(2)}`, () => {
    const current = page.session.identity;
    if (pooled.get(identity.tabId) === page && current?.sessionGeneration === identity.sessionGeneration
      && current.registrationGeneration === identity.registrationGeneration && isPageCurrent(identity, navigationEventSeq)) callback(page.handlers);
  });
}

export function startPooledPages(pool: TabPool) {
  const listen = <K extends PooledPresentationName>(name: K, present: (handlers: PageEventHandlers, payload: ViewEventPayload<K>) => void) =>
    pool.addListener(name, (event) => {
      const identity = pageIdentity(event);
      if (identity) withCurrentPage(identity, name, (handlers) => present(handlers, event.payload as ViewEventPayload<K>), event.eventSeq);
    });
  const subscriptions = [
    pool.addListener("onPageCreated", (event) => {
      const identity = pageIdentity(event);
      if (identity) pageCreated(pool, event.payload.engine, event.payload.seq, identity);
    }),
    pool.addListener("onPageGone", (event) => {
      const identity = pageIdentity(event);
      if (!identity) return;
      const current = pooled.get(identity.tabId)?.session.identity;
      if (current?.sessionGeneration === identity.sessionGeneration && current.registrationGeneration === identity.registrationGeneration)
        pageGone(identity.tabId);
    }),
    listen("onReady", (handlers, payload) => handlers.onReady(...unwrapPageEvent("onReady", payload))),
    listen("onNavigationChange", (handlers, payload) => handlers.onNavigationChange(...unwrapPageEvent("onNavigationChange", payload))),
    listen("onDownloadNavigation", (handlers, payload) => handlers.onDownloadNavigation(...unwrapPageEvent("onDownloadNavigation", payload))),
    listen("onLoadError", (handlers, payload) => handlers.onLoadError(...unwrapPageEvent("onLoadError", payload))),
    listen("onMedia", (handlers, payload) => handlers.onMedia(...unwrapPageEvent("onMedia", payload))),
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
      pageCreated(pool, page.engine, -1, identity);
      const { ready, navigation } = page;
      if (ready) withCurrentPage(identity, "onReady", (handlers) => handlers.onReady(...unwrapPageEvent("onReady", ready)));
      if (navigation) {
        const report = navigation as ViewEventPayload<"onNavigationChange"> & { eventSeq?: number };
        withCurrentPage(identity, "onNavigationChange", (handlers) =>
          handlers.onNavigationChange(...unwrapPageEvent("onNavigationChange", report)), report.eventSeq);
      }
    }
  });
  return () => {
    stopped = true;
    for (const subscription of subscriptions) subscription.remove();
    for (const tabId of [...pooled.keys()]) pageGone(tabId);
  };
}
