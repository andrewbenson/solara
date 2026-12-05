import {
  cancelNativeOnboardingReplay,
  completeNativeAppStartup,
  hostedKinds,
  onAppIntegrationPresentation,
  startNativeAppStartup,
} from "@solara/settings";
import { startOnboardingInWindow, resumeOnboarding } from "../components/onboarding/state";
import { endToolTour, startToolTourInWindow } from "../components/onboarding/tour/state";
import { nativeSafeMode } from "../store/nativeStore";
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
          if (!windowId) {
            cancelReplay();
            return void console.warn("[appIntegration] no window for onboarding");
          }
          return startOnboardingInWindow(windowId, requestId);
        case "endToolTour":
          return endToolTour();
        case "toolTour":
          if (!windowId) return void console.warn("[appIntegration] no window for tool tour");
          return void startToolTourInWindow(windowId).catch((error) => console.warn("[appIntegration] tool tour failed", error));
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
  }).then(async ({ onboarding, savedJSON, windowId }) => {
    if (onboarding !== "none" && !windowId) {
      console.warn("[appIntegration] no window for automatic onboarding");
    } else {
      if (onboarding === "start" && windowId) startOnboardingInWindow(windowId);
      if (onboarding === "resume" && savedJSON && windowId) resumeOnboarding(JSON.parse(savedJSON), windowId);
    }
    await completeNativeAppStartup();
  }).catch((error) => console.warn("[appIntegration] startup failed", error));
}
