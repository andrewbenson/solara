import { bookmarkProjection, bookmarkWriterState, type BookmarkProjection } from "@solara/settings";

import type { Bookmarks } from "./types";
const frozenBookmarks = new WeakSet<Bookmarks>();

function sameProjection(a: BookmarkProjection, b: BookmarkProjection): boolean {
  if (a.owner !== b.owner || a.generation !== b.generation) return false;
  const profiles = Object.keys(a.profiles);
  const engines = Object.keys(a.views);
  return profiles.length === Object.keys(b.profiles).length && engines.length === Object.keys(b.views).length
    && profiles.every((id) => a.profiles[id]!.engine === b.profiles[id]?.engine && a.profiles[id]!.generation === b.profiles[id]?.generation)
    && engines.every((engine) => {
      const before = a.views[engine]!, next = b.views[engine];
      return !!next && before.revision === next.revision && before.hasView === next.hasView && before.readyForSync === next.readyForSync;
    });
}

function olderProjection(next: BookmarkProjection, last: BookmarkProjection): boolean {
  if (next.owner !== last.owner) return BigInt(next.owner) < BigInt(last.owner);
  if (next.generation !== last.generation) return BigInt(next.generation) < BigInt(last.generation);
  return Object.entries(next.views).some(([engine, view]) => {
    const before = last.views[engine];
    return !!before && BigInt(view.revision) < BigInt(before.revision);
  });
}

function freezeCatalog(bookmarks: Bookmarks, ready: Record<string, true>) {
  if (!frozenBookmarks.has(bookmarks)) {
    for (const node of Object.values(bookmarks.nodes)) {
      if (node.kind === "folder") Object.freeze(node.children);
      Object.freeze(node);
    }
    for (const roots of Object.values(bookmarks.roots)) Object.freeze(roots);
    Object.freeze(bookmarks.nodes);
    Object.freeze(bookmarks.roots);
    Object.freeze(bookmarks);
    frozenBookmarks.add(bookmarks);
  }
  Object.freeze(ready);
}

function catalogFromProjection(next: BookmarkProjection, phase: string) {
  const bookmarks: Bookmarks = { nodes: {}, roots: {} };
  const bookmarksReady: Record<string, true> = {};
  for (const [profile, binding] of Object.entries(next.profiles)) {
    const view = next.views[binding.engine];
    if (!view?.hasView) continue;
    const roots = view.document.roots[profile];
    if (!roots || view.document.nodes[roots.bar]?.kind !== "folder" || view.document.nodes[roots.other]?.kind !== "folder") continue;
    bookmarks.roots[profile] = roots;
    Object.assign(bookmarks.nodes, view.document.nodes);
    if (phase === "owned" && view.readyForSync) bookmarksReady[profile] = true;
  }
  freezeCatalog(bookmarks, bookmarksReady);
  return { bookmarks, bookmarksReady };
}

const emptyCatalog = catalogFromProjection({ owner: "0", generation: "0", profiles: {}, views: {} }, "legacy");
let catalog: { projection: BookmarkProjection; phase: string; value: typeof emptyCatalog } | undefined;

export function bookmarkCatalog() {
  const phase = bookmarkWriterState().state;
  try {
    const projection = bookmarkProjection();
    if (catalog && olderProjection(projection, catalog.projection)) return catalog.value;
    if (catalog?.phase === phase && sameProjection(catalog.projection, projection)) return catalog.value;
    const value = catalogFromProjection(projection, phase);
    catalog = { projection, phase, value };
    return value;
  } catch {
    catalog = undefined;
    return emptyCatalog;
  }
}
