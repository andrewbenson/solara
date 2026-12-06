import { nativeOwnsWorkspace } from "../store/nativeStore";
import { faviconsFor, fetchFavicon, onHistoryChanged } from "@solara/solaracore";
import * as settings from "@solara/settings";
import { iconTheme, type IconTheme } from "@solara/shell";
import { useEffect, useState } from "react";
import { create } from "zustand";
import { pageOf, patchPage } from "../components/layout/pageState";
import { unstable_batchedUpdates as batchStoreUpdates } from "react-native";
import type { Tab } from "../store/types";
import { engineProfile, isIncognitoProfile } from "../store/model";
import { DEFAULT_PROFILE_ID } from "../store/settings";
import { engineProfileLoaded, onLoadedProfilesChanged } from "./lazyProfiles";
import { webviews } from "./webviews";

type Icons = {
  pages: Record<string, string | null>;
  srcs: Record<string, string>;
};

const EMPTY: Icons = { pages: {}, srcs: {} };
const MAX_ICONS = 3000;
const LOOKUP_DELAY_MS = 16;
const LOOKUP_BATCH = 200;

type Favicons = {
  profiles: Record<string, Icons>;
  themes: Record<string, IconTheme | null>;
};

export const useFavicons = create<Favicons>(() => ({ profiles: {}, themes: {} }));

