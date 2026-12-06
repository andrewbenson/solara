import { watchWorkspaceProjection } from "@solara/store";
import { readWorkspace } from "../store/workspaceReads";
import { replicaDetached } from "../store/replicaMode";
import { useBrowser } from "../store/browser";
import { peekTabId } from "../store/peek";
import { cancelAbandonedFocus, commandBarFocus, findFocus, heroBarFocus, pageFocus, urlEditFocus } from "./focusClaims";
import { useUrlEdit } from "../components/site/developerMode";

const activeTab = (windowId: string) => {
  const w = readWorkspace("windows").windows[windowId];
  return w ? w.activeTabIds[w.profileId] : undefined;
};

function stillPossible(windowId: string, destination: string): boolean {
  const s = readWorkspace("windows", "windowUi", "peeks", "find");
  const window = s.windows[windowId];
  const active = window?.activeTabIds[window.profileId];
  if (!active) return false;
  if (destination === commandBarFocus) return !!s.windowUi[windowId]?.panel.open;
  const peek = peekTabId(s, windowId);
  for (const page of peek ? [active, peek] : [active]) {
    if (destination === findFocus(page)) return !!s.find[page]?.open;
    if (destination === urlEditFocus(page)) return useUrlEdit.getState().tabId === page;
    if (destination === pageFocus(page)) return true;
  }
  return destination === heroBarFocus(active);
}

export function cancelAbandonedFocusMoves() {
  const cancel = () => cancelAbandonedFocus(stillPossible, activeTab);
  if (replicaDetached) return watchWorkspaceProjection(({ layout, removed }) => { if (layout || removed.length) cancel(); });
  return useBrowser.subscribe(cancel);
}
