import { memo } from "react";
import { SolaraHostedView } from "@solara/settings";
import { layout, useTheme } from "../lib/theme";
import type { ToolbarGeometry } from "./layout/geometry";
import type { PageState } from "./layout/pageState";
import { NativeToolbar } from "./NativeToolbar";

export const GLYPH = 13;
export const urlFieldRight = (inSplit: boolean, extensionsWidth: number) => (inSplit ? 12 + 2 * 28 : 12) + extensionsWidth;
export const insecureLevel = (p: PageState) => {
  const level = p.security?.chromium;
  return level === "warning" || level === "dangerous" ? level : null;
};

type ToolbarProps = {
  tabId: string;
  geometry: ToolbarGeometry;
  windowId: string;
  inSplit: boolean;
  focused: boolean;
  bare?: boolean;
  windowToolbar?: boolean;
};

export const Toolbar = memo(function Toolbar(props: ToolbarProps) {
  return <NativeToolbar {...props} />;
});

export function ToolbarBackdrop({ tabId, windowId }: { tabId: string; windowId: string }) {
  const { dark } = useTheme();
  return (
    <SolaraHostedView
      kind="toolbarBackdrop"
      windowId={windowId}
      pointerEvents="none"
      state={JSON.stringify({ tabId, dark })}
      style={{ height: layout.toolbarHeight }}
    />
  );
}
