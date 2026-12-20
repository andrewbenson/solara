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
