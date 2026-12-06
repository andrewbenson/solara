import { replicaDetached } from "../store/replicaMode";
import { refusePersistence } from "./persistLatch";
import { useBrowser } from "../store/browser";
import { flushNativeStore, nativeStoreStatus } from "@solara/store";
import * as nativeSettings from "@solara/settings";
import { Alert } from "react-native";
import {
  attachReplica,
  dataFolderHandedOff,
  hydrateFromNative,
  nativeOwnsWorkspace,
  standDown,
  startNativeStore,
} from "../store/nativeStore";

export function flushPersistence() {
  if (nativeOwnsWorkspace()) flushNativeStore();
}

export function startPersistence() {
  const store = startNativeStore();
  if (dataFolderHandedOff()) {
    refusePersistence("another instance is using this data folder");
    console.warn("Another instance is using this data folder; this one saves nothing.");
    return () => {};
  }
  if (!nativeOwnsWorkspace()) return savesNothing(store.modulePresent ? (store.reason ?? "the native store is frozen") : "the native store module is missing");
  if (replicaDetached) {
    const failure = nativeStoreStatus().debugStartupRefusal;
    if (failure) return savesNothing(failure === "null" ? "it returned no workspace" : "its snapshot couldn't be read");
    return () => {};
  }
  if (nativeOwnsWorkspace()) {
    let hydrated = false;
    try {
      hydrated = hydrateFromNative(useBrowser);
    } catch (error) {
      return savesNothing(`its snapshot couldn't be read: ${String(error)}`);
    }
    if (!hydrated) return savesNothing("it returned no workspace");
    attachReplica(useBrowser);
    return () => {};
  }
}

function savesNothing(reason: string) {
  refusePersistence(`the native store: ${reason}`);
  standDown();
  const message = `The native store isn't available (${reason}), so this window saves nothing. Quit and relaunch; your data is unchanged.`;
  console.error(message);
  let shown: boolean | null = null;
  try {
    shown = nativeSettings.nativePresentStoreUnavailable?.(reason) ?? null;
  } catch (error) {
    console.warn("Couldn't show the store-unavailable window", error);
  }
  if (shown) return () => {};
  try {
    Alert.alert("Your tabs couldn't load", message);
  } catch {}
  return () => {};
}
