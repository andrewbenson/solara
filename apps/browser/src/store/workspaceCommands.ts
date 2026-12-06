import { encodeCommand } from "@solara/store";
import { useBrowser, type BrowserState } from "./browser";
import { nativeWrite } from "./nativeStore";
import { COMMAND_PRELUDES } from "./nativeWorkspace";
import { replicaDetached } from "./replicaMode";

type Commands = {
  [K in keyof BrowserState as BrowserState[K] extends (...args: never[]) => unknown ? K : never]: BrowserState[K];
};

export function runWorkspaceCommand<K extends keyof Commands>(name: K, ...args: Parameters<Commands[K]>): ReturnType<Commands[K]> {
  if (!replicaDetached) return (useBrowser.getState()[name] as (...args: Parameters<Commands[K]>) => ReturnType<Commands[K]>)(...args);
  COMMAND_PRELUDES.get(name)?.(...args);
  return nativeWrite(encodeCommand(name, args))?.result as ReturnType<Commands[K]>;
}
