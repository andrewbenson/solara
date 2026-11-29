import { requireNativeViewManager, requireOptionalNativeModule } from "expo-modules-core";
import { forwardRef, type ComponentType, type Ref } from "react";
import type { NativeSyntheticEvent, ViewProps } from "react-native";

export type NewTabDisposition = "current" | "newTab" | "backgroundTab" | "newWindow";
export type NewTabJourneyMark = "committed" | "focused" | "keystroke" | "suggestions" | "navigate" | "queryInvalidated";
export type NewTabMenuChoice = "cut" | "copy" | "paste" | "selectAll" | "pasteAndGo" | "copyURL";
export type NativeSuggestion = { kind: string } & Record<string, unknown>;

type Event<T> = NativeSyntheticEvent<T & { nativeActions?: boolean }>;

export type NativeNewTabProps = ViewProps & {
  windowId: string;
  tabId: string;
  onboarding: boolean;
  under: number;
  dark: boolean;
  theme: Record<string, string>;
  marks: { sun: string; back: string; front: string };
  driven?: boolean;
  offline?: boolean;
  onDriverState?(e: Event<{ json: string }>): void;
  onOpen?(e: Event<{ url: string; disposition: NewTabDisposition }>): void;
  onSwitch?(e: Event<{ tabId: string; url: string; disposition: NewTabDisposition }>): void;
  onAction?(e: Event<{ id: string }>): void;
  onExtension?(e: Event<{ suggestion: NativeSuggestion }>): void;
  onRemoveHistory?(e: Event<{ url: string }>): void;
  onChosen?(e: Event<{ suggestion: NativeSuggestion | null }>): void;
  onOpenChip?(e: Event<Record<string, never>>): void;
  onDictate?(e: Event<Record<string, never>>): void;
  onContextMenu?(e: Event<{ hasSelection: boolean; hasValue: boolean }>): void;
  onJourney?(e: Event<{ mark: NewTabJourneyMark; tabId?: string; query?: string; generation?: string; at?: number }>): void;
  onLatency?(e: Event<{ ms: number; query?: string; generation?: string }>): void;
  onIntro?(e: Event<Record<string, never>>): void;
  onBarLayout?(e: Event<{ height: number; headingHeight: number }>): void;
};

export type NativeNewTabHandle = {
  focus(): Promise<void>;
  applyMenu(choice: NewTabMenuChoice): Promise<void>;
  type(text: string): Promise<void>;
  clear(): Promise<void>;
  key(key: string, mods?: { metaKey?: boolean; altKey?: boolean; shiftKey?: boolean; ctrlKey?: boolean }): Promise<void>;
  select(start: number, end: number): Promise<void>;
  submit(): Promise<void>;
  driverState(): Promise<string>;
  measure(): Promise<{ x: number; y: number; width: number; height: number }>;
};

const native = requireOptionalNativeModule<{ available(): boolean }>("SolaraNewTab");

let availability: boolean | null = null;

export function nativeNewTabAvailable(): boolean {
  if (availability !== null) return availability;
  try {
    availability = !!native?.available();
  } catch {
    availability = false;
  }
  return availability;
}

let View: ComponentType<NativeNewTabProps & { ref?: Ref<NativeNewTabHandle> }> | null = null;

export const NativeNewTab = forwardRef<NativeNewTabHandle, NativeNewTabProps>(function NativeNewTab(props, ref) {
  View ??= requireNativeViewManager<NativeNewTabProps>("SolaraNewTab") as unknown as ComponentType<NativeNewTabProps & { ref?: Ref<NativeNewTabHandle> }>;
  return <View ref={ref} {...props} />;
});
