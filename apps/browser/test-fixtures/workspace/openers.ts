import type { BrowserState } from "./legacyWorkspace";
import { ancestorIds } from "./groups";
import { inPinnedContainer, shownAt } from "./model";
import { groupOf, pinnedChildGroup } from "./organize";
import { isPeekTab } from "./peek";
import { splitOf } from "./splits";
import type { BrowserWindow, Tab } from "./types";

const regular = (s: BrowserState, id: string) => !inPinnedContainer(s, id);

export function insertionIndex(s: BrowserState, w: BrowserWindow, tab: Tab, background: boolean): number {
  const opener = tab.openerId ? s.tabs[tab.openerId] : undefined;
  let index: number;
  if (opener && opener.windowId === w.id && opener.profileId === tab.profileId && regular(s, opener.id)) {
    const panes = splitOf(s, opener.id)?.tabIds ?? [opener.id];
    const at = Math.max(...panes.map((id) => w.tabIds.indexOf(id))) + 1;
    index = background ? afterFamily(s, w, tab, at, opener.id) : at;
  } else if (opener && opener.windowId === w.id && opener.profileId === tab.profileId) {
    const gathered = pinnedChildGroup(s, opener.id, tab.profileId);
    index = gathered
      ? Math.max(...gathered.tabIds.map((id) => w.tabIds.indexOf(id))) + 1
      : afterFamily(s, w, tab, firstRegular(s, w, tab), opener.id);
  } else {
    index = listStart(s, w, tab);
    if (opener) index = afterFamily(s, w, tab, index, opener.id);
  }
  return outsideSplit(s, w, index);
}

function firstRegular(s: BrowserState, w: BrowserWindow, tab: Tab): number {
  const first = w.tabIds.findIndex((id) => s.tabs[id]?.profileId === tab.profileId && regular(s, id));
  return first >= 0 ? first : w.tabIds.length;
}

export function nextToActive(s: BrowserState, windowId: string, profileId: string | undefined): { openerId: string; index: number } | undefined {
  if (s.settings.newTabPosition !== "nextToCurrent") return undefined;
  const w = s.windows[windowId];
  if (!w) return undefined;
  const profile = !w.incognito && profileId && s.profiles[profileId] ? profileId : w.profileId;
  const activeId = w.activeTabIds[profile];
  const active = activeId ? s.tabs[activeId] : undefined;
  if (!active || active.windowId !== w.id) return undefined;
  if (!regular(s, active.id)) return { openerId: active.id, index: firstRegular(s, w, active) };
  const panes = splitOf(s, active.id)?.tabIds ?? [active.id];
  return { openerId: active.id, index: outsideSplit(s, w, Math.max(...panes.map((id) => w.tabIds.indexOf(id))) + 1) };
}

export function newTabSlot(s: BrowserState, w: BrowserWindow, tab: Tab): number {
  return nextToActive(s, w.id, tab.profileId)?.index ?? outsideSplit(s, w, listStart(s, w, tab));
}

const listStart = (s: BrowserState, w: BrowserWindow, tab: Tab) =>
  s.settings.newTabPosition === "top" ? firstRegular(s, w, tab) : w.tabIds.length;

function afterFamily(s: BrowserState, w: BrowserWindow, tab: Tab, from: number, openerId: string): number {
  const family = new Set([openerId]);
  const group = s.tabs[openerId]?.windowId === w.id && regular(s, openerId) ? groupOf(s, openerId)?.id : undefined;
  let index = from;
  for (let i = from; i < w.tabIds.length; i++) {
    const t = s.tabs[w.tabIds[i]!];
    if (!t || t.profileId !== tab.profileId) continue;
    if (!t.openerId || !family.has(t.openerId) || groupOf(s, t.id)?.id !== group) break;
    family.add(t.id);
    index = i + 1;
  }
  return index;
}

function outsideSplit(s: BrowserState, w: BrowserWindow, index: number): number {
  const before = w.tabIds[index - 1], after = w.tabIds[index];
  const split = before && after ? splitOf(s, before) : undefined;
  if (!split?.tabIds.includes(after!)) return index;
  return Math.max(...split.tabIds.map((id) => w.tabIds.indexOf(id))) + 1;
}

