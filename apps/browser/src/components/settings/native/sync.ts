import { type SettingsHandler } from "@solara/settings";
import {
  addRemoteProfile,
  chooseSyncFolder,
  DATA_TYPES,
  enterRecoveryPhrase,
  removeRemoteProfileForSettings,
  resolveHeldPasswords,
  setProfileSynced,
  setTypeSynced,
  stopSyncForSettings,
  moveSyncFolder,
  syncNow,
  turnOnSync,
} from "../../../sync/engine";

type DataType = (typeof DATA_TYPES)[number]["id"];

export const syncHandlers: Record<string, SettingsHandler> = {
  "sync.chooseFolder": () => chooseSyncFolder().catch(() => null),
  "sync.turnOn": async (folder: string, inspectionID?: string) => {
    const result = await turnOnSync(folder, inspectionID);
    return "error" in result ? result.error : null;
  },
  "sync.enterRecoveryPhrase": (folder: string, text: string) => enterRecoveryPhrase(folder, text),
  "sync.stop": (deleteData: boolean, generation: number, device: string) => stopSyncForSettings(deleteData, generation, device),
  "sync.moveFolder": moveSyncFolder,
  "sync.syncNow": () => syncNow(),
  "sync.setTypeSynced": (type: DataType, on: boolean) => setTypeSynced(type, on),
  "sync.setProfileSynced": (profileId: string, on: boolean) => setProfileSynced(profileId, on),
  "sync.addRemoteProfile": (syncId: string) => void addRemoteProfile(syncId),
  "sync.removeRemoteProfile": (syncId: string, token: string, generation: number, device: string) => removeRemoteProfileForSettings(syncId, token, generation, device),
  "sync.resolveHeldPasswords": (profileId: string, restore: boolean) => resolveHeldPasswords(profileId, restore ? "restore" : "confirm"),
};
