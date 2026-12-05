import { requestNativeProfileCreation } from "@solara/settings";

export type CreateProfilePreset = { name?: string; shareWith?: string };

export function requestCreateProfile(windowId?: string, preset: CreateProfilePreset = {}): Promise<string | null> {
  return requestNativeProfileCreation(windowId, preset.name, preset.shareWith);
}

export function profileNames(names: string[]): string {
  if (names.length <= 2) return names.join(" & ");
  return `${names.slice(0, 2).join(", ")}, & ${names.length - 2} more`;
}
