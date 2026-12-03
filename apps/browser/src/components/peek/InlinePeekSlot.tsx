import { requireNativeViewManager } from "expo-modules-core";
import { useState } from "react";
import { StyleSheet, View, type NativeSyntheticEvent, type ViewProps } from "react-native";
import { useTheme } from "../../lib/theme";
import { TabWebView } from "../InlinePage";
import { PageOverlays } from "../PaneContent";
import { backdropLook } from "../layout/ShellBackdrop";
import { NO_TOOLBAR } from "../layout/geometry";

type Placement = { tabId: string; sourceId: string; width: number; height: number; fullscreen: boolean };

const Slot = requireNativeViewManager<ViewProps & {
  windowId: string;
  backdrop: string;
  onPlacement(event: NativeSyntheticEvent<Placement | { tabId: null }>): void;
}>("SolaraWindowShell", "InlinePeekSlotView");

export function InlinePeekSlot({ windowId }: { windowId: string }) {
  const theme = useTheme();
  const [placement, setPlacement] = useState<Placement | null>(null);
  return (
    <Slot windowId={windowId} backdrop={JSON.stringify(backdropLook(theme))} style={StyleSheet.absoluteFill}
      onPlacement={({ nativeEvent }) => setPlacement(nativeEvent.tabId === null ? null : nativeEvent)}>
      {placement && (
        <View key={placement.tabId} nativeID={placement.tabId} collapsable={false} style={{ width: placement.width, height: placement.height }}>
          <TabWebView windowId={windowId} tabId={placement.tabId} visible warm={false} neighbour={false} peekOf={placement.sourceId} />
          <PageOverlays tabId={placement.tabId} windowId={windowId} geometry={NO_TOOLBAR} toolbar={false} fullscreen={placement.fullscreen} newTabShown={false} cliPill peek />
        </View>
      )}
    </Slot>
  );
}
