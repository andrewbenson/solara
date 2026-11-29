import { tabPool, windowNativeLayout } from "@solara/settings";
import { useState } from "react";
import { useTheme } from "../lib/theme";
import { useWindowId } from "../store/hooks";
import { useNativeWindowPreferences } from "./layout/windowLayout";
import { useNativePanePromptsTheme } from "./layout/nativePaneOverlays";
import { useFormColors } from "./settings/controls";
import { SplitToolbarPageFacts, useSplitToolbarTheme } from "./layout/SplitToolbarPageFacts";
import { FrozenPage } from "./layout/frozenPage";
import { NativePaneFallback, useNativePaneFallbacks } from "./layout/NativePaneFallback";
import { useContentServices } from "./ContentServices";
import { PooledPageProps } from "./PooledPageProps";
import { PaneContent } from "./PaneContent";
import "./layout/devExpose";


export function ContentCard({ small = false }: { small?: boolean }) {
  const windowId = useWindowId();
  const [nativeLayout] = useState(() => windowNativeLayout(windowId));
  if (nativeLayout) return <NativeContentGuests />;
  const { LegacyContentCard } = require("./LegacyContentCard") as typeof import("./LegacyContentCard");
  return <LegacyContentCard small={small} />;
}

function NativeContentGuests() {
  const windowId = useWindowId();
  const panes = useNativeWindowPreferences(windowId, (value) => value?.paneTabIds);
  const theme = useTheme();
  useContentServices();
  useNativePanePromptsTheme(true, windowId, theme, useFormColors());
  useSplitToolbarTheme(windowId, theme);
  const fallbacks = useNativePaneFallbacks(windowId);
  const tabIds = panes ?? [];
  const pool = tabPool;
  return (
    <>
      {Object.entries(fallbacks).map(([tabId, target]) => (
        <NativePaneFallback key={tabId} windowId={windowId} tabId={tabId} target={target}>
          <PaneContent windowId={windowId} tabId={tabId} shown nativeFallback />
        </NativePaneFallback>
      ))}
      {pool && tabIds.map((tabId) => <PooledPageProps key={tabId} pool={pool} tabId={tabId} />)}
      {tabIds.map((tabId) => <SplitToolbarPageFacts key={tabId} tabId={tabId} />)}
      {tabIds.map((tabId) => <FrozenPage key={tabId} windowId={windowId} tabId={tabId} headless />)}
    </>
  );
}
