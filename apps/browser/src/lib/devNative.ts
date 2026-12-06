import { nativeSnapshot, nativeStoreStatus } from "@solara/store";
import { runNativeProbeCommand } from "./devWorkspace";

export function installDevNative(ac: object) {
  if (!__DEV__) return;
  Object.defineProperty(ac, "native", {
    value: {
      state() {
        const status = nativeStoreStatus();
        if (!status.active || status.frozen) return null;
        try {
          const snapshot = nativeSnapshot();
          return snapshot?.data ?? null;
        } catch {
          return null;
        }
      },
      status: nativeStoreStatus,
      command: runNativeProbeCommand,
    },
  });
}
