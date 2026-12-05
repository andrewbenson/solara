import { WebView, type PageEngine } from "@solara/solaracore";
import { opaqueCard } from "../lib/opaqueCard";
import { persistEngine } from "../lib/engines";
import { tabEngine } from "../store/engines";
import { webviewRef } from "../lib/webviews";
import { setPageProgress } from "../store/pageProgress";
import { acceptPageReport, currentPageContext, followNavigation, newPageSession, pageEventHandlers, releasePageSession } from "./pageEvents";
import { memo, useEffect, useMemo, useState } from "react";
import { StyleSheet } from "react-native";
import { useTheme } from "../lib/theme";
import { useBrowser } from "../store/browser";
import { shallowEqual, useProfilesValue, useTabValue } from "../store/tabWatch";
import { engineProfile, isIncognitoProfile } from "../store/model";
import type { Tab } from "../store/types";
import { usePages } from "./layout/pageState";

const webViewTab = (t: Tab | undefined) => ({ navigation: t?.navigation, adoptId: t?.adoptId, profileId: t?.profileId ?? "", shownUrl: t?.url ?? "" });


type TabWebViewProps = { windowId: string; tabId: string; visible: boolean; warm: boolean; neighbour: boolean; peekOf?: string };

export const TabWebView = memo(function TabWebView(props: TabWebViewProps) {
  const engine = useBrowser((s) => tabEngine(s, props.tabId));
  return <EngineWebView key={engine} engine={engine} {...props} />;
});

function EngineWebView({ windowId, tabId, visible, warm, neighbour, peekOf, engine }: TabWebViewProps & { engine: PageEngine }) {
  const { navigation, adoptId, profileId, shownUrl } = useTabValue(tabId, webViewTab, shallowEqual);
  const tab = () => useBrowser.getState().tabs[tabId];
  const ref = useMemo(() => webviewRef(tabId, peekOf !== undefined), [tabId, peekOf]);
  const pageColor = useProfilesValue(profileId, (profiles) => (isIncognitoProfile(profileId) ? "incognito" : (profiles[profileId]?.color ?? "plum")));
  const theme = useTheme();
  const backdrop = useMemo(() => opaqueCard(theme), [theme.card, theme.windowTint[0], theme.windowTint[1]]);

  const [session] = useState(() => newPageSession(tabId, engine, null));
  const handlers = useMemo(() => pageEventHandlers(session), [session]);

  const contextKey = usePages((s) => {
    const page = s.pages[tabId];
    return `${!!page?.wasNewTab}|${page?.newTabShown?.url ?? ""}`;
  });
  const pageContext = useMemo(() => ({ ...currentPageContext(tabId), windowId }), [windowId, tabId, navigation?.seq, contextKey]);
  const seq = navigation?.seq;
  useEffect(() => {
    if (session.factsOwner === "js") followNavigation(session, navigation);
  }, [seq]);
  useEffect(() => {
    if (session.factsOwner === "js") persistEngine(tabId, engine);
    return () => {
      releasePageSession(session);
      if (session.factsOwner === "js") setPageProgress(tabId, 0);
    };
  }, []);

  return (
    <WebView
      ref={ref}
      engine={engine}
      style={StyleSheet.absoluteFill}
      url={navigation?.url ?? (adoptId ? tab()?.url : undefined)}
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
