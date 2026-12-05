import { SolaraHostedView } from "@solara/settings";
import { FileDropArea, WindowDragRegion } from "@solara/shell";
import { useEffect, useLayoutEffect, useMemo, useState } from "react";
import { Animated, Easing, Pressable, StyleSheet, Text, View } from "react-native";
import { layout, useTheme } from "../lib/theme";
import { useWindowId } from "../store/hooks";
import { SIDEBAR_FOOTER_DOWNLOADS, SIDEBAR_HEADER_WITH_FIELD, useAddressBarInSidebar, useNativeWindowPreferences } from "./layout/windowLayout";
import { DownloadsButton } from "./Downloads";
import { SidebarHeaderTools } from "./sidebar/AddressBar";
import { dismissHoverIn } from "./sidebar/hover";
import { ResizeHandle } from "./sidebar/ResizeHandle";
import { NativeSidebar, nativeSidebarShell, shellColumnFitsAddressBar } from "./sidebar/NativeSidebar";
import { useTabDrag } from "./layout/tabDrag";
import { useHover } from "./primitives";
import { installUpdateNow, UPDATE_PILL_BAND, UPDATE_PILL_HEIGHT, UPDATE_PILL_TEXT, updatePillTooltip, usePendingUpdate } from "../lib/pendingUpdate";

const GLOW_ROOM = 24;
const PROFILE_INDICATOR_X = 84;
const PROFILE_DOTS_HEIGHT = 41;

export function Sidebar({ width }: { width: number }) {
  const windowId = useWindowId();
  const addressBar = useAddressBarInSidebar();
  const [shellCapable] = useState(() => nativeSidebarShell(windowId));
  const shellColumn = shellCapable && shellColumnFitsAddressBar(addressBar);
  useLayoutEffect(() => dismissHoverIn(windowId), [windowId, shellColumn]);

  if (shellColumn) {
    return <NativeSidebar windowId={windowId} addressBar={addressBar} width={width} />;
  }
  return <SidebarFallback width={width} addressBar={addressBar} />;
}

function SidebarFallback({ width, addressBar }: { width: number; addressBar: boolean }) {
  const windowId = useWindowId();
  const current = useNativeWindowPreferences(windowId, (value) => value?.profileId);
  useLayoutEffect(() => dismissHoverIn(windowId), [windowId, current]);
  const header = addressBar ? SIDEBAR_HEADER_WITH_FIELD : layout.sidebarHeader;
  const hasDownloads = useNativeWindowPreferences(windowId, (value) => value?.hasDownloads === true);
  const dots = useNativeWindowPreferences(windowId, (value) => (value?.profileChrome?.dots.length ?? 0) > 1);
  const footerDownloads = addressBar && hasDownloads;
  const pending = usePendingUpdate();
  const footerRow = dots || footerDownloads ? PROFILE_DOTS_HEIGHT : 0;
  const footer = footerRow + (pending ? UPDATE_PILL_BAND : 0);

  return (
    <FileDropArea windowId={windowId} style={{ width, height: "100%" }}>
      <View
        style={{
          position: "absolute",
          left: 0,
          right: 0,
          top: header - GLOW_ROOM,
          bottom: footer,
          overflow: dots ? "hidden" : "visible",
        }}
      >
        <NativeSidebar windowId={windowId} addressBar={addressBar} />
      </View>

      {pending ? <UpdatePill bottom={footerRow + UPDATE_PILL_BAND - UPDATE_PILL_HEIGHT} tooltip={updatePillTooltip(pending)} /> : null}

      {footerRow ? (
        <View style={{ position: "absolute", left: 0, right: 0, bottom: 0, height: footerRow }}>
          {dots ? <SolaraHostedView kind="compatibilityProfileDots" windowId={windowId} style={StyleSheet.absoluteFill} /> : null}
          {footerDownloads ? (
            <View style={{ position: "absolute", left: layout.sidebarInset, bottom: SIDEBAR_FOOTER_DOWNLOADS.bottom }}>
              <DownloadsButton windowId={windowId} />
            </View>
          ) : null}
        </View>
      ) : null}

      <View style={{ height: header }}>
        <WindowDragRegion style={StyleSheet.absoluteFill} />
        {addressBar ? (
          <SidebarHeaderTools width={width} />
        ) : (
          <View pointerEvents="box-none" style={{ height: layout.sidebarHeader, flexDirection: "row", alignItems: "flex-start", paddingLeft: PROFILE_INDICATOR_X, paddingRight: 7, paddingTop: 27 - 17 }}>
            <SolaraHostedView kind="compatibilityProfileIndicator" windowId={windowId} style={{ width: Math.max(0, width - PROFILE_INDICATOR_X - 7 - (hasDownloads ? 36 : 0)), height: 35 }} />
            <View pointerEvents="none" style={{ flex: 1 }} />
            {hasDownloads ? <DownloadsButton windowId={windowId} /> : null}
          </View>
        )}
      </View>

      <ResizeHandle windowId={windowId} />
      <WindowDropHighlight />
    </FileDropArea>
  );
}

function UpdatePill({ bottom, tooltip }: { bottom: number; tooltip: string }) {
  const theme = useTheme();
  const ink = theme.dark ? "255,255,255" : "0,0,0";
  const { hovered, hoverProps } = useHover();
  return (
    <View {...hoverProps} tooltip={tooltip} style={{ position: "absolute", left: 8, right: 8, bottom, height: UPDATE_PILL_HEIGHT }}>
      <Pressable accessibilityRole="button" accessibilityLabel={UPDATE_PILL_TEXT} onPress={installUpdateNow}>
        {({ pressed }) => (
          <View
            style={{
              height: UPDATE_PILL_HEIGHT,
              borderRadius: UPDATE_PILL_HEIGHT / 2,
              borderWidth: 0.5,
              borderColor: `rgba(${ink},${theme.dark ? 0.08 : 0.05})`,
              backgroundColor: `rgba(${ink},${pressed ? (theme.dark ? 0.2 : 0.13) : hovered ? (theme.dark ? 0.15 : 0.1) : theme.dark ? 0.1 : 0.06})`,
              alignItems: "center",
              justifyContent: "center",
              paddingHorizontal: 8,
            }}
          >
            <Text numberOfLines={1} style={{ fontSize: 12, fontWeight: "500", color: theme.textPrimary }}>
              {UPDATE_PILL_TEXT}
            </Text>
          </View>
        )}
      </Pressable>
    </View>
  );
}

function WindowDropHighlight() {
  const windowId = useWindowId();
  const theme = useTheme();
  const over = useTabDrag((d) => d.overWindow === windowId);
  const glow = useMemo(() => new Animated.Value(0), []);
  useEffect(() => {
    Animated.timing(glow, { toValue: over ? 1 : 0, duration: 140, easing: Easing.out(Easing.quad), useNativeDriver: true }).start();
  }, [over]);
  return (
    <Animated.View
      pointerEvents="none"
      style={{
        position: "absolute",
        left: 5,
        right: 5,
        top: 44,
        bottom: 6,
        borderRadius: 10,
        borderWidth: 1.5,
        borderColor: theme.accent,
        backgroundColor: theme.dark ? "rgba(255,255,255,0.06)" : "rgba(0,0,0,0.04)",
        opacity: glow,
      }}
    />
  );
}
