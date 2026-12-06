import { readWorkspace, readWorkspaceTab } from "../store/workspaceReads";
import { runWorkspaceCommand } from "../store/workspaceCommands";
import { listExtensions } from "@solara/solaracore";
import { confirm, focusWindow } from "@solara/shell";
import { closeNativeWorkspaceTab, stepProfilePager, switchProfilePager } from "@solara/settings";
import "../components/layout/profilePager";
import { profileNames, requestCreateProfile, type CreateProfilePreset } from "../components/profiles/CreateProfile";
import { type CreateWindowOptions } from "../store/windows";
import { engineProfile, isIncognitoProfile, resolveWindowId } from "../store/model";
import { engineIdOf, sharingProfiles } from "../store/profiles";
import { webviews } from "./webviews";

export function focus(windowId: string) {
  runWorkspaceCommand("setFocusedWindow", windowId);
  void focusWindow(windowId);
}

export function openWindow(options?: CreateWindowOptions): string {
  return runWorkspaceCommand("createWindow", options);
}

export function switchToTab(tabId: string) {
  const tab = readWorkspaceTab(tabId);
  if (!tab) return;
  runWorkspaceCommand("activate", tabId);
  if (tab.windowId !== readWorkspace("ui").ui.focusedWindowId) focus(tab.windowId);
}

export async function closeTab(tabId: string, successor?: string) {
  await closeNativeWorkspaceTab(tabId, successor);
}

export function toggleMute(tabId: string) {
  const tab = readWorkspaceTab(tabId);
  if (!tab) return;
  runWorkspaceCommand("setSiteMuted", tabId, !tab.muted);
  void webviews.get(tabId)?.setMuted(!tab.muted);
}

export function createProfile(windowId?: string, preset?: CreateProfilePreset): Promise<string | null> {
  return requestCreateProfile(windowId, preset);
}

export async function deleteProfile(profileId: string, windowId?: string) {
  const s = readWorkspace("profiles", "profileOrder");
  const profile = s.profiles[profileId];
  if (!profile || s.profileOrder.length <= 1) return;
  const sharing = sharingProfiles(s, profileId).map((id) => s.profiles[id]!.name);
  const { confirmed } = await confirm({
    title: `Delete “${profile.name}”?`,
    message: sharing.length
      ? `Its tabs will be closed. Its cookies, passwords, extensions, bookmarks and history stay with ${profileNames(sharing)}, which share them.`
      : `All data associated with this Profile will be removed. This action cannot be undone.${engineIdOf(profile) === "" ? await keptExtensionsNote() : ""}`,
    confirmTitle: "Delete Profile",
    destructive: true,
    windowId,
  });
  if (!confirmed) return;
  runWorkspaceCommand("deleteProfile", profileId);
}

async function keptExtensionsNote(): Promise<string> {
  const names = await listExtensions("").then(
    (list) => list.filter((e) => e.mayModify).map((e) => e.name),
    () => null,
  );
  if (names && !names.length) return "";
  return names ? ` Its extensions (${profileNames(names)}) stay installed on this Mac, turned off.` : " Its extensions stay installed on this Mac, turned off.";
}

export async function moveTabToProfile(tabId: string, target: string) {
  const tab = readWorkspaceTab(tabId);
  if (!tab || isIncognitoProfile(tab.profileId)) return;
  const profileId = target === "new" ? await createProfile(tab.windowId) : target;
  if (!profileId || profileId === tab.profileId) return;
  const shared = engineProfile(profileId) === engineProfile(tab.profileId);
  if (readWorkspace("settings").settings.warnBeforeMovingTabsToProfile && !shared) {
    const { confirmed, suppressed } = await confirm({
      title: "Move Tab to Profile?",
      message: "Moving tabs between profiles could result in some data being lost.",
      confirmTitle: "Move Tab",
      suppression: "Don't warn me again",
      windowId: tab.windowId,
    });
    if (suppressed) runWorkspaceCommand("updateSettings", { warnBeforeMovingTabsToProfile: false });
    if (!confirmed) return;
  }
  runWorkspaceCommand("moveTabToProfile", tabId, profileId);
}

export function switchProfile(windowId: string, profileId: string, animated = false) {
  if (animated) void switchProfilePager(windowId, profileId);
  else runWorkspaceCommand("switchProfile", windowId, profileId);
}

export function cycleProfile(windowId: string, delta: 1 | -1) {
  void stepProfilePager(windowId, delta);
}

export function openUrls(urls: string[], windowId?: string | null) {
  let target = resolveWindowId(readWorkspace("windows", "windowOrder", "ui"), windowId);
  for (const url of urls) {
    if (!target || readWorkspace("windows").windows[target]?.incognito) target = openWindow({ url });
    else runWorkspaceCommand("newTab", target, { url });
  }
}
