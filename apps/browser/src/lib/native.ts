import {
  cancelFocusMove,
  claimFocus,
  isDarkAppearance,
  onAppEvent,
  onCommand,
  quitGeneration,
  setAppearance,
  setThinScrollBars,
} from "@solara/shell";
import { Appearance } from "react-native";
import { nativeOwnsWorkspace } from "../store/nativeStore";
import { useBrowser } from "../store/browser";
import { noteUnhandledCommand } from "./commands";
import { startShortcutHints } from "./commandShortcuts";
import { setFocusSenders } from "./focusClaims";
import { cancelAbandonedFocusMoves } from "./focusHandoff";

export const isQuitting = () => quitGeneration() > 0;

export function startNativeSync() {
  const store = useBrowser;
  if (nativeOwnsWorkspace() && !store.getState().windowOrder.length) store.getState().createWindow();

  setFocusSenders(claimFocus, cancelFocusMove);
  cancelAbandonedFocusMoves();
  if (__DEV__) onCommand(noteUnhandledCommand);

  if (!nativeOwnsWorkspace()) store.getState().setAppDark(Appearance.getColorScheme() === "dark");
  if (!nativeOwnsWorkspace()) {
    void setAppearance(store.getState().settings.appearance);
    void setThinScrollBars(store.getState().settings.pageScrollBars === "thin");
  }
  if (!nativeOwnsWorkspace()) void isDarkAppearance().then((dark) => {
    if (!nativeOwnsWorkspace()) store.getState().setAppDark(dark);
  });

  onAppEvent((e) => {
    const s = store.getState();
    if (e.type === "appearance" && !nativeOwnsWorkspace()) s.setAppDark(e.dark);
  });

  startShortcutHints();
  if (!nativeOwnsWorkspace()) store.subscribe((s, prev) => {
    if (nativeOwnsWorkspace()) return;
    if (s.settings.appearance !== prev.settings.appearance) void setAppearance(s.settings.appearance);
    if (s.settings.pageScrollBars !== prev.settings.pageScrollBars) void setThinScrollBars(s.settings.pageScrollBars === "thin");
  });
}
