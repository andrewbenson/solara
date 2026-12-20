import { nativeBookmarksSelected } from "./bookmarkProjection";
import { confirm } from "@solara/shell";
import type { StateCreator } from "zustand";
import type { BrowserState } from "./legacyWorkspace";
import { bookmarkRoots, ensureRoots, removeBookmarkTree } from "./bookmarks";
import { newId, setSharedDataIds, viewTabIds, without } from "./model";
import { DEFAULT_PROFILE_ID } from "./settings";
import { confirmNativeProfileDeletion, nativeSafeMode } from "../../test-fixtures/store/nativeStore";
import { activated, apply, removeTabs, withNewTab } from "./tabs";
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

export const DEFAULT_PROFILE: Profile = { id: DEFAULT_PROFILE_ID, name: "Personal", color: "plum", icon: null, createdAt: 0 };

const COLORS: ProfileColor[] = ["blue", "green", "orange", "purple", "red", "yellow", "pink"];

export const unusedProfileColor = (profiles: Record<string, Profile>): ProfileColor =>
  COLORS.find((c) => !Object.values(profiles).some((p) => p.color === c)) ?? "blue";

const dataIdOf = (profile: Pick<Profile, "id" | "dataId">) => profile.dataId ?? profile.id;
export const ownTheme = (profile: Profile): Profile["theme"] => (profile.fileTheme ? profile.fileTheme.own : profile.theme);

export const engineIdOf = (profile: Profile) => (dataIdOf(profile) === DEFAULT_PROFILE_ID ? "" : dataIdOf(profile));

export const validProfileId = (id: string): boolean =>
  id === DEFAULT_PROFILE_ID || id.match(/^p-(?:[0-9a-z]+-[1-9a-z][0-9a-z]*|[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}-1)$/)?.[0] === id;

export function requireGeneratedProfileIdentity(profile: Pick<Profile, "id" | "dataId">, key?: string): void {
  if (!validProfileId(profile.id) || !validProfileId(dataIdOf(profile)) || (key !== undefined && !validProfileId(key))) throw new Error("Profile ids and data ids must use a generated lowercase profile id.");
}

export function dataGroups(s: Pick<BrowserState, "profiles" | "profileOrder">): { dataId: string; profileIds: string[] }[] {
  const groups = new Map<string, string[]>();
  for (const id of s.profileOrder) {
    const p = s.profiles[id];
    if (!p) continue;
    const key = dataIdOf(p);
    groups.set(key, [...(groups.get(key) ?? []), id]);
  }
  return [...groups].map(([dataId, profileIds]) => ({ dataId, profileIds }));
}

export function sharingProfiles(s: Pick<BrowserState, "profiles" | "profileOrder">, id: string): string[] {
  const p = s.profiles[id];
  if (!p) return [];
  return s.profileOrder.filter((other) => other !== id && s.profiles[other] && dataIdOf(s.profiles[other]!) === dataIdOf(p));
}

function refuseSafeProfileEdit(): boolean {
  if (!nativeSafeMode()) return false;
  void confirm({
    title: "Safe Mode",
    message: "Profile edits can't be saved in safe mode while the saved session and launch appearance are kept unchanged. Open Solara normally to edit profiles.",
    confirmTitle: "OK",
  });
  return true;
}

