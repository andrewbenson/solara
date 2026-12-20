import { installPageReportWriter, freezeNativeStore, nativeDispatch, nativeStoreModulePresent, nativeStoreStatus, useNativeSyncOrigins, type DispatchResponse, type StoreCommand } from "@solara/store";
import { syncRedesign } from "../sync/redesignSwitch";
import { applyingFromSync } from "./syncOrigin";

let handedOff = false;
let refused = false;
let safeMode: "option" | "failedLaunches" | null = null;
let taggingSyncOrigins = false;
let busyWrites = 0;

export const nativeBusyWrites = () => busyWrites;
export function nativeOwnsWorkspace() {
  if (refused) return false;
  const status = nativeStoreStatus();
  return status.active && !status.frozen;
}
export const nativeStoreActive = nativeOwnsWorkspace;
export const dataFolderHandedOff = () => handedOff;
export const nativeSafeMode = () => safeMode !== null;
export const nativeSafeModeAfterFailedLaunches = () => safeMode === "failedLaunches";

export function startNativeStore(): { active: boolean; reason?: string; modulePresent: boolean } {
  const status = nativeStoreStatus();
  const active = status.active && !status.frozen;
  refused = false;
  handedOff = !status.active && status.handedOff === true;
  safeMode = status.safeMode ?? null;
  if (status.syncRedesign !== undefined) syncRedesign.on = status.syncRedesign;
  taggingSyncOrigins = active && syncRedesign.on && useNativeSyncOrigins(true);
  const modulePresent = nativeStoreModulePresent();
  if (active) return { active, modulePresent };
  return { active, reason: status.active ? "the native store is frozen" : status.reason, modulePresent };
}

export function standDown() {
  refused = true;
  freezeNativeStore();
}

export class NativeStoreBusy extends Error {
  constructor() {
    super("a user transaction is open in the native store; sync retries from fresh state");
  }
}

export function nativeWrite(commands: StoreCommand | StoreCommand[]): DispatchResponse | null {
  if (!nativeOwnsWorkspace()) return null;
  const response = nativeDispatch(commands, { fromSync: taggingSyncOrigins && applyingFromSync() });
  if (response.busy) {
    busyWrites++;
    throw new NativeStoreBusy();
  }
  if (response.error) {
    const listed = Array.isArray(commands) ? commands : [commands];
    if (listed.some(({ name }) => name === "createProfile" || name === "updateProfile" || name === "deleteProfile")) throw new Error(response.error);
    console.warn("The native store refused", commands, response.error);
  }
  return response;
}

export function confirmNativeProfileDeletion(id: string) {
  if (!nativeStoreModulePresent()) throw new Error("Profile deletion requires the native confirmation ledger. This build cannot safely delete a profile.");
  const response = nativeWrite({ name: "deleteProfile", args: [id] });
  if (!response?.effects?.some((effect) => effect.type === "profileDeleted" && effect.profileId === id)) {
    throw new Error("The native store could not confirm profile deletion. Retry when it is available.");
  }
}

export function nativeTransaction(run: () => void) {
  nativeWrite({ name: "beginTransaction", args: [] });
  try {
    run();
  } finally {
    nativeWrite({ name: "endTransaction", args: [] });
  }
}

installPageReportWriter(nativeWrite);
