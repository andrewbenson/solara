import "./components/layout/nativeDockEvents";
import { windowNativeLayout } from "@solara/settings";
import { useState } from "react";
import { StyleSheet, View } from "react-native";
import { CommandPanel } from "./components/CommandPanel";
import { ContentCard } from "./components/ContentCard";
import { isUtilityWindowId } from "./components/settings/windows";
import { OnboardingOverlay } from "./components/onboarding";
import { NativeTopStripFeed } from "./components/layout/NativeTopStrip";
import { NativeSidebar } from "./components/sidebar/NativeSidebar";
import { useShellModal } from "./components/layout/shellModal";
import { ShellBackdrop } from "./components/layout/ShellBackdrop";
import { LittleSolaraWindow } from "./components/littleSolara/LittleSolaraWindow";
import { ThemeScope } from "./lib/theme";
import { WindowContext } from "./store/hooks";
import { useGuestWindowWidth, useGuestLayoutPreferences } from "./components/layout/windowLayout";
import { useNativeWindowAnchors } from "./components/layout/nativeWindowAnchors";

export function WindowRoot({ windowId, kind }: { windowId: string; kind: string }) {
  if (isUtilityWindowId(windowId) || (kind !== "browser" && kind !== "small")) return null;
  return <BrowserWindowRoot windowId={windowId} kind={kind} />;
}

function BrowserWindowRoot({ windowId, kind }: { windowId: string; kind: string }) {
  return (
    <WindowContext.Provider value={windowId}>
      <ThemeScope>{kind === "small" ? <LittleSolaraWindow /> : <BrowserWindow windowId={windowId} />}</ThemeScope>
    </WindowContext.Provider>
  );
}

function BrowserWindow({ windowId }: { windowId: string }) {
  const [nativeLayout] = useState(() => windowNativeLayout(windowId));
  if (nativeLayout) return <NativeBrowserWindow windowId={windowId} />;
  const { LegacyWindow } = require("./LegacyWindow") as typeof import("./LegacyWindow");
  return <LegacyWindow />;
}

function NativeBrowserWindow({ windowId }: { windowId: string }) {
  useNativeWindowAnchors(windowId);
  const width = useGuestWindowWidth(windowId);
  return (
    <View testID={`solara-window-guest.${windowId}`} pointerEvents="box-none" style={StyleSheet.absoluteFill}>
      <ShellBackdrop shell />
      <NativeLayoutGuests windowId={windowId} />
      <CommandPanel windowWidth={width} />
      <OnboardingOverlay />
    </View>
  );
}

function NativeLayoutGuests({ windowId }: { windowId: string }) {
  const preferences = useGuestLayoutPreferences(windowId);
  return (
    <>
      <NativeShellModal windowId={windowId} />
      <ContentCard />
      {preferences && (preferences.topTabs ? <NativeTopStripFeed windowId={windowId} /> : <NativeSidebar windowId={windowId} addressBar={preferences.addressBar} headless />)}
    </>
  );
}

function NativeShellModal({ windowId }: { windowId: string }) {
  useShellModal(windowId);
  return null;
}
