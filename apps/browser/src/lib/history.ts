import { onHistoryChanged, queryHistory, watchHistory, type EngineHistoryEntry, type HistoryChange } from "@solara/solaracore";
import { historyMigrationStatus, onHistoryMigrationEvaluated, startNativeHistoryCatalog } from "@solara/settings";
import { watchWorkspaceProjection } from "@solara/store";
import { nativeOwnsWorkspace } from "../store/nativeStore";
import { readWorkspace } from "../store/workspaceReads";
import type { BrowserState } from "../store/workspaceTypes";
import { engineProfileLoaded, onLoadedProfilesChanged, refreshLoadedProfiles } from "./lazyProfiles";
import { MAX_HISTORY, MAX_VISIT_TIMES } from "../store/history";
import { engineProfile, isIncognitoProfile } from "../store/model";
import type { HistoryEntry } from "../store/types";

const store = () => ({ ...readWorkspace("profiles"), ...historyView });
let historyView = {
  history: {} as BrowserState["history"],
  historyReady: {} as BrowserState["historyReady"],
  historyFloor: {} as BrowserState["historyFloor"],
};
const readinessListeners = new Set<() => void>();

export const readSyncHistory = () => historyView;
export function onSyncHistoryReady(listener: () => void) {
  readinessListeners.add(listener);
  return () => { readinessListeners.delete(listener); };
}

export function updateSyncHistory(patch: Partial<typeof historyView>) {
  const readinessChanged = patch.historyReady && patch.historyReady !== historyView.historyReady;
  historyView = { ...historyView, ...patch };
  if (readinessChanged) for (const listener of [...readinessListeners]) listener();
}

const shownInHistory = (url: string) => /^(https?|file):/i.test(url);

const toEntry = (e: EngineHistoryEntry): HistoryEntry => ({
  url: e.url,
  title: e.title,
  favicon: null,
  visits: e.visits,
  lastVisit: e.visitTimes.length ? e.visitTimes[e.visitTimes.length - 1]! : 0,
  visitTimes: e.visitTimes,
});

const engineProfiles = (s: Pick<BrowserState, "profiles">) =>
  [...new Set(Object.keys(s.profiles).filter((id) => !isIncognitoProfile(id)).map(engineProfile))];

const profilesUsing = (s: Pick<BrowserState, "profiles">, engine: string) =>
  Object.keys(s.profiles).filter((id) => !isIncognitoProfile(id) && engineProfile(id) === engine);

function viewOf(engine: string): HistoryEntry[] {
  const s = store();
  for (const id of profilesUsing(s, engine)) if (s.history[id]) return s.history[id]!;
  return [];
}

let readyEngines = new Set<string>();

function sameHistory(current: HistoryEntry[] | undefined, list: HistoryEntry[]): boolean {
  return current === list || !!current && current.length === list.length && list.every((entry, index) => {
    const previous = current[index]!;
    return previous.url === entry.url && previous.title === entry.title && previous.favicon === entry.favicon && previous.visits === entry.visits && previous.lastVisit === entry.lastVisit &&
      (previous.visitTimes === entry.visitTimes || !!previous.visitTimes && !!entry.visitTimes && previous.visitTimes.length === entry.visitTimes.length && previous.visitTimes.every((at, visit) => at === entry.visitTimes![visit]));
  });
}

function setView(engine: string, list: HistoryEntry[], floor?: number, evictedUpTo = -Infinity) {
  const patch = viewPatch(store(), engine, list, floor, evictedUpTo);
  if (Object.keys(patch).length) updateSyncHistory(patch);
}

function viewPatch(s: ReturnType<typeof store>, engine: string, list: HistoryEntry[], floor: number | undefined, evictedUpTo: number) {
  const ids = profilesUsing(s, engine);
  const was = ids.map((id) => s.historyFloor[id] ?? -Infinity).reduce((a, b) => Math.max(a, b), -Infinity);
  const full = list.length >= MAX_HISTORY ? list[list.length - 1]!.lastVisit : -Infinity;
  const next = Math.max(floor ?? was, full, evictedUpTo);
  const ready = readyEngines.has(engine);
  const sameList = ids.every((id) => sameHistory(s.history[id], list));
  const sameFloor = ids.every((id) => (s.historyFloor[id] ?? -Infinity) === next);
  const sameReady = ids.every((id) => !!s.historyReady[id] === ready);
  if (sameList && sameFloor && sameReady) return {};
  let historyReady = s.historyReady;
  if (!sameReady) {
    historyReady = { ...historyReady };
    for (const id of ids) {
      if (ready) historyReady[id] = true;
      else delete historyReady[id];
    }
  }
  return {
    ...(sameList ? {} : { history: { ...s.history, ...Object.fromEntries(ids.map((id) => [id, list])) } }),
    ...(sameFloor ? {} : { historyFloor: { ...s.historyFloor, ...Object.fromEntries(ids.map((id) => [id, next])) } }),
    ...(sameReady ? {} : { historyReady }),
  };
}

