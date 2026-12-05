import {
  cancelNativeOnboardingReplay,
  completeNativeAppStartup,
  hostedKinds,
  onAppIntegrationPresentation,
  startNativeAppStartup,
} from "@solara/settings";
import { startOnboarding, resumeOnboarding } from "../components/onboarding/state";
import { endToolTour, startToolTour } from "../components/onboarding/tour/state";
import { useBrowser } from "../store/browser";
import { nativeSafeMode } from "../store/nativeStore";
import { resolveWindowId } from "../store/model";
import { openUrls } from "./actions";
import { persistenceRefused } from "./persistLatch";

let presentationStarted = false;

export function startAppIntegrationPresentation() {
  if (presentationStarted) return;
  presentationStarted = true;
  onAppIntegrationPresentation(({ action, windowId, url, requestId }) => {
    const cancelReplay = () => {
      if (requestId) void cancelNativeOnboardingReplay(requestId).catch((error) => console.warn("[appIntegration] replay cancellation failed", error));
    };
    try {
      switch (action) {
        case "showOnboarding":
          if (!hostedKinds().includes("onboarding")) {
            cancelReplay();
            return void console.warn("[appIntegration] native onboarding host is off");
          }
          if (!resolveWindowId(useBrowser.getState(), windowId)) {
            cancelReplay();
            return void console.warn("[appIntegration] no window for onboarding");
          }
          return startOnboarding(windowId, "intro", requestId);
        case "endToolTour":
          return endToolTour();
        case "toolTour":
          if (!resolveWindowId(useBrowser.getState(), windowId)) return void console.warn("[appIntegration] no window for tool tour");
          return void startToolTour(windowId).catch((error) => console.warn("[appIntegration] tool tour failed", error));
        case "openURL":
          if (url) openUrls([url], windowId);
      }
    } catch (error) {
      cancelReplay();
      console.warn(`[appIntegration] ${action} presentation failed`, error);
    }
  });
  return startNativeAppStartup({
    development: __DEV__,
    persistenceRefused: persistenceRefused(),
    safeMode: nativeSafeMode(),
    hostedOnboarding: hostedKinds().includes("onboarding"),
  }).then(async ({ onboarding, savedJSON }) => {
    if (onboarding !== "none" && !resolveWindowId(useBrowser.getState(), null)) {
      console.warn("[appIntegration] no window for automatic onboarding");
    } else {
      if (onboarding === "start") startOnboarding();
      if (onboarding === "resume" && savedJSON) resumeOnboarding(JSON.parse(savedJSON));
    }
    await completeNativeAppStartup();
  }).catch((error) => console.warn("[appIntegration] startup failed", error));
}
