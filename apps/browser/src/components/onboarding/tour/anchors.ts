import { readWindowLayoutAnchors, windowNativeLayout } from "@solara/settings";
import type { View } from "react-native";
import { layout } from "../../../lib/theme";
import { toolbarGeometry, type Rect } from "../../layout/geometry";
import { currentWindowPreferences, nativeWindowAnchorFeed, useUrlAnchors } from "../../layout/windowLayout";
import { measureRow } from "../../sidebar/state";

export type TourAnchor = "commandBar" | "page" | "tabs" | "sidebarButton";

const registered = new Map<string, View>();
const key = (windowId: string, id: TourAnchor) => `${windowId}\n${id}`;

export const tourAnchorRef = (windowId: string, id: TourAnchor) => (view: View | null) => {
  if (view) registered.set(key(windowId, id), view);
  else registered.delete(key(windowId, id));
};

function measure(view: View | undefined): Promise<Rect | null> {
  if (!view) return Promise.resolve(null);
  return new Promise((resolve) => view.measureInWindow((x, y, width, height) => resolve(width && height ? { x, y, width, height } : null)));
}

export async function locateAnchor(windowId: string, id: TourAnchor): Promise<Rect | null> {
  if (windowNativeLayout(windowId)) {
    if (id === "commandBar" || id === "page") {
      const rect = await measure(registered.get(key(windowId, id)));
      if (rect) return rect;
    }
    const batch = await readWindowLayoutAnchors(windowId);
    const rect = (batch ?? nativeWindowAnchorFeed.current(windowId))?.anchors[`tour:${id}`];
    return rect ? { x: rect[0], y: rect[1], width: rect[2], height: rect[3] } : null;
  }
  const preferences = currentWindowPreferences(windowId);
  if (!preferences) return null;
  switch (id) {
    case "commandBar":
    case "page":
      return measure(registered.get(key(windowId, id)));
    case "tabs": {
      const tabId = preferences.activeTabId;
      return preferences.sidebarOpen && !preferences.topTabs && tabId ? measureRow(windowId, tabId) : null;
    }
    case "sidebarButton": {
      const url = useUrlAnchors.getState()[windowId];
      if (!url || url.sidebar || preferences.topTabs || preferences.split) return null;
      const g = toolbarGeometry({ sidebarButton: true });
      if (g.sidebarButton === null) return null;
      const size = layout.toolbarButton;
      return { x: url.left - g.urlLeft + g.sidebarButton - size / 2, y: url.top + 21.2 - size / 2, width: size, height: size };
    }
  }
}
