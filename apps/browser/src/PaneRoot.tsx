import { useEffect } from "react";
import { AppRegistry, View } from "react-native";
import { AreaBoundary } from "./components/AreaBoundary";
import { PaneContent } from "./components/PaneContent";
import { ThemeScope } from "./lib/theme";
import { usePaneMounted } from "./components/layout/windowLayout";
import { WindowContext } from "./store/hooks";

const mounted = { count: 0 };
if (__DEV__) (globalThis as { acPaneRoots?: typeof mounted }).acPaneRoots = mounted;

function PaneRoot({ windowId, tabId, shown = false }: { windowId: string; tabId: string; shown?: boolean }) {
  useEffect(() => {
    mounted.count++;
    return () => {
      mounted.count--;
    };
  }, []);
  if (!usePaneMounted(windowId, tabId)) return null;
  return (
    <AreaBoundary area="pane" quiet>
      <WindowContext.Provider value={windowId}>
        <ThemeScope>
          <View pointerEvents="box-none" style={{ flex: 1 }}>
            <PaneContent windowId={windowId} tabId={tabId} shown={shown} />
          </View>
        </ThemeScope>
      </WindowContext.Provider>
    </AreaBoundary>
  );
}

export function registerPaneRoot() {
  AppRegistry.registerComponent("pane", () => PaneRoot);
  AppRegistry.registerComponent("paneFallbackSlot", () => PaneFallbackSlot);
}

function PaneFallbackSlot() {
  return null;
}
