import { startUrlEdit, useUrlEdit } from "../site/developerMode";
import { publishSettingsTopic, windowPagesPoolActive } from "@solara/settings";
import { useEffect } from "react";
import { addNativeSettingsHandlers } from "../settings/nativeSettings";
import type { Theme } from "../../lib/theme";
import { hideToast, useToasts } from "./splitActions";

const VERSION = 1;
export const nativeSplitPanes = windowPagesPoolActive();
const themes: Record<string, object> = {};
let themeQueued = false;
let toastsStarted = false;
const actions = new Map<string, () => void>();

function publishThemes() {
  if (themeQueued) return;
  themeQueued = true;
  queueMicrotask(() => {
    themeQueued = false;
    publishSettingsTopic("split.theme", { v: VERSION, windows: { ...themes } });
  });
}

type ToolbarStyle = { palette: object; accent: string; dark: boolean; card: string; lightStripes: string | null; darkStripes: string | null; update: object | null };

type FallbackPresentation = { fullscreenTab: string | null; covered: boolean; toolbar: boolean; small: boolean };

export function useNativeSplitChrome(windowId: string, shell: boolean, theme: Theme, fallback?: FallbackPresentation, style?: ToolbarStyle) {
  const { fullscreenTab, covered, toolbar, small } = fallback ?? {};
  const { dark, accent, textPrimary, textSecondary, textTertiary, icon, toolbarHover, toolbarPressed, urlPill, rowHover, rowSelected, placeholder, selection, ntpBarBorder, card } = theme;
  useEffect(() => {
    if (!shell) return;
    startToasts();
    const tokens = { accent, textPrimary, textSecondary, textTertiary, icon, toolbarHover, toolbarPressed, urlPill, rowHover, rowSelected, placeholder, selection, ntpBarBorder, card };
    themes[windowId] = { theme: { dark, ...tokens }, fullscreenTab, covered, toolbar, small, style };
    publishThemes();
  }, [shell, windowId, dark, accent, textPrimary, textSecondary, textTertiary, icon, toolbarHover, toolbarPressed, urlPill, rowHover, rowSelected, placeholder, selection, ntpBarBorder, card, fullscreenTab, covered, toolbar, small, style]);
  useEffect(
    () => () => {
      if (!shell) return;
      delete themes[windowId];
      publishThemes();
    },
    [shell, windowId],
  );
}

function startToasts() {
  if (toastsStarted) return;
  toastsStarted = true;
  const publish = (toasts: ReturnType<typeof useToasts.getState>["toasts"]) => {
    const windows: Record<string, object> = {};
    actions.clear();
    for (const [windowId, toast] of Object.entries(toasts)) {
      if (!toast) continue;
      if (toast.action) actions.set(`${windowId}:${toast.id}`, toast.action.run);
      windows[windowId] = { id: toast.id, title: toast.title, message: toast.message ?? null, icon: toast.icon ?? null, action: toast.action?.title ?? null, sticky: !!toast.sticky };
    }
    publishSettingsTopic("split.toast", { v: VERSION, windows });
  };
  const publishNotices = (notices: ReturnType<typeof useToasts.getState>["notices"]) => {
    const windows: Record<string, object> = {};
    for (const [windowId, notice] of Object.entries(notices)) {
      if (notice) windows[windowId] = { id: notice.id, title: notice.title, message: notice.message, icon: notice.icon ?? null, action: null, sticky: true };
    }
    publishSettingsTopic("split.notice", { v: VERSION, windows });
  };
  useToasts.subscribe((s, prev) => {
    if (s.toasts !== prev.toasts) publish(s.toasts);
    if (s.notices !== prev.notices) publishNotices(s.notices);
  });
  publish(useToasts.getState().toasts);
  publishNotices(useToasts.getState().notices);
}

const pageFacts = new Map<string, { json: string; owner: object }>();
let pageFactsQueued = false;

function publishPageFacts() {
  if (pageFactsQueued) return;
  pageFactsQueued = true;
  queueMicrotask(() => {
    pageFactsQueued = false;
    publishSettingsTopic("split.toolbarPageFacts", Object.fromEntries([...pageFacts].map(([tabId, { json }]) => [tabId, json])));
  });
}

export function feedSplitToolbarPage(tabId: string, json: string, owner: object) {
  pageFacts.set(tabId, { json, owner });
  publishPageFacts();
}

export function dropSplitToolbarPage(tabId: string, owner: object) {
  if (pageFacts.get(tabId)?.owner !== owner) return;
  pageFacts.delete(tabId);
  publishPageFacts();
}

addNativeSettingsHandlers({
  "toolbar.startEdit": (tabId: string) => startUrlEdit(tabId),
  "toolbar.presentURL": (tabId: string, request: number) => useUrlEdit.setState({ tabId, request }),
  "toolbar.endEdit": (tabId: string, request: number) => {
    const edit = useUrlEdit.getState();
    if (edit.tabId === tabId && edit.request === request) useUrlEdit.setState({ tabId: null });
  },
  "split.toast": (windowId: string, id: number, event: string) => {
    if (event === "action") actions.get(`${windowId}:${id}`)?.();
    hideToast(windowId, id);
  },
  "split.devResult": (run: number, json: string) => {
    const g = globalThis as { __splitDev?: Record<number, object> };
    (g.__splitDev ??= {})[run] = JSON.parse(json);
  },
});
