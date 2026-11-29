import { windowLayoutPreferences, type ToolbarClick } from "@solara/settings";
import { useEffect, useMemo, useRef } from "react";
import { toolbarFallbackClick, toolbarStyle, useToolbarPageFacts, useToolbarUpdate } from "../NativeToolbar";
import { useTheme } from "../../lib/theme";
import { addNativeSettingsHandlers } from "../settings/nativeSettings";
import { dropSplitToolbarPage, feedSplitToolbarPage, useNativeSplitChrome } from "./nativeSplitChrome";
import { setToolbarExtensionsWidth } from "./windowLayout";

const noHandle = () => null;
addNativeSettingsHandlers({
  "split.toolbarExtensionWidth": setToolbarExtensionsWidth,
  "split.toolbarClick": (windowId: string, tabId: string, click: ToolbarClick) => {
    if (windowLayoutPreferences(windowId)?.paneTabIds.includes(tabId)) {
      void toolbarFallbackClick(windowId, tabId, click, noHandle);
    }
  },
});

export function useSplitToolbarTheme(windowId: string, theme: ReturnType<typeof useTheme>, fallback?: Parameters<typeof useNativeSplitChrome>[3]) {
  const update = useToolbarUpdate();
  const style = useMemo(() => ({ ...toolbarStyle(theme), update }), [theme, update]);
  useNativeSplitChrome(windowId, true, theme, fallback, style);
}

export function SplitToolbarPageFacts({ tabId }: { tabId: string }) {
  const json = JSON.stringify(useToolbarPageFacts(tabId));
  const owner = useRef({});
  useEffect(() => feedSplitToolbarPage(tabId, json, owner.current), [tabId, json]);
  useEffect(() => {
    const token = owner.current;
    return () => dropSplitToolbarPage(tabId, token);
  }, [tabId]);
  return null;
}