function syncSharedData(s: BrowserState, prev: BrowserState): Partial<BrowserState> | null {
  if (s.profiles !== prev.profiles) {
    setSharedDataIds(Object.fromEntries(Object.values(s.profiles).filter((p) => p.dataId).map((p) => [p.id, p.dataId!])));
  }
  if (s.profiles === prev.profiles && s.history === prev.history && s.historyFloor === prev.historyFloor && s.bookmarks.roots === prev.bookmarks.roots) return null;
  let history = s.history;
  let floors = s.historyFloor;
  let roots = s.bookmarks.roots;
  for (const { dataId, profileIds } of dataGroups(s)) {
    if (profileIds.length < 2) continue;
    const stayed = profileIds.filter((id) => prev.profiles[id] && dataIdOf(prev.profiles[id]!) === dataId);
    const sources = stayed.length ? stayed : profileIds;
    const changed = sources.find((id) => s.history[id] !== prev.history[id]);
    const list = s.history[changed ?? sources.find((id) => s.history[id]) ?? profileIds.find((id) => s.history[id]) ?? ""];
    if (list) for (const id of profileIds) if (history[id] !== list) history = { ...history, [id]: list };
    const finite = sources.map((id) => floors[id]).filter((f): f is number => f !== undefined && Number.isFinite(f));
    const floor = finite.length ? Math.max(...finite) : stayed.length ? floors[stayed[0]!] : undefined;
    for (const id of profileIds) if (floors[id] !== floor) floors = floor === undefined ? without(floors, [id]) : { ...floors, [id]: floor };
    const shared = !nativeBookmarksSelected() && (roots[dataId] ?? roots[profileIds.find((id) => roots[id]) ?? ""]);
    if (shared) for (const id of profileIds) if (roots[id]?.bar !== shared.bar || roots[id]?.other !== shared.other) roots = { ...roots, [id]: shared };
  }
  if (history === s.history && floors === s.historyFloor && roots === s.bookmarks.roots) return null;
  return { history, ...(floors === s.historyFloor ? {} : { historyFloor: floors }), bookmarks: roots === s.bookmarks.roots ? s.bookmarks : { ...s.bookmarks, roots } };
}

