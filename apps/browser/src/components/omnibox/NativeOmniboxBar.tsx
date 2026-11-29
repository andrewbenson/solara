import { NativeOmnibox, type NativeOmniboxHandle, type NativeOmniboxVariant } from "@solara/settings";
import { useRef, useState } from "react";
import { StyleSheet, View } from "react-native";
import { commandBarFocus } from "../../lib/focusClaims";
import { useTheme } from "../../lib/theme";
import { useBrowser } from "../../store/browser";
import { useWindowId, useWindowProfileId } from "../../store/hooks";
import { useNativeBar, useThemeTokens } from "./nativeBar";
import { recordOmniboxFallback } from "./nativeActions";

export function NativeOmniboxBar({
  variant,
  tabId,
  initialText = "",
  opensTab,
  floating = false,
  panel,
  idle = false,
}: {
  variant: NativeOmniboxVariant;
  panel?: string;
  idle?: boolean;
  floating?: boolean;
  tabId: string;
  initialText?: string;
  opensTab?: boolean;
}) {
  const theme = useTheme();
  const windowId = useWindowId();
  const profileId = useWindowProfileId();
  const incognito = useBrowser((s) => !!s.windows[windowId]?.incognito);
  const currentUrl = useBrowser((s) => (opensTab ? "" : (s.tabs[tabId]?.url ?? "")));
  const themeProps = useThemeTokens(theme);
  const ref = useRef<NativeOmniboxHandle>(null);
  const [height, setHeight] = useState<number | null>(null);

  const props = useNativeBar({ ref, windowId, tabId, profileId, driverId: idle ? "" : `${windowId}:${variant}`, focusTag: commandBarFocus });
  const fallbackProbes = __DEV__ ? {
    onDone: (e: { nativeEvent: { nativeActions?: boolean } }) => recordOmniboxFallback("done", e.nativeEvent),
    onCancel: (e: { nativeEvent: { nativeActions?: boolean } }) => recordOmniboxFallback("cancel", e.nativeEvent),
  } : {};

  return (
    <View style={panel === undefined ? { height: height ?? undefined } : StyleSheet.absoluteFill} pointerEvents={panel === undefined ? "auto" : "box-none"}>
      <NativeOmnibox
        ref={ref}
        panel={panel}
        style={panel === undefined ? { flex: 1, minHeight: height ?? 1 } : StyleSheet.absoluteFill}
        windowId={windowId}
        tabId={tabId}
        profileId={profileId}
        variant={variant}
        floating={floating}
        opensTab={!!opensTab}
        initialText={initialText}
        incognito={incognito}
        currentUrl={currentUrl}
        dark={!!theme.dark}
        theme={themeProps}
        {...props}
        {...fallbackProbes}
        onBarLayout={(e) => setHeight(e.nativeEvent.height)}
      />
    </View>
  );
}
