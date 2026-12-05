import { onDownload } from "@solara/solaracore";
import {
  cancelFocusMove,
  claimFocus,
  isDarkAppearance,
  onAppEvent,
  onCommand,
  replyToTerminate,
  setAppearance,
  setThinScrollBars,
} from "@solara/shell";
import { Appearance } from "react-native";
import { cancelBookmarkQuit, flushBookmarkJournal, nativeWorkspaceCommand } from "@solara/settings";
import { nativeOwnsWorkspace } from "../store/nativeStore";
import { useBrowser } from "../store/browser";
import { noteUnhandledCommand } from "./commands";
import { startShortcutHints } from "./commandShortcuts";
import { setFocusSenders } from "./focusClaims";
import { cancelAbandonedFocusMoves } from "./focusHandoff";
import { flushPersistence, resumePersistence } from "./persist";
import { pauseSyncForQuit, resumeSyncAfterQuit } from "../sync/engine";

let quitting = false;
let quitAttempt = 0;
const quitHandlerCounts = __DEV__ ? { willQuit: 0, quitCancelled: 0 } : null;
export const devQuitHandlerCounts = () => __DEV__ ? { ...quitHandlerCounts! } : null;
export const isQuitting = () => quitting;

export function startNativeSync() {
  const store = useBrowser;
  if (nativeOwnsWorkspace() && !store.getState().windowOrder.length) store.getState().createWindow();

  setFocusSenders(claimFocus, cancelFocusMove);
  cancelAbandonedFocusMoves();
  if (__DEV__) onCommand(noteUnhandledCommand);
  onDownload((d) => store.getState().upsertDownload(d));

  if (!nativeOwnsWorkspace()) store.getState().setAppDark(Appearance.getColorScheme() === "dark");
  void setAppearance(store.getState().settings.appearance);
  void setThinScrollBars(store.getState().settings.pageScrollBars === "thin");
  if (!nativeOwnsWorkspace()) void isDarkAppearance().then((dark) => {
    if (!nativeOwnsWorkspace()) store.getState().setAppDark(dark);
  });

  onAppEvent((e) => {
    const s = store.getState();
    if (e.type === "appearance" && !nativeOwnsWorkspace()) s.setAppDark(e.dark);
    if (e.type === "reopen") nativeWorkspaceCommand("newWindow", null, null);
    if (e.type === "willQuit") {
      if (quitting) return;
      if (__DEV__ && quitHandlerCounts) quitHandlerCounts.willQuit++;
      quitting = true;
      const attempt = ++quitAttempt;
      const syncDrain = pauseSyncForQuit();
      if (!syncDrain) flushPersistence({ final: true });
      void (async () => {
        let durable = true;
        if (syncDrain) {
          durable = await syncDrain;
          if (attempt !== quitAttempt || !quitting) return;
          if (durable) flushPersistence({ final: true });
        }
        try { durable = await flushBookmarkJournal() && durable; } catch { durable = false; }
        if (attempt !== quitAttempt || !quitting) return;
        if (!durable) {
          quitting = false;
          cancelBookmarkQuit();
          resumePersistence();
          resumeSyncAfterQuit();
        }
        await replyToTerminate(durable, e.attempt);
      })();
    }
    if (e.type === "quitCancelled") {
      if (__DEV__ && quitHandlerCounts) quitHandlerCounts.quitCancelled++;
      quitAttempt++;
      quitting = false;
      cancelBookmarkQuit();
      resumePersistence();
      resumeSyncAfterQuit();
    }
  });

  startShortcutHints();
  store.subscribe((s, prev) => {
    if (s.settings.appearance !== prev.settings.appearance) void setAppearance(s.settings.appearance);
    if (s.settings.pageScrollBars !== prev.settings.pageScrollBars) void setThinScrollBars(s.settings.pageScrollBars === "thin");
  });
}
