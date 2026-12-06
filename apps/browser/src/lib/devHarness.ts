import { replicaDetached, requireWorkspaceReplica } from "../store/replicaMode";
import { readWorkspace } from "../store/workspaceReads";
import { windowPeekAction } from "@solara/settings";
import * as shell from "@solara/shell";
import { readDocument, writeDocument } from "@solara/shell";
import { omniboxDrivers } from "../components/omnibox/devDriver";
import { pagesDrivers } from "../components/pages/devDrivers";
import { usePages } from "../components/layout/pageState";
import { openSettings } from "../components/settings/windows";
import { useSidebarUi } from "../components/sidebar/state";
import { useBrowser, type BrowserState } from "../store/browser";
import * as actions from "./actions";
import { bookmarkCatalog } from "../store/bookmarkProjection";
import { commandHandlers, runCommand } from "./commands";
import * as favicons from "./favicons";
import { probeStore } from "./perfProbe";
import { webviews } from "./webviews";

export function startDevHarness() {
  probeStore("pages", usePages);
  probeStore("sidebarUi", useSidebarUi);
  probeStore("favicons", favicons.useFavicons);
  for (const level of ["error", "warn"] as const) {
    const original = console[level].bind(console);
    console[level] = (...args: unknown[]) => {
      original(...args);
      try {
        const line = `${new Date().toISOString()} ${level} ${args.map((a) => (a instanceof Error ? `${a.message}\n${a.stack}` : String(a))).join(" ")}\n`;
        writeDocument("dev-console.log", (readDocument("dev-console.log") ?? "").slice(-200_000) + line);
      } catch {}
    };
  }

  const detached = __DEV__ && replicaDetached ? require("./devWorkspace").detachedWorkspaceProbe as typeof import("./devWorkspace").detachedWorkspaceProbe : null;
  const store = detached ?? {
    ...useBrowser,
    getState: () => {
      let catalog: ReturnType<typeof bookmarkCatalog> | undefined;
      const readCatalog = () => catalog ??= bookmarkCatalog();
      return { ...useBrowser.getState(),
        get bookmarks() { return readCatalog().bookmarks; },
        get bookmarksReady() { return readCatalog().bookmarksReady; },
      };
    },
  };
  const ac = {
    store, detached, actions,
    runCommand, commandHandlers, webviews, shell, omnibox: omniboxDrivers, pages: pagesDrivers,
    pauseProfileWindowMirror: () => {
      if (!__DEV__ || shell.launchEnvironment("SOLARA_BACKGROUND") !== "1" ||
        shell.launchEnvironment("SOLARA_B3_MIRROR_TEST") !== "1") return false;
      requireWorkspaceReplica("pauseProfileWindowMirror");
      const apply = useBrowser.setState;
      useBrowser.setState = ((update: Partial<BrowserState> | ((state: BrowserState) => Partial<BrowserState>), replace?: boolean) => {
        const state = useBrowser.getState();
        const next = typeof update === "function" ? update(state) : update;
        const { profiles, profileOrder, windows, windowOrder } = state;
        if (replace) apply({ ...state, ...next, profiles, profileOrder, windows, windowOrder }, true);
        else apply({ ...next, profiles, profileOrder, windows, windowOrder });
      }) as typeof useBrowser.setState;
      return true;
    },
    pageState: usePages,
    reload: () => setTimeout(() => require("react-native").DevSettings.reload(), 100),
    panelFrameMarks: () => require("./perfMarks").panelFrameMarks() as [string, number][],
    get bookmarks(): typeof import("./bookmarkWriter").bookmarkWriter {
      return require("./bookmarkWriter").bookmarkWriter;
    },
    get bookmarkSyncAcceptance(): typeof import("../test-native/bookmarkSyncAcceptance") {
      return require("../test-native/bookmarkSyncAcceptance");
    },
    get historyMenu(): typeof import("../components/layout/history") {
      return require("../components/layout/history");
    },
    openSettings,
    favicons,
    get peek() {
      const action = (windowId: string, name: "dismiss" | "expand" | "split") => {
        const tabId = readWorkspace("peeks").peeks[windowId]?.tabId;
        return tabId ? windowPeekAction(windowId, tabId, name) : Promise.resolve(false);
      };
      return {
        dismissPeek: (windowId: string) => action(windowId, "dismiss"),
        openPeekAsTab: (windowId: string) => action(windowId, "expand"),
        openPeekInSplit: (windowId: string) => action(windowId, "split"),
      };
    },
    get toasts(): typeof import("../components/layout/splitActions").useToasts {
      return require("../components/layout/splitActions").useToasts;
    },
    get sync(): typeof import("../sync/engine").useSync {
      return require("../sync/engine").useSync;
    },
    get extensions(): typeof import("../components/extensions/state") {
      return require("../components/extensions/state");
    },

    get sidebarRows(): typeof import("../components/sidebar/state") {
      return require("../components/sidebar/state");
    },
    get sidebarHover() {
      const hover = require("../components/sidebar/hover") as typeof import("../components/sidebar/hover");
      const motion = require("../components/sidebar/hoverMotion") as typeof import("../components/sidebar/hoverMotion");
      const hosted = (globalThis as typeof globalThis & { expo?: { modules?: { SolaraHosted?: { holdSidebarHover(windowId: string, held: boolean): Promise<void> } } } }).expo?.modules?.SolaraHosted;
      return { ...hover, ...motion, holdHover: (held: boolean) => hosted?.holdSidebarHover(useSidebarUi.getState().hover?.windowId ?? "w1", held) };
    },

    get hoverShift(): typeof import("./hoverShift") {
      return require("./hoverShift");
    },
    get preload(): typeof import("./preload") {
      return require("./preload");
    },
    get nativePages(): { ownsLive: () => boolean; facts: typeof import("@solara/store").nativePageFacts; report: typeof import("@solara/store").pageReport } {
      const native: typeof import("@solara/store") = require("@solara/store");
      return { ownsLive: require("../store/nativeStore").nativeOwnsWorkspace, facts: native.nativePageFacts, report: native.pageReport };
    },
  };
  if (__DEV__) {
    require("./devNative").installDevNative(ac);
    Object.defineProperty(ac, "watchWorkspace", { value: require("./devWorkspace").watchWorkspace });
  }
  if (__DEV__) Object.defineProperty(ac, "persistence", {
    get() {
      return { ...require("./persist") as typeof import("./persist"), ...require("./persistLatch") as typeof import("./persistLatch"),
        refusalChecks: require("./devRefusalChecks") as typeof import("./devRefusalChecks"),
        ownsWorkspace: require("../store/nativeStore").nativeOwnsWorkspace as typeof import("../store/nativeStore").nativeOwnsWorkspace,
        onboarding: require("../components/onboarding/state") as typeof import("../components/onboarding/state"),
        sync: require("../sync/engine") as typeof import("../sync/engine") };
    },
  });
  (globalThis as { ac?: typeof ac }).ac = ac;
  const scriptId = (source: string | null) => source?.match(/^\/\/ *(\S+)/)?.[1];
  let lastId = scriptId(readDocument("dev-eval.js")) ?? "";
  setInterval(function pollDevEval() {
    const source = readDocument("dev-eval.js");
    const id = scriptId(source);
    if (!source || !id || id === lastId) return;
    lastId = id;
    const evalLog = ((globalThis as { __devEvalLog?: string[] }).__devEvalLog ??= []);
    const took = Date.now();
    evalLog.push(`${id} taken ${took}`);
    if (evalLog.length > 12) evalLog.shift();
    const done = (body: object) => {
      evalLog.push(`${id} settled +${Date.now() - took} ms`);
      const violations = detached?.violations();
      const outcome = violations?.length ? { error: `Workspace replica accessed: ${violations.join(", ")}` } : body;
      writeDocument("dev-eval-result.json", JSON.stringify({ id, ...outcome }));
    };
    try {
      const fn = new Function("ac", source) as (n: typeof ac) => unknown;
      Promise.resolve(fn(ac)).then(
        (result) => done({ result: result ?? null }),
        (error: unknown) => done({ error: String(error) }),
      );
    } catch (error) {
      done({ error: String(error) });
    }
  }, __DEV__ ? 50 : 250);
}
