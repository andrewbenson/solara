import type { SettingsHandler } from "@solara/settings";
import { adoptProfileTheme } from "../../../sync/engine";

export const profilesHandlers: Record<string, SettingsHandler> = {
  "profiles.adoptTheme": (id: string) => adoptProfileTheme(id),
};
