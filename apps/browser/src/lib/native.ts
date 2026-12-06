import { cancelFocusMove, claimFocus, onCommand, quitGeneration } from "@solara/shell";
import { whileReplicaAttached } from "../store/nativeStore";
import { noteUnhandledCommand } from "./commands";
import { setFocusSenders } from "./focusClaims";
import { cancelAbandonedFocusMoves } from "./focusHandoff";

export const isQuitting = () => quitGeneration() > 0;

export function startGuestFocus() {
  setFocusSenders(claimFocus, cancelFocusMove);
  whileReplicaAttached(cancelAbandonedFocusMoves);
  if (__DEV__) onCommand(noteUnhandledCommand);
}
