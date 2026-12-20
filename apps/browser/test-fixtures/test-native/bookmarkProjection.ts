import { applyBookmarkProjectionForTests } from "../../test-fixtures/workspace/bookmarkProjection";
import type { Bookmarks } from "../../test-fixtures/workspace/types";
import type { BrowserState } from "../../test-fixtures/workspace/legacyWorkspace";

let sequence = 0;
export const nextBookmarkProjectionOwner = () => String(++sequence);

type Replica = { getState(): BrowserState; setState(partial: Partial<BrowserState>): void };

export function refreshBookmarkProjection(store: Replica): boolean {
  return applyBookmarkProjectionForTests(store, store.getState());
}

export function seedBookmarkProjection(store: Replica, document: Bookmarks = { nodes: {}, roots: {} }, ready = false) {
  const owner = nextBookmarkProjectionOwner();
  const profiles: Record<string, { engine: string; generation: string }> = {};
  const views: Record<string, unknown> = {};
  for (const [profile, roots] of Object.entries(document.roots)) {
    const name = roots.bar.slice(4);
    const engine = name === "default" ? "" : name;
    profiles[profile] = { engine, generation: "1" };
    views[engine] = { revision: "1", hasView: true, readyForSync: ready, document };
  }
  const globals = globalThis as typeof globalThis & { acTestBookmarkWriter?: unknown };
  const previous = globals.acTestBookmarkWriter;
  globals.acTestBookmarkWriter = {
    state: () => ({ state: "owned", generation: "1" }),
    projection: () => ({ owner, generation: "1", profiles, views }),
  };
  try { refreshBookmarkProjection(store); } finally { globals.acTestBookmarkWriter = previous; }
}
