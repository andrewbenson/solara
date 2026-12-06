import { toEngineUrl } from "@solara/core";
import { memo, useEffect, useMemo } from "react";
import { opaqueCard } from "../lib/opaqueCard";
import { useTheme } from "../lib/theme";
import { useNativeTabProjection } from "../store/workspaceReads";
import type { TabPool } from "@solara/settings";
import { usePagePresentationColor } from "./layout/windowLayout";

const pageTab = (t: { url?: string } | undefined) => t?.url ?? "";

export const PooledPageProps = memo(function PooledPageProps({ pool, windowId, tabId }: { pool: TabPool; windowId: string; tabId: string }) {
  const shownUrl = useNativeTabProjection(tabId, pageTab);
  const pageColor = usePagePresentationColor(windowId, tabId);
  const theme = useTheme();
  const contentsBackgroundColor = useMemo(() => opaqueCard(theme), [theme.card, theme.windowTint[0], theme.windowTint[1]]);
  useEffect(() => {
    pool.setPageProps(tabId, { pageColor, contentsBackgroundColor, shownUrl: toEngineUrl(shownUrl) });
  }, [pool, tabId, pageColor, contentsBackgroundColor, shownUrl]);
  return null;
});
