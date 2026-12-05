import { useShortcutHint, withShortcut } from "../lib/commandShortcuts";
import { Surface } from "@solara/shell";
import { memo, useEffect, useRef } from "react";
import { Animated, Easing, StyleSheet, View } from "react-native";
import { hex, useTheme } from "../lib/theme";
import { useNativeWindowPreferences } from "./layout/windowLayout";
import type { FindState } from "../store/types";
import { NativeFindBarView } from "@solara/settings";

export const FindBar = memo(function FindBar({ tabId, windowId }: { tabId: string; windowId: string }) {
  const find = useNativeWindowPreferences(windowId, (value) => value?.findByTab?.[tabId]);
  if (!find?.open) return null;
  return <FindBarPanel key={tabId} windowId={windowId} tabId={tabId} find={find} />;
});

function FindBarPanel({ windowId, tabId, find }: { windowId: string; tabId: string; find: FindState }) {
  const previousHint = useShortcutHint("findPrevious");
  const nextHint = useShortcutHint("findNext");
  const theme = useTheme();
  const appear = useRef(new Animated.Value(0)).current;
  useEffect(() => {
    Animated.timing(appear, { toValue: 1, duration: 160, easing: Easing.out(Easing.cubic), useNativeDriver: true }).start();
  }, []);
  const nativeState = JSON.stringify({
    query: find.query,
    count: find.count,
    active: find.active,
    replace: !!find.replace,
    note: null,
    noteError: false,
    focusRequest: find.focusRequest ?? 0,
    previousTooltip: withShortcut("Previous", previousHint),
    nextTooltip: withShortcut("Next", nextHint),
    dark: !!theme.dark,
    theme: { textPrimary: theme.textPrimary, textSecondary: theme.textSecondary, placeholder: theme.placeholder, selection: theme.selection, toolbarHover: theme.toolbarHover, toolbarPressed: theme.toolbarPressed, icon: theme.icon, iconDisabled: theme.iconDisabled, rowHover: theme.rowHover },
  });

  return (
    <Animated.View
      style={{
        position: "absolute",
        top: 10,
        right: 12,
        opacity: appear,
        transform: [{ translateY: appear.interpolate({ inputRange: [0, 1], outputRange: [-6, 0] }) }],
      }}
    >
      <Surface
        fill={hex(theme.panel)}
        cornerRadius={12}
        borderColor={hex(theme.panelBorder)}
        borderWidth={0.5}
        shadowColor="#000000"
        shadowOpacity={theme.panelShadowOpacity}
        shadowRadius={16}
        shadowOffset={[0, 6]}
        style={{ width: 340 }}
      >
        <View style={{ height: find.replace ? 79 : 40 }}>
          <NativeFindBarView style={StyleSheet.absoluteFill} windowId={windowId} tabId={tabId} state={nativeState} />
        </View>
      </Surface>
    </Animated.View>
  );
}
