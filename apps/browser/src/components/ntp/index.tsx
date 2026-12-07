import { StyleSheet, View } from "react-native";
import { CheckInBanner } from "./CheckInBanner";
import { PersonalizeButton } from "./Personalize";
import { ReleaseNotesNotices } from "./Postcard";

export function NewTabExtras({ windowId, tabId }: { windowId: string; tabId: string }) {
  return (
    <View style={StyleSheet.absoluteFill} pointerEvents="box-none">
      <CheckInBanner windowId={windowId} tabId={tabId} />
      <PersonalizeButton windowId={windowId} />
      <ReleaseNotesNotices windowId={windowId} tabId={tabId} />
    </View>
  );
}
