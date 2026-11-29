import { hostedKinds, onHostedEvent, SolaraHostedView } from "@solara/settings";
import { useLayoutEffect } from "react";
import { StyleSheet } from "react-native";
import { useWindowId } from "../../store/hooks";
import { useOnboarding } from "./state";
import { ToolTour } from "./tour/ToolTour";

export function OnboardingOverlay() {
  const windowId = useWindowId();
  const active = useOnboarding((s) => s.windowId === windowId);
  const session = useOnboarding((s) => s.session);
  const requestId = useOnboarding((s) => s.requestId);
  useLayoutEffect(() => onHostedEvent("onboarding", windowId, (name, payload) => {
    const current = useOnboarding.getState();
    if (name !== "dismissed" || current.windowId !== windowId || current.session !== payload.session) return;
    useOnboarding.setState({ windowId: null, requestId: null, step: "intro", leaving: false, tourAfter: false });
  }), [windowId]);
  return (
    <>
      {active && hostedKinds().includes("onboarding") ? (
        <SolaraHostedView key={session} kind="onboarding" windowId={windowId} state={JSON.stringify({ requestId, session })} active style={StyleSheet.absoluteFill} />
      ) : null}
      <ToolTour />
    </>
  );
}
