import { requireNativeViewManager } from "expo-modules-core";
import type { ComponentType } from "react";
import { StyleSheet, type ViewProps } from "react-native";

type Props = ViewProps & { input: string; peekRight: number };
let Host: ComponentType<Props> | undefined;

export function SplitFallback({ windowId, tabId, peekRight = 0 }: { windowId: string; tabId?: string; peekRight?: number }) {
  Host ??= requireNativeViewManager<Props>("SolaraSidebarDrag") as ComponentType<Props>;
  return <Host input={JSON.stringify([windowId, tabId ?? null])} peekRight={peekRight} style={StyleSheet.absoluteFill} />;
}
