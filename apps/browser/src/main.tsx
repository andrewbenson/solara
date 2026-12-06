import "./lib/jsErrors";
import "./lib/productName";
import "./lib/nativeEvents";
import { tabPool, tabPoolAvailable, windowPagesPoolActive } from "@solara/settings";
import { launchChromeCommittedAt, launchEnvironment, scheduleAfterChrome } from "@solara/shell";
import { useEffect, useState } from "react";
import { AppRegistry, unstable_batchedUpdates } from "react-native";
import { WindowRoot } from "./App";
import { registerPaneRoot } from "./PaneRoot";
import { AreaBoundary } from "./components/AreaBoundary";
import { afterFirstWindow, installAfterFirstWindowScheduler } from "./lib/afterFirstWindow";
import { jsErrorsSurvivable } from "./lib/jsErrors";
import { attachAppPresentation } from "./lib/appIntegration";
import { startGuestFocus } from "./lib/native";
import { startPersistence } from "./lib/persist";
import { startPooledPages } from "./components/pooledPages";
import { perfMark, perfProbeEnabled, probeStore } from "./lib/perfProbe";
import { startNativeStore } from "./store/nativeStore";
import { startPairingSync } from "./sync/pairingNative";
import { setStoreBatching, useBrowser } from "./store/browser";
import { startPerfMarks } from "./lib/perfMarks";
import { startNativeSettings } from "./components/settings/nativeSettings";

probeStore("browser", useBrowser);
setStoreBatching(unstable_batchedUpdates);
installAfterFirstWindowScheduler(scheduleAfterChrome);
if (perfProbeEnabled) afterFirstWindow(() => {
  void launchChromeCommittedAt().then((at) => {
    if (at !== null) perfMark("firstWindow", at);
  }).catch((error) => console.warn("[launch] native chrome mark failed", error));
});
const skipReplica = __DEV__ && launchEnvironment("SOLARA_BACKGROUND") === "1" &&
  !!launchEnvironment("SOLARA_DATA_DIR") && launchEnvironment("SOLARA_TEST_SKIP_REPLICA") === "1";

if (skipReplica) startNativeStore();
else startPersistence();
if (tabPool && windowPagesPoolActive() && tabPoolAvailable()) startPooledPages(tabPool);
startGuestFocus();
attachAppPresentation();
if (!skipReplica) startPairingSync();
startPerfMarks();
afterFirstWindow(startNativeSettings);
if (__DEV__ || perfProbeEnabled) require("./lib/devHarness").startDevHarness();

const devMountDelay = () => (__DEV__ ? ((globalThis as { acDevMountDelayMs?: number }).acDevMountDelayMs ?? 0) : 0);

function Root({ windowId, kind }: { windowId: string; kind: string }) {
  const [delay] = useState(devMountDelay);
  const [held, setHeld] = useState(delay > 0);
  useEffect(() => {
    if (!held) return;
    const timer = setTimeout(() => setHeld(false), delay);
    return () => clearTimeout(timer);
  }, []);
  useEffect(() => {
    jsErrorsSurvivable();
  }, []);
  if (held) return null;
  return (
    <AreaBoundary area="window" windowId={windowId}>
      <WindowRoot windowId={windowId} kind={kind} />
    </AreaBoundary>
  );
}

AppRegistry.registerComponent("main", () => Root);
registerPaneRoot();
perfMark("bundleEnd");
