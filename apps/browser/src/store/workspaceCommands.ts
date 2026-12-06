import { encodeCommand } from "@solara/store";
import type { BrowserState } from "./workspaceTypes";
import { nativeWrite } from "./nativeStore";

type CommandName = "setFocusedWindow" | "createWindow" | "activate" | "setSiteMuted" | "deleteProfile" |
  "updateSettings" | "moveTabToProfile" | "switchProfile" | "newTab" | "updateProfile" | "updateTab" | "createProfile";

export function runWorkspaceCommand<K extends CommandName>(name: K, ...args: Parameters<BrowserState[K]>): ReturnType<BrowserState[K]> {
  return nativeWrite(encodeCommand(name, args))?.result as ReturnType<BrowserState[K]>;
}