function needsHistoryRefresh(list: HistoryEntry[], change: HistoryChange): boolean {
  if (change.kind === "deleted") return change.all;
  if (change.kind !== "modified") return false;
  if (change.rows.length === 0) return true;
  const known = new Set(list.map((row) => row.url));
  return change.rows.some((row) => shownInHistory(row.url) && !known.has(row.url));
}

const byLastVisit = (a: HistoryEntry, b: HistoryEntry) => b.lastVisit - a.lastVisit;

function capFloor(list: HistoryEntry[]): number {
  const last = list.length >= MAX_HISTORY ? list[list.length - 1]!.lastVisit : -Infinity;
  return Number.isFinite(last) ? last : -Infinity;
}

export function applyHistoryChange(list: HistoryEntry[], change: Exclude<HistoryChange, { kind: "deleted"; all: true }>): HistoryEntry[] {
  switch (change.kind) {
    case "visit": {
      if (!shownInHistory(change.url)) return list;
      const oldAt = list.findIndex((h) => h.url === change.url);
      const old = oldAt < 0 ? undefined : list[oldAt];
      if (old?.visitTimes?.includes(change.at)) return list;
      const times = [...(old?.visitTimes ?? []), change.at].sort((a, b) => a - b).slice(-MAX_VISIT_TIMES);
      const entry: HistoryEntry = {
        url: change.url,
        title: change.title || old?.title || "",
        favicon: null,
        visits: Math.max(change.visits, 1),
        lastVisit: times[times.length - 1]!,
        visitTimes: times,
      };
      const next = list.slice();
      if (old) next.splice(oldAt, 1);
      const at = next.findIndex((h) => h.lastVisit <= entry.lastVisit);
      if (at < 0) next.push(entry);
      else next.splice(at, 0, entry);
      if (next.length > MAX_HISTORY) next.length = MAX_HISTORY;
      return next;
    }
    case "modified": {
      let next: HistoryEntry[] | null = null;
      for (const row of new Map(change.rows.map((r) => [r.url, r])).values()) {
        const at = list.findIndex((h) => h.url === row.url);
        const h = at < 0 ? undefined : list[at];
        if (!h || ((row.title === h.title || !row.title) && row.visits === h.visits)) continue;
        next ??= list.slice();
        next[at] = { ...h, title: row.title || h.title, visits: row.visits };
      }
      return next ?? list;
    }
    case "deleted": {
      const gone = new Set(change.urls);
      const next = list.filter((h) => !gone.has(h.url));
      return next.length === list.length ? list : next;
    }
  }
}

type Load = { running: Promise<void>; again: boolean; queued: HistoryChange[] };
const loads = new Map<string, Load>();
const loaded = new Set<string>();

function withRowsAddedDuringTheRead(list: HistoryEntry[], shownBefore: Set<string>, shownNow: HistoryEntry[], queued: HistoryChange[]): { list: HistoryEntry[]; evictedUpTo: number } {
  const listed = new Set(list.map((h) => h.url));
  let added = shownNow.filter((h) => !shownBefore.has(h.url) && !listed.has(h.url));
  let evictedUpTo = capFloor(added);
  for (const change of queued) {
    if (!added.length || (change.kind === "deleted" && change.all)) continue;
    added = applyHistoryChange(added, change);
    evictedUpTo = Math.max(evictedUpTo, capFloor(added));
  }
  added = added.filter((h) => !listed.has(h.url));
  return { list: added.length ? [...list, ...added].sort(byLastVisit).slice(0, MAX_HISTORY) : list, evictedUpTo };
}

function load(engine: string): Promise<void> {
  const running = loads.get(engine);
  if (running) {
    running.again = true;
    return running.running;
  }
  const state: Load = { running: Promise.resolve(), again: false, queued: [] };
  loads.set(engine, state);
  state.running = (async () => {
    try {
      do {
        state.again = false;
        state.queued = [];
        await watchHistory(engine);
        if (loads.get(engine) !== state) return;
        const shownBefore = new Set(viewOf(engine).map((h) => h.url));
        const read = await queryHistory(engine, MAX_HISTORY, MAX_VISIT_TIMES);
        if (loads.get(engine) !== state) return;
        const floor = read.length >= MAX_HISTORY ? Math.min(...read.map((e) => e.visitTimes.at(-1) ?? 0)) : -Infinity;
        let list = read.filter((e) => shownInHistory(e.url)).map(toEntry).sort(byLastVisit);
        let evictedUpTo = -Infinity;
        for (const change of state.queued) {
          if (change.kind === "deleted" && change.all) continue;
          list = applyHistoryChange(list, change);
          evictedUpTo = Math.max(evictedUpTo, capFloor(list));
        }
        if (state.queued.some((c) => c.kind === "deleted" && c.all)) state.again = true;
        else {
          const merged = withRowsAddedDuringTheRead(list, shownBefore, viewOf(engine), state.queued);
          list = merged.list;
          evictedUpTo = Math.max(evictedUpTo, merged.evictedUpTo);
          if (state.queued.some((c) => needsHistoryRefresh(list, c))) state.again = true;
        }
        setView(engine, list, floor, evictedUpTo);
        loaded.add(engine);
      } while (state.again);
    } catch (error) {
      if (loads.get(engine) === state) console.warn(`[history] couldn't read ${engine || "the default profile"}'s history`, error);
    } finally {
      if (loads.get(engine) === state) loads.delete(engine);
    }
  })();
  return state.running;
}

