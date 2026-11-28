import { nativeWorkspaceCommand } from "@solara/settings";
import type { CommandEvent } from "@solara/shell";

let enabled = true;
let received = 0;

export const commandHandlers = {
  setEnabled(value: boolean) { if (__DEV__) enabled = value; },
  stats: () => ({ enabled, calls: 0, blocked: received }),
};

export function noteUnhandledCommand() {
  if (__DEV__) received++;
}

export function runCommand({ command, arg, windowId }: CommandEvent) {
  nativeWorkspaceCommand(command, arg, windowId);
}
