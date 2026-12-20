import { explicitWorkspaceFixture } from "../../test-fixtures/test-native/workspaceFixture";
import { nativeWrite } from "../../test-fixtures/store/nativeStore";

const closing = new Set<string>();

export const isWindowClosing = (windowId: string) => closing.has(windowId);
export const startClosingWindow = (windowId: string) => {
  closing.add(windowId);
  if (explicitWorkspaceFixture()) nativeWrite({ name: "setWindowClosing", args: [windowId, true] });
};
export const stopClosingWindow = (windowId: string) => {
  const was = closing.delete(windowId);
  if (explicitWorkspaceFixture()) nativeWrite({ name: "setWindowClosing", args: [windowId, false] });
  return was;
};
