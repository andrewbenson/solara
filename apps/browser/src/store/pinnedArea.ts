import type { BrowserState } from "./workspaceTypes";
import { rootOf } from "./groups";
import { pinKeyOf } from "./pinMirror";
import type { BrowserWindow, ParkedPins, TabGroup } from "./types";

type Block = { key: string; row: boolean; ids: string[] };

function pinnedBlocks(s: Pick<BrowserState, "tabs" | "groups">, w: BrowserWindow, profileId: string): Block[] {
  const blocks: Block[] = [];
  const byRoot = new Map<string, Block>();
  const pinnedRoot = new Map<string, TabGroup>();
  for (const g of Object.values(s.groups)) {
    if (!g.pinned || g.windowId !== w.id || g.profileId !== profileId) continue;
    const root = rootOf(s.groups, g.id) ?? g;
    for (const id of g.tabIds) pinnedRoot.set(id, root);
  }
  for (const id of w.tabIds) {
    const t = s.tabs[id];
    if (!t || t.profileId !== profileId) continue;
    if (t.pinned) {
      if (t.pinnedAsRow) blocks.push({ key: `t:${pinKeyOf(t)}`, row: true, ids: [id] });
      continue;
    }
    const root = pinnedRoot.get(id);
    if (!root) continue;
    const known = byRoot.get(root.id);
    if (known) known.ids.push(id);
    else {
      const block = { key: `g:${pinKeyOf(root)}`, row: false, ids: [id] };
      byRoot.set(root.id, block);
      blocks.push(block);
    }
  }
  return blocks;
}

export type Anchors = Map<string, string | null>;

export function anchorsOf(keys: string[]): Anchors {
  const anchors: Anchors = new Map();
  let row: string | null = null;
  for (const key of keys) {
    if (key.startsWith("t:")) row = key.slice(2);
    else anchors.set(key.slice(2), row);
  }
  return anchors;
}

function parkedBlocks(park: ParkedPins): Block[] {
  const parentOf = new Map(park.groups.map((g) => [g.id, g.parentId]));
  const rootOf = (id: string) => {
    const seen = new Set([id]);
    let root = id;
    for (let up = parentOf.get(root); up && parentOf.has(up) && !seen.has(up); up = parentOf.get(root)) {
      seen.add(up);
      root = up;
    }
    return root;
  };
  const blocks: Block[] = [];
  const byKey = new Map<string, Block>();
  for (const t of park.tabs) {
    const key = t.groupId ? `g:${rootOf(t.groupId)}` : t.pinnedAsRow ? `t:${t.id}` : null;
    if (!key) continue;
    const known = byKey.get(key);
    if (known) known.ids.push(t.id);
    else {
      const block = { key, row: !t.groupId, ids: [t.id] };
      byKey.set(key, block);
      blocks.push(block);
    }
  }
  return blocks;
}

export function parkedAreaKeys(s: Pick<BrowserState, "parkedPins">, profileId: string): string[] {
  const park = s.parkedPins[profileId];
  return park ? parkedBlocks(park).map((b) => b.key) : [];
}

export const parkedAnchors = (s: Pick<BrowserState, "parkedPins">, profileId: string): Anchors => anchorsOf(parkedAreaKeys(s, profileId));

export const pinnedAreaKeys = (s: Pick<BrowserState, "tabs" | "groups">, w: BrowserWindow, profileId: string): string[] =>
  pinnedBlocks(s, w, profileId).map((b) => b.key);

export const pinnedAnchors = (s: Pick<BrowserState, "tabs" | "groups">, w: BrowserWindow, profileId: string): Anchors => anchorsOf(pinnedAreaKeys(s, w, profileId));
