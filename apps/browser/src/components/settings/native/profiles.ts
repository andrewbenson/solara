import { clearBrowsingData, type BrowsingDataType } from "@solara/solaracore";
import type { SettingsHandler } from "@solara/settings";
import { useBrowser } from "../../../store/browser";
import { refuseSafeHistoryDeletion } from "../../../store/safeLibraryEdits";
import { adoptProfileTheme } from "../../../sync/engine";

export const profilesHandlers: Record<string, SettingsHandler> = {
  "profiles.clearHistory": (profileId: string, since: number | null) => useBrowser.getState().clearHistory(profileId, since ?? undefined),
  "profiles.clearBrowsingData": (profile: string, kinds: BrowsingDataType[], since: number | null) => {
    if (kinds.includes("history") && refuseSafeHistoryDeletion(profile, undefined, since ?? undefined)) throw new Error("History deletion is unavailable until the legacy file has migrated in a normal launch.");
    return clearBrowsingData(profile, kinds, since ?? undefined);
  },
  "profiles.adoptTheme": (id: string) => adoptProfileTheme(id),
};
