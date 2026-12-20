import { requireOptionalNativeModule } from "expo-modules-core";

type LittleSolaraModule = {
  paneSwipe?(windowId: string, tabId: string, json: string): Promise<void>;
};

const native = requireOptionalNativeModule<LittleSolaraModule>("SolaraMedia");

export function sendPaneSwipe(windowId: string, tabId: string, message: object) {
  void native?.paneSwipe?.(windowId, tabId, JSON.stringify(message));
}
