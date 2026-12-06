import {
  cancelNativeOnboardingReplay,
  completeNativeAppStartup,
  hostedKinds,
  onAppIntegrationPresentation,
  attachNativeAppPresentation,
} from "@solara/settings";
import { startOnboardingInWindow, resumeOnboarding } from "../components/onboarding/state";
import { showToast } from "../components/layout/toasts";
import { openUrls } from "./actions";

let presentationStarted = false;

export function attachAppPresentation() {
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
        case "openURL":
          if (url) openUrls([url], windowId);
      }
    } catch (error) {
      cancelReplay();
      console.warn(`[appIntegration] ${action} presentation failed`, error);
    }
  });
  return attachNativeAppPresentation().then(async ({ onboarding, savedJSON, windowId, safeModeNotice }) => {
    if (safeModeNotice) showToast(safeModeNotice, "Solara started in safe mode", "Your tabs are kept and come back the next time it opens normally.", {
      icon: "shield", sticky: true, key: "safe-mode", action: { title: "OK", run: () => {} },
    });
    if (onboarding !== "none" && !windowId) {
      console.warn("[appIntegration] no window for automatic onboarding");
    } else {
      if (onboarding === "start" && windowId) startOnboardingInWindow(windowId);
      if (onboarding === "resume" && savedJSON && windowId) resumeOnboarding(JSON.parse(savedJSON), windowId);
    }
    await completeNativeAppStartup();
  }).catch((error) => console.warn("[appIntegration] startup failed", error));
}