const cacheKey = (profileId: string) => (isIncognitoProfile(profileId) ? profileId : engineProfile(profileId));
export const pageKey = (url: string) => url.replace(/#.*$/, "");
const siteOf = (url: string) => /^[a-z][\w+.-]*:\/\/[^/?#]*/i.exec(url)?.[0].toLowerCase() ?? "";
export const faviconOutlived = (iconPage: string | null, url: string) => !!iconPage && !!url && siteOf(iconPage) !== siteOf(url);

export function adoptIconPage(tabId: string, url?: string) {
  if (pageOf(tabId).iconPage === null) noteIconPage(tabId, url);
}

export function noteIconPage(tabId: string, url?: string) {
  patchPage(tabId, { iconPage: url || null });
}

export function shouldDropFavicon(tab: Pick<Tab, "id" | "favicon"> | undefined, url: string, isLoading: boolean) {
  return !isLoading && !!tab?.favicon && faviconOutlived(pageOf(tab.id).iconPage, url);
}

type Change = (f: Favicons) => Favicons;
const FLUSH_MS = 16;
const changes: Change[] = [];
let flushTimer: ReturnType<typeof setTimeout> | undefined;

function queue(change: Change, now = false) {
  changes.push(change);
  if (now) flush();
  else flushTimer ??= setTimeout(flush, FLUSH_MS);
}

function flush() {
  clearTimeout(flushTimer);
  flushTimer = undefined;
  const all = changes.splice(0);
  if (all.length) batchStoreUpdates(() => useFavicons.setState((f) => all.reduce((s, change) => change(s), f)));
}

function update(key: string, change: (icons: Icons) => Icons, now = false) {
  queue((f) => {
    const before = f.profiles[key] ?? EMPTY;
    const after = change(before);
    return after === before ? f : { ...f, profiles: { ...f.profiles, [key]: after } };
  }, now);
}

const capped = <T,>(map: Record<string, T>, key: string, value: T): Record<string, T> =>
  Object.keys(map).length >= MAX_ICONS ? { [key]: value } : { ...map, [key]: value };

let watching = false;
let touched: Set<string> | null = new Set();
const touch = (page: string) => void (watching && touched?.add(page));
const touchAll = () => void (touched = null);

const queued = new Map<string, Set<string>>();
const writes = new Map<string, number>();
let lookupsInFlight = 0;
const wrote = (key: string, page: string) => void (lookupsInFlight && writes.set(`${key}|${page}`, (writes.get(`${key}|${page}`) ?? 0) + 1));
const asked = new Set<string>();
let lookupTimer: ReturnType<typeof setTimeout> | undefined;

function ask(key: string, page: string) {
  if (!engineProfileLoaded(key) || isIncognitoProfile(key) || asked.has(`${key}|${page}`)) return;
  asked.add(`${key}|${page}`);
  if (!queued.has(key)) queued.set(key, new Set());
  queued.get(key)!.add(page);
  lookupTimer ??= setTimeout(lookUp, LOOKUP_DELAY_MS);
}

function lookUp() {
  lookupTimer = undefined;
  const batches = [...queued];
  queued.clear();
  for (const [key, pages] of batches) {
    const all = [...pages];
    for (let i = 0; i < all.length; i += LOOKUP_BATCH) lookUpPages(key, all.slice(i, i + LOOKUP_BATCH));
  }
}

function lookUpPages(key: string, list: string[]) {
  if (!engineProfileLoaded(key)) {
    for (const page of list) asked.delete(`${key}|${page}`);
    return;
  }
  const started = list.map((page) => writes.get(`${key}|${page}`));
  lookupsInFlight++;
  void faviconsFor(key, list)
    .then((found) =>
      update(key, (icons) => {
        let next: Record<string, string | null> | undefined;
        for (const [i, page] of list.entries()) {
          if (writes.get(`${key}|${page}`) !== started[i]) continue;
          const uri = found.pages.get(page)?.uri ?? null;
          if (icons.pages[page] === uri) continue;
          next ??= { ...icons.pages };
          next[page] = uri;
          touch(page);
        }
        return next ? { ...icons, pages: next } : icons;
      }, true),
    )
    .catch((error) => {
      for (const page of list) asked.delete(`${key}|${page}`);
      console.warn("[favicons] lookup failed", error);
    })
    .finally(() => {
      if (--lookupsInFlight === 0) writes.clear();
    });
}

const inflight = new Map<string, Promise<string | null>>();

export function noteFavicon(tab: Pick<Tab, "id" | "url" | "profileId">, src: string) {
  if (!tab.url || !src || isIncognitoProfile(tab.profileId)) return;
  const key = cacheKey(tab.profileId);
  const page = pageKey(tab.url);
  const known = useFavicons.getState().profiles[key]?.srcs[src];
  if (known) return remember(key, page, src, known);
  const handle = webviews.get(tab.id);
  if (!handle) return;
  const id = `${key}|${src}`;
  let pending = inflight.get(id);
  if (!pending) {
    pending = handle
      .downloadFavicon(src)
      .then((image) => image?.uri ?? null)
      .catch(() => null);
    inflight.set(id, pending);
    void pending.finally(() => inflight.delete(id));
  }
  void pending.then((uri) => uri && remember(key, page, src, uri));
}

function remember(key: string, page: string, src: string, uri: string) {
  const icons = changes.length ? undefined : useFavicons.getState().profiles[key];
  if (icons && icons.pages[page] === uri && icons.srcs[src] === uri) return;
  wrote(key, page);
  update(key, (icons) => {
    const previous = icons.pages[page];
    if (previous === uri && icons.srcs[src] === uri) return icons;
    const startsOver = Object.keys(icons.pages).length >= MAX_ICONS;
    if (startsOver) touchAll();
    else touch(page);
    const pages = startsOver ? { [page]: uri } : { ...icons.pages, [page]: uri };
    return { pages, srcs: icons.srcs[src] === uri ? icons.srcs : capped(icons.srcs, src, uri) };
  });
}

export type KnownFavicon = { page: string; icon: string; png: string };

export function adoptFaviconCache(profileId: string, known: KnownFavicon[]): Map<string, KnownFavicon> | null {
  if (isIncognitoProfile(profileId) || !known.length) return null;
  const key = cacheKey(profileId);
  const found = new Map(known.map((f) => [pageKey(f.page), f]));
  for (const page of found.keys()) wrote(key, page);
  update(key, (icons) => {
    const fresh = [...found].filter(([page]) => !icons.pages[page]);
    if (!fresh.length) return icons;
    const startsOver = Object.keys(icons.pages).length + fresh.length > MAX_ICONS;
    if (startsOver) touchAll();
    const pages: Record<string, string | null> = startsOver ? {} : { ...icons.pages };
    for (const [page, f] of fresh) {
      pages[page] = `data:image/png;base64,${f.png}`;
      touch(page);
    }
    return { ...icons, pages };
  }, true);
  return found;
}

const failedFetches = new Set<string>();

function fetchMissing(profileId: string, url: string, src: string) {
  const key = cacheKey(profileId);
  if (!engineProfileLoaded(key) || isIncognitoProfile(profileId) || !/^https?:/i.test(src)) return;
  const id = `${key}|${src}`;
  if (inflight.has(id) || failedFetches.has(id)) return;
  const pending = fetchFavicon(src, key)
    .then(async (image) => {
      const uri = image?.uri ?? null;
      if (uri?.startsWith("data:image/png;base64,")) await settings.nativeStoreFavicon(key, pageKey(url), src, uri.slice(22)).catch(() => null);
      return uri;
    })
    .catch(() => null);
  inflight.set(id, pending);
  void pending.then((uri) => {
    inflight.delete(id);
    if (uri) remember(key, pageKey(url), src, uri);
    else failedFetches.add(id);
  });
}

export function faviconFailed(profileId: string, uri: string) {
  update(cacheKey(profileId), (icons) => {
    if (!Object.values(icons.pages).includes(uri) && !Object.values(icons.srcs).includes(uri)) return icons;
    touchAll();
    return {
      pages: Object.fromEntries(Object.entries(icons.pages).map(([page, u]) => [page, u === uri ? null : u])),
      srcs: Object.fromEntries(Object.entries(icons.srcs).filter(([, u]) => u !== uri)),
    };
  });
}

export type ResolvedFavicon = { uri: string; profileId: string };

function lookupIn(key: string, url: string, src: string | null | undefined): string | undefined {
  const icons = useFavicons.getState().profiles[key];
  if (!icons) return undefined;
  const page = pageKey(url);
  return (src ? icons.srcs[src] : undefined) ?? icons.pages[page] ?? undefined;
}

function lookupScope(profileId?: string): string {
  return profileId ?? DEFAULT_PROFILE_ID;
}

export function resolveFavicon(url: string, src?: string | null, profileId?: string): ResolvedFavicon | null {
  if (!url) return null;
  const id = lookupScope(profileId);
  const uri = isIncognitoProfile(id) ? undefined : lookupIn(cacheKey(id), url, src);
  return uri ? { uri, profileId: id } : null;
}

function answered(url: string, profileId?: string): boolean {
  const { profiles } = useFavicons.getState();
  const page = pageKey(url);
  const id = lookupScope(profileId);
  return isIncognitoProfile(id) || profiles[cacheKey(id)]?.pages[page] !== undefined;
}

type Watcher = { url: string; src?: string | null; profileId?: string; known?: boolean };
const watchers = new Map<string, Set<Watcher>>();

function check(w: Watcher) {
  const known = answered(w.url, w.profileId);
  if (known === w.known) return;
  w.known = known;
  if (!known) ask(cacheKey(lookupScope(w.profileId)), pageKey(w.url));
  else if (w.src && w.profileId && !resolveFavicon(w.url, w.src, w.profileId)) fetchMissing(w.profileId, w.url, w.src);
}

function onFavicons(f: Favicons, prev: Favicons) {
  const pages = touched;
  touched = new Set();
  if (f.profiles === prev.profiles) return;
  for (const page of pages ?? [...watchers.keys()]) for (const w of [...(watchers.get(page) ?? [])]) check(w);
}

function watch(w: Watcher) {
  if (!watching) {
    watching = true;
    useFavicons.subscribe(onFavicons);
  }
  const page = pageKey(w.url);
  let set = watchers.get(page);
  if (!set) watchers.set(page, (set = new Set()));
  set.add(w);
  check(w);
  return () => {
    set.delete(w);
    if (!set.size && watchers.get(page) === set) watchers.delete(page);
  };
}

export function useFavicon(url: string, src?: string | null, profileId?: string, dark?: boolean): ResolvedFavicon | null {
  const owned = nativeOwnsWorkspace() && dark !== undefined;
  const scope = profileId ?? DEFAULT_PROFILE_ID;
  const request = JSON.stringify([url, src, scope, dark]);
  const [native, setNative] = useState<{ request: string; uri: string } | null>(null);
  useEffect(() => {
    if (!owned || !url) return;
    let generation = 0;
    const refresh = () => {
      const ticket = ++generation;
      void settings.nativeFaviconURI?.(url, src ?? null, scope, dark)?.then((uri) => {
        if (generation === ticket) setNative(uri ? { request, uri } : null);
      }).catch(() => {});
    };
    const subscription = settings.onNativeFaviconInvalidated?.(refresh);
    refresh();
    return () => {
      generation++;
      subscription?.remove();
    };
  }, [owned, url, src, scope, dark, request]);
  const key = useFavicons(() => {
    const found = owned && isIncognitoProfile(scope) ? null : resolveFavicon(url, src, owned ? scope : profileId);
    return found ? `${found.profileId} ${found.uri}` : null;
  });
  const missing = !owned && !!url && !key;
  useEffect(() => (missing ? watch({ url, src, profileId }) : undefined), [missing, profileId, url, src]);
  const split = key?.indexOf(" ") ?? -1;
  if (owned && native?.request === request) return { profileId: scope, uri: native.uri };
  return key ? { profileId: key.slice(0, split), uri: key.slice(split + 1) } : null;
}

const theming = new Set<string>();

export function useFaviconTheme(url: string, src?: string | null, profileId?: string, resolvedURI?: string | null): IconTheme | null | undefined {
  const uri = useFavicons(() => resolvedURI === undefined ? resolveFavicon(url, src, profileId)?.uri ?? null : resolvedURI);
  const theme = useFavicons((f) => (uri ? f.themes[uri] : undefined));
  const pending = !!uri && theme === undefined;
  useEffect(() => {
    if (!pending || !uri || theming.has(uri)) return;
    theming.add(uri);
    void iconTheme({ uri })
      .catch(() => null)
      .then((found) => queue((f) => (f.themes[uri] === (found ?? null) ? f : { ...f, themes: capped(f.themes, uri, found ?? null) })))
      .finally(() => theming.delete(uri));
  }, [pending, uri]);
  return theme;
}

function forget(key: string) {
  for (const id of [...asked]) if (id.startsWith(`${key}|`)) asked.delete(id);
  touchAll();
  update(key, () => EMPTY, true);
}

export function startFavicons() {
  if (nativeOwnsWorkspace()) return () => {};
  const stopLoads = onLoadedProfilesChanged(() => {
    for (const set of watchers.values()) for (const watcher of set) { watcher.known = undefined; check(watcher); }
  });
  const history = onHistoryChanged((change) => {
    if (change.kind !== "deleted") return;
    if (change.all) return forget(change.profile);
    const gone = new Set(change.urls.map(pageKey));
    const key = change.profile;
    for (const page of gone) asked.delete(`${key}|${page}`);
    update(key, (icons) => {
      if (!Object.keys(icons.pages).some((page) => gone.has(page))) return icons;
      for (const page of gone) touch(page);
      return { ...icons, pages: Object.fromEntries(Object.entries(icons.pages).filter(([page]) => !gone.has(page))) };
    });
  });
  return () => {
    history.remove();
    stopLoads();
  };
}