let pending: HistoryChange[] = [];

function changed(change: HistoryChange) {
  if (!pending.length) queueMicrotask(applyPending);
  pending.push(change);
}

function applyPending() {
  const changes = pending;
  pending = [];
  const views = new Map<string, HistoryEntry[]>();
  const evicted = new Map<string, number>();
  const show = () => {
    for (const [engine, list] of views) setView(engine, list, undefined, evicted.get(engine));
    views.clear();
    evicted.clear();
  };
  for (const change of changes) {
    const engine = change.profile;
    const running = loads.get(engine);
    if (running) {
      running.queued.push(change);
      continue;
    }
    if (!loaded.has(engine)) continue;
    if (needsHistoryRefresh(views.get(engine) ?? viewOf(engine), change)) {
      show();
      void load(engine);
      continue;
    }
    const next = applyHistoryChange(views.get(engine) ?? viewOf(engine), change);
    views.set(engine, next);
    evicted.set(engine, Math.max(evicted.get(engine) ?? -Infinity, capFloor(next)));
  }
  show();
}

export function startHistory() {
  const events = onHistoryChanged(changed);
  let evaluated = new Set<string>();
  let stopped = false;
  let request = 0;
  const loadAll = (s: Pick<BrowserState, "profiles">) => {
    if (!evaluated.size) return;
    const engines = engineProfiles(s);
    void startNativeHistoryCatalog(engines);
    for (const engine of engines.filter(engineProfileLoaded)) {
      if (evaluated.has(engine) && !loaded.has(engine) && !loads.has(engine)) void load(engine);
    }
  };
  const refresh = async () => {
    const ticket = ++request;
    const status = await historyMigrationStatus();
    if (!status || stopped || ticket !== request) return;
    const previous = readyEngines;
    readyEngines = new Set(status.ready);
    evaluated = new Set(status.evaluated);
    for (const engine of loaded) {
      if (readyEngines.has(engine) && !previous.has(engine)) void load(engine);
      else if (!readyEngines.has(engine) && previous.has(engine)) setView(engine, viewOf(engine));
    }
    loadAll(store());
  };
  const update = () => void refresh().catch((error) => console.warn("[history] migration status unavailable", error));
  const migration = onHistoryMigrationEvaluated(update);
  update();
  void refreshLoadedProfiles().then(() => { if (!stopped) loadAll(store()); });
  const stopLoads = onLoadedProfilesChanged(() => loadAll(store()));
  let prev = store();
  const stop = watchWorkspaceProjection(({ profiles, retiredProfiles = [], orphanedEngines = [], reset }) => {
    if (reset) {
      request++;
      pending = [];
      loads.clear();
      loaded.clear();
      readyEngines.clear();
      evaluated.clear();
      updateSyncHistory({ history: {}, historyReady: {}, historyFloor: {} });
      prev = store();
      if (nativeOwnsWorkspace()) update();
      return;
    }
    if (!profiles) return;
    const s = store();
    const retired = new Set(retiredProfiles);
    for (const engine of orphanedEngines) {
      loads.delete(engine);
      loaded.delete(engine);
    }
    for (const [id, profile] of Object.entries(prev.profiles)) {
      const next = s.profiles[id];
      const engine = (profile.dataId ?? profile.id) === "default" ? "" : profile.dataId ?? profile.id;
      if (!next || next.createdAt !== profile.createdAt || next.dataId !== profile.dataId || orphanedEngines.includes(engine)) retired.add(id);
    }
    if (retired.size) {
      updateSyncHistory(Object.fromEntries(Object.entries(historyView).map(([key, entries]) =>
        [key, Object.fromEntries(Object.entries(entries).filter(([id]) => !retired.has(id)))])));
    }
    loadAll(s);
    for (const id of Object.keys(s.profiles)) {
      if ((prev.profiles[id] && !retired.has(id)) || isIncognitoProfile(id)) continue;
      const engine = engineProfile(id);
      if (loaded.has(engine)) setView(engine, viewOf(engine));
    }
    prev = s;
  });
  return () => {
    stopped = true;
    migration?.remove();
    events.remove();
    stop();
    stopLoads();
    pending = [];
    loads.clear();
    loaded.clear();
    readyEngines.clear();
    updateSyncHistory({ history: {}, historyReady: {}, historyFloor: {} });
  };
}

export const reloadHistory = async () => {
  await refreshLoadedProfiles();
  return Promise.all(engineProfiles(store()).filter(engineProfileLoaded).map(load));
};