export function forgetOpeners(s: BrowserState, windowId: string, keep?: string): BrowserState {
  const w = s.windows[windowId];
  const ids = w?.tabIds.filter((id) => id !== keep && s.tabs[id]?.openerId);
  if (!ids?.length) return s;
  const tabs = { ...s.tabs };
  for (const id of ids) tabs[id] = { ...tabs[id]!, openerId: null };
  return { ...s, tabs };
}

export function switchKeepsOpeners(s: BrowserState, from: string, to: string): boolean {
  const a = s.tabs[from]?.openerId ?? null, b = s.tabs[to]?.openerId ?? null;
  return a === b || b === from || a === to;
}

const hiddenInGroup = (s: BrowserState, id: string) => {
  const g = groupOf(s, id);
  return !!g && (g.collapsed || ancestorIds(s.groups, g.id).some((x) => s.groups[x]!.collapsed));
};

export const canShowNext = (s: BrowserState, id: string) => !hiddenInGroup(s, id) && !isPeekTab(s, id);

export function recentSuccessor(s: BrowserState, closed: string, order: string[], left: string[]): string | undefined {
  const tab = s.tabs[closed];
  if (!tab) return undefined;
  const at = order.indexOf(closed);
  const near = [...left.filter((id) => order.indexOf(id) > at), ...left.filter((id) => order.indexOf(id) < at).reverse()];
  const panes = splitOf(s, closed)?.tabIds.filter((id) => id !== closed && near.includes(id)) ?? [];
  const used = (id: string) => {
    const t = s.tabs[id]!;
    return t.shownAt !== 0 && shownAt(t) <= shownAt(tab) && !hiddenInGroup(s, id) && !isPeekTab(s, id);
  };
  const pool = panes.length ? near.filter((id) => panes.includes(id)) : near.filter(used);
  const latest = Math.max(...pool.map((id) => shownAt(s.tabs[id]!)));
  const tied = pool.filter((id) => shownAt(s.tabs[id]!) === latest);
  return tied.length === 1 || panes.length ? tied[0] : undefined;
}

export function openerSuccessor(s: BrowserState, closed: string, order: string[], left: string[]): string | undefined {
  const at = order.indexOf(closed);
  const candidates = [...left.filter((id) => order.indexOf(id) > at), ...left.filter((id) => order.indexOf(id) < at).reverse()].filter(
    (id) => !s.tabs[id]!.unloaded && !hiddenInGroup(s, id),
  );
  const opener = s.tabs[closed]?.openerId;
  return (
    candidates.find((id) => s.tabs[id]!.openerId === closed) ??
    (opener ? (candidates.find((id) => s.tabs[id]!.openerId === opener) ?? (candidates.includes(opener) ? opener : undefined)) : undefined)
  );
}

export function backClosesToOpener(s: Pick<BrowserState, "tabs" | "groups" | "splits" | "peeks">, tabId: string): string | undefined {
  const tab = s.tabs[tabId];
  const opener = tab?.openerId ? s.tabs[tab.openerId] : undefined;
  if (!tab || !opener || opener.windowId !== tab.windowId || opener.profileId !== tab.profileId) return undefined;
  if (inPinnedContainer(s, tab.id) || isPeekTab(s, tab.id) || splitOf(s, tab.id)) return undefined;
  return opener.id;
}

export type BackSelection = { pageId: string; opener: string | undefined; canGoBack: boolean; canGoForward: boolean; hasLive: boolean };

export function backSelection(s: Pick<BrowserState, "tabs" | "groups" | "splits" | "peeks" | "live">, tabId: string): BackSelection {
  const pageId = s.tabs[tabId]?.pageIn ?? tabId;
  const opener = backClosesToOpener(s, tabId);
  const live = s.live[pageId];
  return { pageId, opener, canGoBack: !!live?.canGoBack, canGoForward: !!s.live[tabId]?.canGoForward, hasLive: !!opener && !!live };
}
