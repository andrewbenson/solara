import { NativeOmnibox, type NativeOmniboxHandle, type NativeOmniboxVariant } from "@solara/settings";
import { useRef, useState } from "react";
import { commandBarFocus } from "../../lib/focusClaims";
import { perfProbeEnabled } from "../../lib/perfProbe";
import { useWindowId } from "../../store/hooks";
import { useNativeBar } from "./nativeBar";
import { useNativePanelDriver } from "./devDriver";
import { recordOmniboxFallback } from "./nativeActions";

type DriverState = { tabId?: string; variant?: NativeOmniboxVariant; open?: boolean };

export function NativeOmniboxBar() {
  if (!__DEV__ && !perfProbeEnabled) return null;
  return <OmniboxDriver />;
}

function OmniboxDriver() {
  const windowId = useWindowId();
  const ref = useRef<NativeOmniboxHandle>(null);
  useNativePanelDriver(windowId, ref);
  const [driver, setDriver] = useState<DriverState>({});
  const props = useNativeBar({
    ref,
    windowId,
    tabId: driver.tabId ?? "",
    driverId: driver.open && driver.variant ? `${windowId}:${driver.variant}` : "",
    focusTag: commandBarFocus,
  });
  return (
    <NativeOmnibox
      ref={ref}
      style={{ width: 0, height: 0, position: "absolute" }}
      pointerEvents="none"
      windowId={windowId}
      {...props}
      onDone={(e) => recordOmniboxFallback("done", e.nativeEvent)}
      onCancel={(e) => recordOmniboxFallback("cancel", e.nativeEvent)}
      onDriverState={(e) => {
        props.onDriverState(e);
        const { tabId, variant, open } = JSON.parse(e.nativeEvent.json) as DriverState;
        setDriver((before) => before.tabId === tabId && before.variant === variant && before.open === open ? before : { tabId, variant, open });
      }}
    />
  );
}
