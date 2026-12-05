import { WindowProfile as NativeWindowProfile } from "@solara/shell";
import { useWindowId } from "../../store/hooks";
import { profilePagerNative } from "@solara/settings";
import { useNativeWindowPreferences } from "./windowLayout";

export function WindowProfile() {
  const windowId = useWindowId();
  if (profilePagerNative(windowId)) return null;
  return <ReactWindowProfile windowId={windowId} />;
}

function ReactWindowProfile({ windowId }: { windowId: string }) {
  const profile = useNativeWindowPreferences(windowId, (value) => value && ({
    profile: value.engineProfile, selection: value.profileId, neighbours: value.neighbouringEngineProfiles,
  }));
  return profile ? <NativeWindowProfile {...profile} style={{ position: "absolute", width: 0, height: 0 }} /> : null;
}
