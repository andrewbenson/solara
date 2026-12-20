import type { GroupColor, TabGroup } from "./types";

export type GroupsSlice = {
  groups: Record<string, TabGroup>;

  createGroup(tabIds: string[], options?: { name?: string; icon?: string | null; color?: GroupColor | null }): string;
  updateGroup(id: string, patch: Partial<Pick<TabGroup, "name" | "icon" | "color" | "collapsed" | "pinned">>): void;
  addTabsToGroup(groupId: string, tabIds: string[]): void;
  removeTabsFromGroup(tabIds: string[]): void;
  ungroup(groupId: string): void;
  newNestedGroup(parentId: string): string;
  closeGroup(groupId: string): void;
  deleteGroup(groupId: string): void;
};

function ancestorSet(groups: Record<string, TabGroup>, id: string): Set<string> {
  const seen = new Set<string>();
  for (let g = groups[id]; g?.parentId && groups[g.parentId] && !seen.has(g.parentId); g = groups[g.parentId]) seen.add(g.parentId);
  return seen;
}

export const depthOf = (groups: Record<string, TabGroup>, id: string): number => ancestorSet(groups, id).size;

export const ancestorIds = (groups: Record<string, TabGroup>, id: string): string[] => [...ancestorSet(groups, id)];

export function rootOf(groups: Record<string, TabGroup>, id: string): TabGroup | undefined {
  return groups[ancestorIds(groups, id).at(-1) ?? id];
}
