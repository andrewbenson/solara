import { useNativeTabProjection } from "../store/workspaceReads";
import { WebView, type PageEngine } from "@solara/solaracore";
import { opaqueCard } from "../lib/opaqueCard";
import { webviewRef } from "../lib/webviews";
import { nativeForwardOverlay } from "@solara/store";
import { acceptPageReport, newPageSession, pageEventHandlers, releasePageSession } from "./pageEvents";
import { memo, useEffect, useMemo, useState } from "react";
import { StyleSheet } from "react-native";
import { useTheme } from "../lib/theme";
import { engineProfile } from "../store/model";
import type { Tab } from "../store/types";
import { usePagePresentationColor } from "./layout/windowLayout";

const pageEngine = (_tab: Tab | undefined, _live: unknown, engine: PageEngine) => engine;

const webViewTab = (tab: Tab | undefined) => ({
  navigation: tab?.navigation,
  adoptId: tab?.adoptId,
  profileId: tab?.profileId ?? "",
  shownUrl: tab?.url ?? "",
});

function sameWebViewTab(a: ReturnType<typeof webViewTab>, b: ReturnType<typeof webViewTab>) {
  return a.adoptId === b.adoptId && a.profileId === b.profileId && a.shownUrl === b.shownUrl &&
    a.navigation?.seq === b.navigation?.seq && a.navigation?.url === b.navigation?.url &&
    a.navigation?.userInitiated === b.navigation?.userInitiated;
}


type TabWebViewProps = { windowId: string; tabId: string; visible: boolean; warm: boolean; neighbour: boolean; peekOf?: string };

export const TabWebView = memo(function TabWebView(props: TabWebViewProps) {
  const engine = useNativeTabProjection(props.tabId, pageEngine);
  return <EngineWebView key={engine} engine={engine} {...props} />;
});

function EngineWebView({ windowId, tabId, visible, warm, neighbour, peekOf, engine }: TabWebViewProps & { engine: PageEngine }) {
  const { navigation, adoptId, profileId, shownUrl } = useNativeTabProjection(tabId, webViewTab, sameWebViewTab);
  const ref = useMemo(() => webviewRef(tabId, peekOf !== undefined), [tabId, peekOf]);
  const pageColor = usePagePresentationColor(windowId, tabId);
  const theme = useTheme();
  const backdrop = useMemo(() => opaqueCard(theme), [theme.card, theme.windowTint[0], theme.windowTint[1]]);

  const [session] = useState(() => newPageSession(tabId, engine, null));
  const handlers = useMemo(() => pageEventHandlers(session), [session]);

  const pageContext = useMemo(() => ({ windowId }), [windowId]);
  useEffect(() => () => releasePageSession(session), [session]);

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
