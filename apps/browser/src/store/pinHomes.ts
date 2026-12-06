import type { BrowserState } from "./workspaceTypes";

export function pinnedGroupMembers(s: Pick<BrowserState, "groups">): Set<string> {
  const ids = new Set<string>();
  for (const g of Object.values(s.groups)) if (g.pinned) for (const id of g.tabIds) ids.add(id);
  return ids;
}
