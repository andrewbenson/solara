import { cancelFocusMove, claimFocus, onCommand, quitGeneration } from "@solara/shell";
import { noteUnhandledCommand } from "./commands";
import { setFocusSenders } from "./focusClaims";
import { cancelAbandonedFocusMoves } from "./focusHandoff";

export const isQuitting = () => quitGeneration() > 0;

export function startGuestFocus() {
  setFocusSenders(claimFocus, cancelFocusMove);
  cancelAbandonedFocusMoves();
  if (__DEV__) onCommand(noteUnhandledCommand);
}
