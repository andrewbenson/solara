import { create } from "zustand";
import type { SplitSide } from "../../store/splits";

export type DropTarget = { tabId: string; side: SplitSide };

type TabDrag = {
  tabId: string | null;
  tabIds: string[];
  windowId: string | null;
  x: number;
  y: number;
  lifted: boolean | null;
  onPage: boolean;
  target: DropTarget | null;
  outside: boolean;
  overWindow: string | null;
  overPoint: [number, number] | null;
  insert: { windowId: string; beforeId: string | null } | null;
};

const idle: TabDrag = {
  tabId: null,
  tabIds: [],
  windowId: null,
  x: 0,
  y: 0,
  lifted: null,
  onPage: false,
  target: null,
  outside: false,
  overWindow: null,
  overPoint: null,
  insert: null,
};

export const useTabDrag = create<TabDrag>()(() => idle);

if (__DEV__) (globalThis as { acTabDrag?: typeof useTabDrag }).acTabDrag = useTabDrag;

export function beginTabDrag(windowId: string, tabId: string | null, tabIds: string[]) {
  useTabDrag.setState({ ...idle, tabId, tabIds, windowId, x: -1, y: -1 });
}

export function updateNativeTabDrag(
  windowId: string,
  x: number,
  y: number,
  outside: boolean,
  overWindow: string | null,
  overPoint: [number, number] | null,
  lifted: boolean | null,
  zoneBefore: string | null | false,
  onPage: boolean,
  target: DropTarget | null,
) {
  const drag = useTabDrag.getState();
  if (drag.windowId !== windowId || !drag.tabIds.length) return;
  if (lifted === false && drag.lifted === false && !outside && !drag.outside) return;
  const insert = zoneBefore !== false && overWindow ? { windowId: overWindow, beforeId: zoneBefore } : null;
  useTabDrag.setState({ x, y, lifted, outside, overWindow, overPoint, insert, onPage, target });
}

export function endTabDrag(windowId: string) {
  if (useTabDrag.getState().windowId === windowId) useTabDrag.setState(idle);
}
