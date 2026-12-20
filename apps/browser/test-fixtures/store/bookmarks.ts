import { LEGACY_BOOKMARK_SEED } from "../legacy";

import type { BookmarkNode, Bookmarks } from "./types";

export type BookmarksSlice = {
  bookmarks: Bookmarks;
  bookmarksReady: Record<string, true>;

  addBookmark(options: { profileId: string; url: string; title: string; favicon?: string | null; parentId?: string; index?: number }): string;
  addBookmarkFolder(options: { profileId: string; title: string; parentId?: string; index?: number }): string;
  updateBookmark(id: string, patch: { title?: string; url?: string; favicon?: string | null }): void;
  moveBookmark(id: string, parentId: string, index?: number): void;
  removeBookmark(id: string): void;
  toggleBookmark(profileId: string, page: { url: string; title: string; favicon: string | null }): boolean;
  addBookmarkTree(profileId: string, drafts: BookmarkDraft[], parentId?: string, index?: number): string[];
  removeBookmarks(ids: string[]): RemovedBookmarks;
  restoreBookmarks(removed: RemovedBookmarks): void;
};

export type BookmarkDraft = { title: string; url?: string; addedAt?: number; children?: BookmarkDraft[] };

export type RemovedBookmarks = { nodes: BookmarkNode[]; places: { id: string; parentId: string; index: number }[] };

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
export const isBookmarkUuid = (id: string) => UUID.test(id);

function uuidFrom(words: number[]): string {
  const hex = words.map((w) => (w >>> 0).toString(16).padStart(8, "0")).join("");
  const v = ((parseInt(hex[16]!, 16) & 0x3) | 0x8).toString(16);
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-4${hex.slice(13, 16)}-${v}${hex.slice(17, 20)}-${hex.slice(20, 32)}`;
}

export function bookmarkUuidFor(id: string): string {
  if (isBookmarkUuid(id)) return id;
  const text = `${LEGACY_BOOKMARK_SEED}${id}`;
  let h1 = 1779033703, h2 = 3144134277, h3 = 1013904242, h4 = 2773480762;
  for (let i = 0; i < text.length; i++) {
    const k = text.charCodeAt(i);
    h1 = h2 ^ Math.imul(h1 ^ k, 597399067);
    h2 = h3 ^ Math.imul(h2 ^ k, 2869860233);
    h3 = h4 ^ Math.imul(h3 ^ k, 951274213);
    h4 = h1 ^ Math.imul(h4 ^ k, 2716044179);
  }
  h1 = Math.imul(h3 ^ (h1 >>> 18), 597399067);
  h2 = Math.imul(h4 ^ (h2 >>> 22), 2869860233);
  h3 = Math.imul(h1 ^ (h3 >>> 17), 951274213);
  h4 = Math.imul(h2 ^ (h4 >>> 19), 2716044179);
  h1 ^= h2 ^ h3 ^ h4;
  h2 ^= h1;
  h3 ^= h1;
  h4 ^= h1;
  return uuidFrom([h1, h2, h3, h4]);
}

export const rootIdsFor = (engine: string) => ({ bar: `bar@${engine || "default"}`, other: `other@${engine || "default"}` });
