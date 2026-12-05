import { type SettingsHandler } from "@solara/settings";
import { adoptProfileThemeForImport } from "../../../sync/engine";

export const replicaHandlers: Record<string, SettingsHandler> = {
  "import.adoptProfileTheme": (profileId: string) => adoptProfileThemeForImport(profileId),
};
