import { requireNativeViewManager } from "expo-modules-core";
import type { ComponentType } from "react";
import type { ViewProps } from "react-native";

export type NativeFindBarProps = ViewProps & { windowId: string; tabId: string; state: string };

let View: ComponentType<NativeFindBarProps> | null = null;

export function NativeFindBarView(props: NativeFindBarProps) {
  View ??= requireNativeViewManager<NativeFindBarProps>("SolaraFindBar") as ComponentType<NativeFindBarProps>;
  return <View {...props} />;
}
