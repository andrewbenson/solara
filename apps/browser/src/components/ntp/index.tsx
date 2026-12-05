import { StyleSheet, View } from "react-native";
import { CheckInBanner } from "./CheckInBanner";
import { PersonalizeButton } from "./Personalize";
import { ReleaseNotesNotices } from "./Postcard";

export function NewTabExtras({ windowId, tabId, onboarding }: { windowId: string; tabId: string; onboarding: boolean }) {
  return (
    <View style={StyleSheet.absoluteFill} pointerEvents="box-none">
      <CheckInBanner windowId={windowId} tabId={tabId} onboarding={onboarding} />
      <PersonalizeButton windowId={windowId} />
      <ReleaseNotesNotices windowId={windowId} tabId={tabId} onboarding={onboarding} />
    </View>
  );
}
