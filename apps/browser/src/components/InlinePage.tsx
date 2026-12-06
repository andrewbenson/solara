import { replicaDetached } from "../store/replicaMode";
import { useNativeTabProjection } from "../store/workspaceReads";
import { WebView, type PageEngine } from "@solara/solaracore";
import { opaqueCard } from "../lib/opaqueCard";
import { persistEngine } from "../lib/engines";
import { tabEngine } from "../store/engines";
import { webviewRef } from "../lib/webviews";
import { nativeForwardOverlay } from "@solara/store";
import { acceptPageReport, followNavigation, newPageSession, pageEventHandlers, releasePageSession } from "./pageEvents";
import { memo, useEffect, useMemo, useState } from "react";
import { StyleSheet } from "react-native";
import { useTheme } from "../lib/theme";
import { useBrowser } from "../store/browser";
import { shallowEqual, useTabValue } from "../store/tabWatch";
import { engineProfile } from "../store/model";
import type { Tab } from "../store/types";
import { usePagePresentationColor } from "./layout/windowLayout";

const pageEngine = (_tab: Tab | undefined, _live: unknown, engine: PageEngine) => engine;

const webViewTab = (t: Tab | undefined) => ({ navigation: t?.navigation, adoptId: t?.adoptId, profileId: t?.profileId ?? "", shownUrl: t?.url ?? "" });


type TabWebViewProps = { windowId: string; tabId: string; visible: boolean; warm: boolean; neighbour: boolean; peekOf?: string };

export const TabWebView = memo(function TabWebView(props: TabWebViewProps) {
  const engine = replicaDetached ? useNativeTabProjection(props.tabId, pageEngine) : useBrowser((s) => tabEngine(s, props.tabId));
  return <EngineWebView key={engine} engine={engine} {...props} />;
});

function EngineWebView({ windowId, tabId, visible, warm, neighbour, peekOf, engine }: TabWebViewProps & { engine: PageEngine }) {
  const { navigation, adoptId, profileId, shownUrl } = useTabValue(tabId, webViewTab, shallowEqual);
  const ref = useMemo(() => webviewRef(tabId, peekOf !== undefined), [tabId, peekOf]);
  const pageColor = usePagePresentationColor(windowId, tabId);
  const theme = useTheme();
  const backdrop = useMemo(() => opaqueCard(theme), [theme.card, theme.windowTint[0], theme.windowTint[1]]);

  const [session] = useState(() => newPageSession(tabId, engine, null));
  const handlers = useMemo(() => pageEventHandlers(session), [session]);

  const pageContext = useMemo(() => ({ windowId }), [windowId]);
  const seq = navigation?.seq;
  useEffect(() => {
    if (session.factsOwner === "js") followNavigation(session, navigation);
  }, [seq]);
  useEffect(() => {
    if (session.factsOwner === "js") persistEngine(tabId, engine);
    return () => {
      releasePageSession(session);
    };
  }, []);

  return (
    <WebView
      ref={ref}
      engine={engine}
      style={StyleSheet.absoluteFill}
      url={(shownUrl ? undefined : nativeForwardOverlay(tabId)?.url) ?? navigation?.url ?? (adoptId ? shownUrl : undefined)}
      profile={engineProfile(profileId)}
      adoptId={adoptId}
      transferKey={tabId}
      pageContext={pageContext}
      temporary={peekOf !== undefined}
      temporarySource={peekOf}
      visible={visible}
      warm={warm}
      neighbour={warm && neighbour}
      pageColor={pageColor}
      contentsBackgroundColor={backdrop}
      shownUrl={shownUrl}
      acceptStoreReport={(report) => acceptPageReport(session, report)}
      {...handlers}
    />
  );
}
