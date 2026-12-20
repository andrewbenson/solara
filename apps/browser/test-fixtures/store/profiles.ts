import type { BrowserState } from "./workspaceTypes";

import { DEFAULT_PROFILE_ID } from "./settings";

import type { Profile, ProfileColor } from "./types";

export type ProfilesSlice = {
  profiles: Record<string, Profile>;
  profileOrder: string[];
  orphanedProfileData: string[];

  createProfile(options: { name: string; color?: ProfileColor; icon?: string | null; shareWith?: string | null }): string;
  updateProfile(id: string, patch: Partial<Pick<Profile, "name" | "color" | "icon" | "theme">>): void;
  deleteProfile(id: string): void;
  reorderProfiles(ids: string[]): void;
  setDefaultProfile(id: string): void;
  profileDataDeleted(engineId: string): void;
};

const dataIdOf = (profile: Pick<Profile, "id" | "dataId">) => profile.dataId ?? profile.id;
export const ownTheme = (profile: Profile): Profile["theme"] => (profile.fileTheme ? profile.fileTheme.own : profile.theme);

export const engineIdOf = (profile: Profile) => (dataIdOf(profile) === DEFAULT_PROFILE_ID ? "" : dataIdOf(profile));

export const validProfileId = (id: string): boolean =>
  id === DEFAULT_PROFILE_ID || id.match(/^p-(?:[0-9a-z]+-[1-9a-z][0-9a-z]*|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}-1)$/)?.[0] === id;

export function requireGeneratedProfileIdentity(profile: Pick<Profile, "id" | "dataId">, key?: string): void {
  if (!validProfileId(profile.id) || !validProfileId(dataIdOf(profile)) || (key !== undefined && !validProfileId(key))) throw new Error("Profile ids and data ids must use a generated lowercase profile id.");
}

export function sharingProfiles(s: Pick<BrowserState, "profiles" | "profileOrder">, id: string): string[] {
  const p = s.profiles[id];
  if (!p) return [];
  return s.profileOrder.filter((other) => other !== id && s.profiles[other] && dataIdOf(s.profiles[other]!) === dataIdOf(p));
}
