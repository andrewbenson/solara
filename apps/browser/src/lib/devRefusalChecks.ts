import { encodeCommand } from "@solara/store";
import { nativeOwnsWorkspace, nativeWrite } from "../store/nativeStore";

export function exerciseWorkspace() {
  if (!__DEV__ || nativeOwnsWorkspace()) throw new Error("Refusal checks require a refused development workspace");
  const response = nativeWrite(encodeCommand("createWindow", [{ url: "data:text/html,refused" }]));
  const appearance = nativeWrite(encodeCommand("updateSettings", [{ appearance: "dark" }]));
  if (response || appearance) throw new Error("refused native workspace accepted a write");
  return { tabs: 0, appearance: false };
}

export function exerciseDownloads() {
  if (nativeWrite(encodeCommand("forgetDownloads", [""]))) throw new Error("refused native workspace accepted a download write");
}

export const exerciseWindowAfterCancel = exerciseWorkspace;
