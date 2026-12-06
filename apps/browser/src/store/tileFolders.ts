import type { BrowserState } from "./workspaceTypes";

import { pinSection } from "./model";

import type { Tab, TileFolder } from "./types";

export const FOLDER_CELL = "folder:";
export const folderCell = (folderId: string) => `${FOLDER_CELL}${folderId}`;

export const tileFolderOf = (t: Tab | undefined): TileFolder | undefined => (t?.tileFolder && pinSection(t) === "tile" ? t.tileFolder : undefined);

export function tileCells(tabs: Record<string, Tab>, tiles: string[]): string[] {
  const out: string[] = [];
  const seen = new Set<string>();
  for (const id of tiles) {
    const folder = tileFolderOf(tabs[id]);
    if (!folder) out.push(id);
    else if (!seen.has(folder.id)) {
      seen.add(folder.id);
      out.push(folderCell(folder.id));
    }
  }
  return out;
}

export function folderMembers(s: Pick<BrowserState, "tabs" | "windows">, windowId: string, folderId: string): string[] {
  let profileId: string | undefined;
  return (s.windows[windowId]?.tabIds ?? []).filter((id) => {
    const t = s.tabs[id];
    if (tileFolderOf(t)?.id !== folderId) return false;
    profileId ??= t!.profileId;
    return t!.profileId === profileId;
  });
}
