import { newTabSources, type NewTabMenuChoice } from "@solara/settings";
import { readDocument } from "@solara/shell";
import { useEffect, useRef, useState, type RefObject } from "react";
import { findNodeHandle } from "react-native";
import { claimFocusTag } from "../../lib/focusClaims";
import { perfProbeEnabled } from "../../lib/perfProbe";
import type { Theme } from "../../lib/theme";
import { useBrowser } from "../../store/browser";
import { journeyBarCommitted, journeyBarFocused, journeyKeystroke, journeyNavigate, journeySuggestions, journeyQueryInvalidated } from "../../lib/perfMarks";
import { sampleOmniboxLatency } from "../../lib/perfMarks";
import { useOmniboxDriver } from "./devDriver";
import { recordOmniboxFallback, type NativeActionOwnership } from "./nativeActions";
import { startWorkspaceSources } from "./workspaceSources";

const benchOffline = readDocument("bench-offline") !== null;

export function themeTokens(theme: Theme): Record<string, string> {
  const out: Record<string, string> = {};
  for (const [key, value] of Object.entries(theme)) if (typeof value === "string") out[key] = value;
  return out;
}

function usePublishSources(windowId: string, profileId: string) {
  useEffect(() => {
    if (!profileId) return;
    return startWorkspaceSources(windowId, profileId, useBrowser, newTabSources);
  }, [windowId, profileId]);
}

export function useThemeTokens(theme: Theme): Record<string, string> {
  const [tokens] = useState(() => new Map<Theme, Record<string, string>>());
  let found = tokens.get(theme);
  if (!found) tokens.set(theme, (found = themeTokens(theme)));
  return found;
}

export type NativeBarHandle = {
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

type Event<T> = { nativeEvent: T & NativeActionOwnership };

export function useNativeBar({
  ref,
  windowId,
  tabId,
  profileId,
  driverId,
  focusTag,
}: {
  ref: RefObject<NativeBarHandle | null>;
  windowId: string;
  tabId: string;
  profileId: string;
  driverId: string;
  focusTag: string;
}) {
  usePublishSources(windowId, profileId);
  const claim = () => claimFocusTag(windowId, focusTag, () => findNodeHandle(ref.current as never));

  const driverState = useRef<Record<string, unknown>>({ items: [] });
  const refreshState = () => void ref.current?.driverState().then((s) => (driverState.current = JSON.parse(s) as Record<string, unknown>), () => {});
  useOmniboxDriver(driverId, {
    type: (text) => void ref.current?.type(text).then(refreshState),
    clear: () => void ref.current?.clear().then(refreshState),
    key: (key, mods) => void ref.current?.key(key, mods).then(refreshState),
    select: (start, end) => void ref.current?.select(start, end),
    submit: () => void ref.current?.submit(),
    applyMenu: (choice) => void ref.current?.applyMenu(choice).then(refreshState),
    measure: () => ref.current?.measure() ?? Promise.resolve({ x: 0, y: 0, width: 0, height: 0 }),
    state: () => driverState.current,
  });

  const fallback = (name: string) => (e: Event<object>) => recordOmniboxFallback(name, e.nativeEvent);
  const fallbackProbes = __DEV__ ? {
    onOpen: fallback("open"),
    onSwitch: fallback("switch"),
    onAction: fallback("action"),
    onExtension: fallback("extension"),
    onRemoveHistory: fallback("removeHistory"),
    onOpenChip: fallback("openChip"),
    onDictate: fallback("dictate"),
    onContextMenu: fallback("contextMenu"),
  } : {};

  const props = {
    driven: __DEV__ || perfProbeEnabled,
    offline: benchOffline,
    onDriverState: (e: Event<{ json: string }>) => (driverState.current = JSON.parse(e.nativeEvent.json) as Record<string, unknown>),
    ...fallbackProbes,
    onJourney: (e: Event<{ mark: string; tabId?: string; query?: string; generation?: string; at?: number }>) => {
      const mark = e.nativeEvent.mark;
      if (mark === "committed") journeyBarCommitted(tabId);
      else if (mark === "focused") {
        claim();
        journeyBarFocused(tabId);
      } else if (mark === "keystroke") journeyKeystroke(e.nativeEvent.tabId ?? tabId, e.nativeEvent.query, e.nativeEvent.generation);
      else if (mark === "suggestions") journeySuggestions(e.nativeEvent.tabId ?? tabId, e.nativeEvent.query, e.nativeEvent.generation, e.nativeEvent.at);
      else if (mark === "navigate") journeyNavigate(tabId);
      else if (mark === "queryInvalidated") journeyQueryInvalidated(e.nativeEvent.tabId ?? tabId, e.nativeEvent.generation);
    },
    onLatency: (e: Event<{ ms: number; query?: string; generation?: string }>) => sampleOmniboxLatency(e.nativeEvent.ms, e.nativeEvent.query, e.nativeEvent.generation),
  };
  return props;
}
