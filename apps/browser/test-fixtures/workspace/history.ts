import { nativeDeleteHistoryUrls, nativeImportHistoryRows } from "@solara/settings";
import type { StateCreator } from "zustand";
import type { BrowserState } from "./legacyWorkspace";
import { engineProfile, isIncognitoProfile } from "./model";
import type { HistoryEntry } from "./types";
import { refuseSafeHistoryDeletion } from "./safeLibraryEdits";

export type HistorySlice = {
  history: Record<string, HistoryEntry[]>;
  historyReady: Record<string, true>;
  historyFloor: Record<string, number>;

  removeHistory(profileId: string, urls: string[]): void;
  clearHistory(profileId: string, since?: number): void;
  importHistory(profileId: string, entries: Omit<HistoryEntry, "favicon">[], onPending?: (pending: Promise<unknown>) => void): number;
  adoptImportedHistory(profileId: string, entries: Omit<HistoryEntry, "favicon">[]): number;
};

export const MAX_HISTORY = 5000;
export const MAX_VISIT_TIMES = 50;

function capFloor(list: { lastVisit: number }[]): number {
  const last = list.length >= MAX_HISTORY ? list[list.length - 1]!.lastVisit : -Infinity;
  return Number.isFinite(last) ? last : -Infinity;
}

export function floorAfterCap(floors: Record<string, number>, profileId: string, list: { lastVisit: number }[]): Record<string, number> {
  const cap = capFloor(list);
  if (cap === -Infinity) return floors;
  const was = floors[profileId];
  const floor = was !== undefined && Number.isFinite(was) ? Math.max(was, cap) : cap;
  return floor === was ? floors : { ...floors, [profileId]: floor };
}

function withoutVisitsSince(entry: HistoryEntry, since: number): HistoryEntry | null {
  if (entry.lastVisit < since) return entry;
  const times = entry.visitTimes?.length ? entry.visitTimes : [entry.lastVisit];
  const kept = times.filter((t) => t < since);
  if (!kept.length) return null;
  return { ...entry, visits: entry.visits - (times.length - kept.length), lastVisit: kept[kept.length - 1]!, visitTimes: kept };
}

const failed = (what: string) => (error: unknown) => console.warn(`[history] ${what}`, error);

const importable = (entries: Omit<HistoryEntry, "favicon">[]) => entries.filter((e) => /^(https?|file):/.test(e.url));

function adoptRows(set: Parameters<StateCreator<BrowserState, [], [], HistorySlice>>[0], profileId: string, entries: Omit<HistoryEntry, "favicon">[]): number {
  if (isIncognitoProfile(profileId)) return 0;
  const rows = importable(entries);
  let added = 0;
  set((s) => {
    const byUrl = new Map((s.history[profileId] ?? []).map((h) => [h.url, h]));
    for (const e of rows) {
      const existing = byUrl.get(e.url);
      if (existing) continue;
      added++;
      byUrl.set(e.url, { url: e.url, title: e.title, favicon: null, visits: Math.max(1, e.visits), lastVisit: e.lastVisit, visitTimes: [e.lastVisit] });
    }
    const merged = [...byUrl.values()].sort((a, b) => b.lastVisit - a.lastVisit).slice(0, MAX_HISTORY);
    return { history: { ...s.history, [profileId]: merged }, historyFloor: floorAfterCap(s.historyFloor, profileId, merged) };
  });
  return added;
}

export const createHistorySlice: StateCreator<BrowserState, [], [], HistorySlice> = (set) => ({
  history: {},
  historyReady: {},
  historyFloor: {},

  removeHistory(profileId, urls) {
    if (!urls.length || isIncognitoProfile(profileId) || refuseSafeHistoryDeletion(engineProfile(profileId), urls)) return;
    set((s) => ({ history: { ...s.history, [profileId]: (s.history[profileId] ?? []).filter((h) => !urls.includes(h.url)) } }));
    void nativeDeleteHistoryUrls(engineProfile(profileId), urls).catch(failed("delete"));
  },

  importHistory(profileId, entries, onPending) {
    if (isIncognitoProfile(profileId)) return 0;
    const rows = importable(entries);
    const added = adoptRows(set, profileId, rows);
    const pending = nativeImportHistoryRows(engineProfile(profileId), rows).catch(failed("import"));
    onPending?.(pending);
    return added;
  },

  adoptImportedHistory(profileId, entries) {
    return adoptRows(set, profileId, entries);
  },

  clearHistory(profileId, since) {
    if (refuseSafeHistoryDeletion(engineProfile(profileId), undefined, since)) return;
    set((s) => {
      if (since === undefined) return { history: { ...s.history, [profileId]: [] } };
      const kept = (s.history[profileId] ?? []).map((h) => withoutVisitsSince(h, since)).filter((h): h is HistoryEntry => !!h);
      return { history: { ...s.history, [profileId]: kept.sort((a, b) => b.lastVisit - a.lastVisit) } };
    });
  },
});
