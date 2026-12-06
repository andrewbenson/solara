import { replicaDetached } from "../store/replicaMode";
import { cancelFocusMove, claimFocus, onCommand, quitGeneration } from "@solara/shell";
import { whileReplicaAttached } from "../store/nativeStore";
import { noteUnhandledCommand } from "./commands";
import { setFocusSenders } from "./focusClaims";
import { cancelAbandonedFocusMoves } from "./focusHandoff";

export const isQuitting = () => quitGeneration() > 0;

export function startGuestFocus() {
  setFocusSenders(claimFocus, cancelFocusMove);
  if (replicaDetached) cancelAbandonedFocusMoves();
  else whileReplicaAttached(cancelAbandonedFocusMoves);
  if (__DEV__) onCommand(noteUnhandledCommand);
}
