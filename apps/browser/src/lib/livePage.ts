import { pageMountReady, pageTransferReceipt } from "@solara/settings";
import type { WebViewHandle } from "@solara/solaracore";
import { requestPinHandOff } from "../components/layout/pinHandoff";
import { useBrowser } from "../store/browser";
import { activeTabId } from "../store/model";
import { onWebviewMount, webviewMount, webviews } from "./webviews";

const ARRIVAL_DEADLINE_MS = 3000;

const store = () => useBrowser.getState();

export const livePageId = (tabId: string) => store().tabs[tabId]?.pageIn ?? tabId;

export async function withLivePage(tabId: string, act: (page: WebViewHandle, pageId: string) => unknown) {
  const tab = store().tabs[tabId];
  const holderId = tab?.pageIn;
  if (!tab || !holderId) {
    const page = webviews.get(tabId);
    if (page) act(page, tabId);
    return;
  }
  const windowId = tab.windowId;
  const initialSelection = activeTabId(store(), windowId);
  const transfer = pageTransferReceipt(holderId);
  if (!transfer) return;
  await new Promise<void>((resolve) => {
    let finished = false;
    let wasShown = false;
    let readiness: ReturnType<typeof setTimeout> | undefined;
    const done = () => {
      if (finished) return;
      finished = true;
      clearTimeout(timeout);
      clearTimeout(readiness);
      unsubscribeMount();
      unsubscribeSelection();
      resolve();
    };
    const selectionChanged = () => {
      if (finished) return;
      const snapshot = store();
      const holder = snapshot.tabs[holderId];
      const selected = activeTabId(snapshot, windowId);
      if (holder?.windowId === windowId && !holder.pageIn && selected === holderId) {
        wasShown = true;
      } else if (!holder || wasShown || (selected !== initialSelection && selected !== holderId)) {
        done();
      }
    };
    const arrive = () => {
      clearTimeout(readiness);
      selectionChanged();
      if (finished) return;
      const page = webviews.get(holderId);
      const mount = webviewMount(holderId);
      if (!wasShown || !page || !mount || mount.temporary || !pageMountReady(holderId, windowId, page.nativeTag(), transfer)) {
        readiness = setTimeout(arrive, 25);
        return;
      }
      done();
      act(page, holderId);
    };
    const unsubscribeMount = onWebviewMount((id) => { if (id === holderId) queueMicrotask(arrive); });
    const unsubscribeSelection = useBrowser.subscribe(selectionChanged);
    const timeout = setTimeout(done, ARRIVAL_DEADLINE_MS);
    if (!requestPinHandOff(tabId)) done();
    else arrive();
  });
}
