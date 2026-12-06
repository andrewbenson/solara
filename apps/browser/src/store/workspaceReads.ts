import { useMemo, useSyncExternalStore } from "react";
import { readWorkspaceProjection, readTabProjection, watchWorkspaceProjection, type WorkspaceProjectionChange } from "@solara/store";
import { DEFAULT_SETTINGS } from "./settings";
import type { BrowserState } from "./workspaceTypes";
import type { Tab, TabLive } from "./types";

type ProjectedField = "profiles" | "profileOrder" | "windows" | "windowOrder" | "tabs" | "groups" | "splits" |
  "peeks" | "orphanedProfileData" | "pinChoices" | "pinSync" | "parkedPins" | "live" | "find" | "windowUi" | "settings" | "ui";

export function readWorkspace<K extends ProjectedField>(...keys: K[]): Pick<BrowserState, K> {
  const state = readWorkspaceProjection(keys);
  const empty = { settings: DEFAULT_SETTINGS, orphanedProfileData: [], windowOrder: [], profileOrder: [], ui: { focusedWindowId: null, focusOrder: [], lastProfileId: null, appDark: false } };
  return Object.fromEntries(keys.map((key) => [key, state?.[key] ??
    (empty[key as keyof typeof empty] ?? {})])) as Pick<BrowserState, K>;
}

export function readWorkspaceTab(tabId: string): Tab | undefined {
  return readTabProjection(tabId)?.tab as Tab | undefined;
}

export function useNativeWorkspaceProjection<T>(
  read: () => T,
  changed: (change: WorkspaceProjectionChange) => boolean,
  equal: (a: T, b: T) => boolean = Object.is,
) {
  const projection = useMemo(() => {
    let previous: { value: T } | undefined;
    let dirty = true;
    return {
      get: () => {
        if (previous && !dirty) return previous.value;
        const value = read();
        if (!previous || !equal(previous.value, value)) previous = { value };
        dirty = false;
        return previous.value;
      },
      subscribe: (notify: () => void) => {
        const stop = watchWorkspaceProjection((change) => {
          if (!change.reset && !changed(change)) return;
          dirty = true;
          notify();
        });
        dirty = true;
        return () => {
          dirty = true;
          stop();
        };
      },
    };
  }, [read, changed, equal]);
  return useSyncExternalStore(projection.subscribe, projection.get);
}

export function useNativeTabProjection<T>(
  tabId: string,
  select: (tab: Tab | undefined, live: TabLive | undefined, engine: "chromium" | "webkit", backToNewTab: boolean | undefined) => T,
  equal?: (a: T, b: T) => boolean,
) {
  const [read, changed] = useMemo(() => [
    () => {
      const projection = readTabProjection(tabId);
      return select(projection?.tab as Tab | undefined, projection?.live as TabLive | undefined, projection?.engine ?? "chromium", projection?.backToNewTab);
    },
    (change: WorkspaceProjectionChange) => change.settings || change.tabs.includes(tabId) || change.live.includes(tabId),
  ] as const, [tabId, select]);
  return useNativeWorkspaceProjection(read, changed, equal);
}
