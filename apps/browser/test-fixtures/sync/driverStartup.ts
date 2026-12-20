import { SyncNative } from "@solara/sync";
import { startSync } from "./engine";

export function startPairingSync() {
  if (SyncNative?.nativeSyncEnabled?.() === true) startSync();
}
