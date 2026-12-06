import { queryHistory } from "@solara/solaracore";
import { nativeDeleteHistoryUrls, nativeImportHistoryRows } from "@solara/settings";
import { encodeCommand, nativeSnapshot, nativeStoreStatus, readWorkspaceProjection, watchWorkspaceProjection } from "@solara/store";
import { bookmarkCatalog } from "../store/bookmarkProjection";
import type { BrowserState } from "../store/browser";
import { engineProfile } from "../store/model";
import { nativeWrite } from "../store/nativeStore";
import { COMMAND_PRELUDES, WORKSPACE_COMMANDS } from "../store/nativeWorkspace";
import { replicaViolations, requireWorkspaceReplica } from "../store/replicaMode";

export function runNativeProbeCommand(name: string, ...args: unknown[]) {
  if (!WORKSPACE_COMMANDS.has(name)) throw new Error(`Not a workspace command: ${name}`);
  COMMAND_PRELUDES.get(name)?.(...args);
  const response = nativeWrite(encodeCommand(name, args));
  if (!response || response.error) throw new Error(response?.error ?? "The native workspace is unavailable");
  return response.result;
}

export function watchWorkspace(fields: string[], changed: (state: Record<string, unknown>, previous: Record<string, unknown>) => void) {
  let current = readWorkspaceProjection(fields) ?? {};
  return watchWorkspaceProjection(() => {
    const projected = readWorkspaceProjection(fields) ?? {};
    const next = Object.fromEntries(Object.entries(projected).map(([key, value]) =>
      [key, JSON.stringify(current[key]) === JSON.stringify(value) ? current[key] : value]));
    if (fields.every((key) => current[key] === next[key])) return;
    const previous = current;
    current = next;
    changed(next, previous);
  });
}

export const detachedWorkspaceProbe = {
  violations: replicaViolations,
  setState: () => requireWorkspaceReplica("probe setState"),
  subscribe: () => requireWorkspaceReplica("probe subscribe"),
  history: (profileId: string) => queryHistory(engineProfile(profileId)),
  getState() {
    const status = nativeStoreStatus();
    const state = status.active && !status.frozen ? nativeSnapshot()?.data : null;
    let catalog: ReturnType<typeof bookmarkCatalog> | undefined;
    const readCatalog = () => catalog ??= bookmarkCatalog();
    const view = {
      ...state,
      get bookmarks() { return readCatalog().bookmarks; },
      get bookmarksReady() { return readCatalog().bookmarksReady; },
      importHistory: (profileId: string, rows: Parameters<BrowserState["importHistory"]>[1]) => nativeImportHistoryRows(engineProfile(profileId), rows),
      removeHistory: (profileId: string, urls: string[]) => nativeDeleteHistoryUrls(engineProfile(profileId), urls),
    };
    return new Proxy(view, {
      get(target, key) {
        if (key === "hydrate" || key === "applyState") requireWorkspaceReplica(`probe ${key}`);
        if (typeof key === "string" && WORKSPACE_COMMANDS.has(key)) return (...args: unknown[]) => runNativeProbeCommand(key, ...args);
        return Reflect.get(target, key);
      },
    });
  },
};
