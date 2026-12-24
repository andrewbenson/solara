import { usePromise } from "@raycast/utils";
import { createControl } from "./control.js";
import { profileNamed, type Profile as ListedProfile, type Tab } from "./scripts";

export type Profile = Pick<ListedProfile, "id" | "name">;
export type { Tab };
export const client = createControl();

export function useTabs() {
  return usePromise(async (): Promise<{ tabs: Tab[]; blockedProfiles: number }> => client.tabs(), []);
}

export function useProfiles() {
  return usePromise(async (): Promise<{ profiles: Profile[]; blockedProfiles: number }> => client.profiles(), []);
}

export async function profileIdNamed(name: string) {
  return profileNamed((await client.profiles()).profiles, name).id;
}

export const { focusTab, closeTab, reloadTab, showProfile, newTab, newWindow } = client;
