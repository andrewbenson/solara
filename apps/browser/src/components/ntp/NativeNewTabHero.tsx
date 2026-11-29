import { NativeNewTab, type NativeNewTabHandle } from "@solara/settings";
import { useRef, useState } from "react";
import { StyleSheet } from "react-native";
import { heroBarFocus } from "../../lib/focusClaims";
import type { Theme } from "../../lib/theme";
import { useNativeBar, useThemeTokens } from "../omnibox/nativeBar";

export type HeroLayout = { height: number; headingHeight: number };

export function NativeNewTabHero({
  windowId,
  tabId,
  onboarding,
  onIntro,
  under,
  theme,
  marks,
  onLayout,
}: {
  windowId: string;
  tabId: string;
  onboarding: boolean;
  onIntro(): void;
  under: number;
  theme: Theme;
  marks: { sun: string; back: string; front: string };
  onLayout(layout: HeroLayout): void;
}) {
  const ref = useRef<NativeNewTabHandle>(null);
  const [profileId, setProfileId] = useState("");
  const themeProps = useThemeTokens(theme);
  const props = useNativeBar({ ref, windowId, tabId, profileId, driverId: `${windowId}:hero`, focusTag: heroBarFocus(tabId) });

  return (
    <NativeNewTab
      ref={ref}
      style={StyleSheet.absoluteFill}
      windowId={windowId}
      tabId={tabId}
      onboarding={onboarding}
      onProfile={(e) => setProfileId(e.nativeEvent.profileId)}
      onIntro={onIntro}
      under={under}
      dark={!!theme.dark}
      theme={themeProps}
      marks={marks}
      {...props}
      onBarLayout={(e) => onLayout({ height: e.nativeEvent.height, headingHeight: e.nativeEvent.headingHeight })}
    />
  );
}
