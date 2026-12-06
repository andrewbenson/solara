import type { HistoryEntry } from "./types";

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