export const createProfilesSlice: StateCreator<BrowserState, [], [], ProfilesSlice> = (set, get, api) => {
  api.subscribe((s, prev) => {
    const patch = syncSharedData(s, prev);
    if (patch) set(patch);
  });

  return {
    profiles: { [DEFAULT_PROFILE.id]: DEFAULT_PROFILE },
    profileOrder: [DEFAULT_PROFILE.id],
    orphanedProfileData: [],

    createProfile({ name, color, icon = null, shareWith }) {
      if (nativeSafeMode()) {
        void confirm({
          title: "Safe Mode",
          message: "New profiles cannot be saved in safe mode. Open Solara normally to create one and keep its bookmarks, passwords and Live folders.",
          confirmTitle: "OK",
        });
        return "";
      }
      const s = get();
      const source = shareWith ? s.profiles[shareWith] : undefined;
      if (source) requireGeneratedProfileIdentity(source, shareWith ?? undefined);
      const profile: Profile = {
        id: newId("p"),
        name: name.trim() || `Profile ${s.profileOrder.length + 1}`,
        color: color ?? unusedProfileColor(s.profiles),
        icon,
        createdAt: Date.now(),
        ...(source ? { dataId: dataIdOf(source) } : {}),
      };
      requireGeneratedProfileIdentity(profile);
      let bookmarks = s.bookmarks;
      let history = s.history;
      if (source) {
        if (!nativeBookmarksSelected()) {
          const [withRoots, roots] = ensureRoots(bookmarks, source.id);
          bookmarks = { ...withRoots, roots: { ...withRoots.roots, [profile.id]: roots } };
        }
        if (s.history[source.id]) history = { ...history, [profile.id]: s.history[source.id]! };
      } else if (!nativeBookmarksSelected()) {
        bookmarks = ensureRoots(bookmarks, profile.id)[0];
      }
      set({ profiles: { ...s.profiles, [profile.id]: profile }, profileOrder: [...s.profileOrder, profile.id], bookmarks, history });
      return profile.id;
    },

    updateProfile(id, patch) {
      if (refuseSafeProfileEdit()) return;
      set((s) => {
        const previous = s.profiles[id];
        if (!previous) return {};
        const updated = { ...previous, ...patch };
        if (updated.id !== previous.id || dataIdOf(updated) !== dataIdOf(previous)) requireGeneratedProfileIdentity(updated);
        return { profiles: { ...s.profiles, [id]: updated } };
      });
    },

    deleteProfile(id) {
      if (nativeSafeMode()) {
        void confirm({
          title: "Safe Mode",
          message: "Profiles can't be deleted in safe mode. Quit and open Solara normally to delete one.",
          confirmTitle: "OK",
        });
        return;
      }
      if (!get().profiles[id] || get().profileOrder.length <= 1) return;
      confirmNativeProfileDeletion(id);
      for (const w of Object.values(get().windows)) if (w.incognito && w.originalProfileId === id) get().closeWindow(w.id);
      let s = get();
      const profileOrder = s.profileOrder.filter((p) => p !== id);
      const fallback = s.settings.defaultProfileId === id ? profileOrder[0]! : s.settings.defaultProfileId;
      const settings = {
        ...s.settings,
        defaultProfileId: s.settings.defaultProfileId === id ? fallback : s.settings.defaultProfileId,
        neverTranslateSites: without(s.settings.neverTranslateSites ?? {}, [id]),
        developerMode: without(s.settings.developerMode ?? {}, [id]),
      };
      const shared = sharingProfiles(s, id).length > 0;
      const engine = engineIdOf(s.profiles[id]!);
      const orphaned = profileOrder.some((p) => engineIdOf(s.profiles[p]!) === engine) || s.orphanedProfileData.includes(engine)
        ? s.orphanedProfileData
        : [...s.orphanedProfileData, engine];

      for (const w of Object.values(s.windows)) {
        if (w.profileId !== id) continue;
        const other = w.tabIds.find((t) => s.tabs[t]?.profileId !== id);
        if (other) s = apply(s, activated(s, w.activeTabIds[s.tabs[other]!.profileId] ?? other));
        else {
          const [next, tab] = withNewTab(s, w.id, { profileId: fallback, background: true });
          s = apply(next, activated(next, tab));
        }
      }
      s = removeTabs(
        s,
        Object.values(s.tabs).filter((t) => t.profileId === id).map((t) => t.id),
        false,
      );
      const windows = { ...s.windows };
      for (const w of Object.values(windows)) {
        if (w.activeTabIds[id]) windows[w.id] = { ...w, activeTabIds: without(w.activeTabIds, [id]) };
      }
      const roots = bookmarkRoots(s.bookmarks, id);
      set({
        ...s,
        windows,
        profiles: without(s.profiles, [id]),
        profileOrder,
        orphanedProfileData: orphaned,
        settings,
        history: without(s.history, [id]),
        historyReady: without(s.historyReady, [id]),
        historyFloor: without(s.historyFloor, [id]),
        bookmarks: nativeBookmarksSelected() ? s.bookmarks : roots && !shared ? removeBookmarkTree(s.bookmarks, [roots.bar, roots.other], id) : { ...s.bookmarks, roots: without(s.bookmarks.roots, [id]) },
        groups: Object.fromEntries(Object.entries(s.groups).filter(([, g]) => g.profileId !== id)),
        closedTabs: s.closedTabs.filter((c) => c.tab.profileId !== id),
        cleanedTabs: s.cleanedTabs.filter((c) => c.tab.profileId !== id),
        closedGroups: s.closedGroups.filter((c) => c.tabs.every((t) => t.profileId !== id)),
        deletedGroups: s.deletedGroups.filter((c) => c.tabs.every((t) => t.profileId !== id)),
        closedWindows: s.closedWindows
          .map((c) => ({ ...c, tabs: c.tabs.filter((t) => t.profileId !== id) }))
          .filter((c) => c.tabs.length > 0),
        parkedPins: without(s.parkedPins, [id]),
      });
      for (const w of Object.values(get().windows)) {
        if (!viewTabIds(get(), w.id).length) get().newTab(w.id);
      }
    },

    reorderProfiles(ids) {
      if (refuseSafeProfileEdit()) return;
      set((s) => {
        const known = ids.filter((id) => s.profiles[id]);
        return { profileOrder: [...known, ...s.profileOrder.filter((id) => !known.includes(id))] };
      });
    },

    setDefaultProfile(id) {
      set((s) => (s.profiles[id] ? { settings: { ...s.settings, defaultProfileId: id } } : {}));
    },

    profileDataDeleted(engineId) {
      set((s) => (s.orphanedProfileData.includes(engineId) ? { orphanedProfileData: s.orphanedProfileData.filter((e) => e !== engineId) } : {}));
    },
  };
};
