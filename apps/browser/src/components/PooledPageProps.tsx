import { toEngineUrl } from "@solara/core";
import { memo, useEffect, useMemo } from "react";
import { opaqueCard } from "../lib/opaqueCard";
import { useTheme } from "../lib/theme";
import { useTabValue } from "../store/tabWatch";
import type { TabPool } from "@solara/settings";
import { currentPageContext } from "./pageEvents";
import { usePages } from "./layout/pageState";
import { usePagePresentationColor } from "./layout/windowLayout";

const pageTab = (t: { url?: string; navigation?: { seq: number } | null } | undefined) => ({ shownUrl: t?.url ?? "", navigationSeq: t?.navigation?.seq ?? null });

export const PooledPageProps = memo(function PooledPageProps({ pool, windowId, tabId }: { pool: TabPool; windowId: string; tabId: string }) {
  const { shownUrl, navigationSeq } = useTabValue(tabId, pageTab, (a, b) => a.shownUrl === b.shownUrl && a.navigationSeq === b.navigationSeq);
  const pageColor = usePagePresentationColor(windowId, tabId);
  const theme = useTheme();
  const contentsBackgroundColor = useMemo(() => opaqueCard(theme), [theme.card, theme.windowTint[0], theme.windowTint[1]]);
  const contextKey = usePages((s) => {
    const page = s.pages[tabId];
    return `${!!page?.wasNewTab}|${page?.newTabShown?.url ?? ""}`;
  });
  useEffect(() => {
    pool.setPageProps(tabId, { pageColor, contentsBackgroundColor, shownUrl: toEngineUrl(shownUrl), ...currentPageContext(tabId) });
  }, [pool, tabId, pageColor, contentsBackgroundColor, shownUrl, contextKey, navigationSeq]);
  return null;
});
