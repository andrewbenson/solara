import { commandBarFocus, expectFocus } from "./focusClaims";
import { queryHistory } from "@solara/solaracore";
import { nativeDeleteHistoryUrls, nativeImportHistoryRows } from "@solara/settings";
import { encodeCommand, nativeSnapshot, nativeStoreStatus, readWorkspaceProjection, watchWorkspaceProjection } from "@solara/store";
import { bookmarkCatalog } from "../store/bookmarkProjection";
import type { BrowserState } from "../store/workspaceTypes";
import { engineProfile } from "../store/model";
import { nativeWrite } from "../store/nativeStore";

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

export const nativeWorkspaceProbe = {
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
        if (typeof key === "string" && WORKSPACE_COMMANDS.has(key)) return (...args: unknown[]) => runNativeProbeCommand(key, ...args);
        return Reflect.get(target, key);
      },
    });
  },
};


const WORKSPACE_COMMANDS: ReadonlySet<string> = new Set([
  "newTab", "settleNewTab", "closeTab", "closeTabs", "activate", "handOffPin", "activateIndex", "cycle", "navigate", "updateTab", "navigated", "faviconChanged",
  "duplicateTab", "togglePin", "moveTab", "moveTabBy", "createWindow", "closeWindow", "forgetClosedWindow", "setWindowKeptOnClose", "setWindowFrame", "setWindowFullScreen", "setSidebarPosition", "setWindowSidebar", "toggleSidebar",
  "switchProfile", "moveTabsToWindow", "moveTabToProfile", "mergeAllWindows", "reopenClosed", "reopenClosedTab", "reopenClosedWindow",
  "restoreClosed", "createProfile", "updateProfile", "deleteProfile", "reorderProfiles", "setDefaultProfile", "profileDataDeleted",
  "createGroup", "updateGroup", "addTabsToGroup", "removeTabsFromGroup", "ungroup", "newNestedGroup", "closeGroup", "deleteGroup",
  "placeTabs", "dropTabs", "pinTabs", "returnToPinnedUrl", "setPinnedUrl", "setMuted", "setSiteMuted", "groupTabs", "groupOnto", "moveGroup",
  "duplicateGroup", "newTabInGroup", "cleanUpTabs", "restoreCleaned", "clearUnpinnedTabs", "undoClearTabs", "removeClosedPin",
  "closeAbandonedNewTabs", "createSplit", "openSplitPane", "replaceSplitPane", "removeTabFromSplit", "separateSplit", "updateSplit",
  "flipSplit", "toggleSplitOrientation", "movePane", "focusPane", "toggleTabLayout", "openPeek", "closePeek", "peekToTab", "updateSettings",
  "setFocusedWindow", "setFind", "upsertDownload", "removeDownload", "clearDownloads", "forgetDownloads", "tidyPins", "untidyPins",
  "renameTileFolder", "newTileFolder", "leaveTileFolder", "dissolveTileFolder", "openDraftGroups", "forgetClosedTab",
  "setSelection", "setSelectionAnchor", "clickTab", "openPanel", "closePanel", "setDownloadsOpen",
]);

const COMMAND_PRELUDES: ReadonlyMap<string, (...args: unknown[]) => void> = new Map([
  ["openPanel", (windowId: unknown) => expectFocus(windowId as string, commandBarFocus)],
]);
