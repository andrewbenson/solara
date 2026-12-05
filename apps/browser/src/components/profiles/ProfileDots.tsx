import { useState } from "react";
import { Pressable, View } from "react-native";
import { switchProfilePager } from "@solara/settings";
import { useTheme } from "../../lib/theme";
import { useNativeWindowPreferences } from "../layout/windowLayout";
import { useHover } from "../primitives";
import { TooltipAbove } from "../TooltipAbove";

export const PROFILE_DOTS_HEIGHT = 41;
const CELL = 12;
const DOT = 6;
const BAND = 28;
const SELECTED = 0.85;
const HOVERED = 0.4;
const IDLE = 0.2;
const DOT_CENTER_TO_TOOLTIP = 18.25;

export function useProfileDotsShown(windowId: string) {
  return useNativeWindowPreferences(windowId, (value) => (value?.profileChrome?.dots.length ?? 0) > 1);
}

export function ProfileDots({ windowId }: { windowId: string }) {
  const preferences = useNativeWindowPreferences(windowId, (value) => value);
  const dots = preferences?.profileChrome?.dots ?? [];
  return (
    <View style={{ height: PROFILE_DOTS_HEIGHT, alignItems: "center" }}>
      <View style={{ marginTop: (PROFILE_DOTS_HEIGHT - 3 - BAND) / 2, height: BAND, flexDirection: "row" }}>
        {dots.map(({ id, name }) => (
          <Dot key={id} id={id} name={name} windowId={windowId} selected={id === preferences?.profileId} />
        ))}
      </View>
    </View>
  );
}

function Dot({ id, name, windowId, selected }: { id: string; name: string; windowId: string; selected: boolean }) {
  const theme = useTheme();
  const { hovered, hoverProps } = useHover();
  const [pressed, setPressed] = useState(false);
  if (pressed && !hovered) setPressed(false);
  const opacity = selected ? SELECTED : hovered ? HOVERED : IDLE;
  return (
    <View {...hoverProps}>
      <TooltipAbove text={name} active={hovered && !pressed} centerX={CELL / 2} bottom={BAND / 2 + DOT_CENTER_TO_TOOLTIP} />
      <Pressable
        accessible
        accessibilityState={{ selected }}
        accessibilityRole="button"
        accessibilityLabel={name}
        onPress={() => {
          setPressed(true);
          void switchProfilePager(windowId, id);
        }}
      >
        <View style={{ width: CELL, height: BAND, alignItems: "center", justifyContent: "center" }}>
          <View style={{ width: DOT, height: DOT, borderRadius: DOT / 2, backgroundColor: theme.dark ? "#FFFFFF" : "#000000", opacity }} />
        </View>
      </Pressable>
    </View>
  );
}
