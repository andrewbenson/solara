import { NativeSitePanelView } from "@solara/settings";
import { useEffect, useRef, useState } from "react";
import { StyleSheet } from "react-native";
import { useTheme } from "../../lib/theme";
import { usePage } from "../layout/pageState";
import { useThemeTokens } from "../omnibox/nativeBar";
import { siteControlsMounted } from "../overlayGates";

type Rect = [number, number, number, number];

type SiteControlsProps = { tabId: string; open: boolean; right?: number; left?: number; top: number };

function useNativeSiteControlsShown(open: boolean) {
  const [latched, setLatched] = useState(open);
  const current = useRef(open);
  current.current = open;
  useEffect(() => { if (open) setLatched(true); }, [open]);
  return { shown: siteControlsMounted(open, latched), onClosed: () => { if (!current.current) setLatched(false); } };
}

export function SiteControls({ tabId, open, right, left, top }: SiteControlsProps) {
  const { shown, onClosed } = useNativeSiteControlsShown(open);
  const theme = useTheme();
  const tokens = useThemeTokens(theme);
  const security = usePage(tabId, (p) => p.security);
  const blocked = usePage(tabId, (p) => p.blocked);
  const access = usePage(tabId, (p) => p.mediaAccess);
  const request = JSON.stringify({
    tabId, open, top, right, left, dark: !!theme.dark, theme: tokens,
    security, blocked, camera: !!access?.camera, microphone: !!access?.microphone,
  });
  return shown ? <NativeSitePanelView style={StyleSheet.absoluteFill} request={request} onSitePanelClosed={onClosed} /> : null;
}
