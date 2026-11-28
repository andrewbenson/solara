import type { SplitSide } from "../../store/splits";
import { addNativeSettingsHandlers } from "../settings/nativeSettings";
import { beginTabDrag, endTabDrag, updateNativeTabDrag } from "./tabDrag";

addNativeSettingsHandlers({
  "tabDrag.begin": beginTabDrag,
  "tabDrag.move": (
    windowId: string,
    x: number,
    y: number,
    outside: boolean,
    overWindow: string | null,
    ox: number,
    oy: number,
    lifted: boolean | null,
    zoneBefore: string | null | false,
    onPage: boolean,
    target: [string, SplitSide] | null,
  ) => updateNativeTabDrag(windowId, x, y, outside, overWindow, overWindow ? [ox, oy] : null, lifted, zoneBefore, onPage, target && { tabId: target[0], side: target[1] }),
  "tabDrag.end": endTabDrag,
});
