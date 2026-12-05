import type { AutofillPromptAnswer, PasswordPromptAnswer } from "@solara/solaracore";
import { pageCommandReceipt, publishSettingsTopic } from "@solara/settings";
import { useCallback, useEffect, useRef, useState } from "react";
import type { View } from "react-native";
import { webviews } from "../../lib/webviews";
import type { Theme } from "../../lib/theme";
import { addNativeSettingsHandlers } from "../settings/nativeSettings";
import { pageOf, patchPage } from "./pageState";
import { cliCommand, cliProduct, useCliIndicator } from "../../lib/cliControl";
import { mediaTheme } from "../media/nativeMedia";

const VERSION = 1;
type HistoryMenuIdentity = { instance: number; document: string | null };
export type PaneHistoryEvent = HistoryMenuIdentity & ({ kind: "open"; index: number; metaKey: boolean; shiftKey: boolean; altKey: boolean; middle: boolean } | { kind: "fullHistory" | "dismiss" });
export type PaneClick = { metaKey: boolean; shiftKey: boolean; altKey: boolean };
const windows: Record<string, Record<string, Record<string, object>>> = {};
let queued = false;

function publish() {
  if (queued) return;
  queued = true;
  queueMicrotask(() => {
    queued = false;
    publishSettingsTopic("pane.overlays", { v: VERSION, windows });
  });
}

function setOverlay(windowId: string, tabId: string, kind: string, state: object | null) {
  const tabs = (windows[windowId] ??= {});
  const entry = (tabs[tabId] ??= {});
  if (state) entry[kind] = state;
  else delete entry[kind];
  if (!Object.keys(entry).length) delete tabs[tabId];
  if (!Object.keys(tabs).length) delete windows[windowId];
  publish();
}

addNativeSettingsHandlers({
  "pane.sadTab": (_windowId: string, tabId: string, action: string) => {
    if (action === "reload") {
      patchPage(tabId, { crashed: null });
      return void webviews.get(tabId)?.reload();
    }
    if (action === "exit" || action === "wait") {
      patchPage(tabId, { unresponsive: false });
      return void webviews.get(tabId)?.resolveUnresponsive(action === "exit");
    }
  },
  "pane.history": (windowId: string, tabId: string, event: PaneHistoryEvent) => {
    const claim = overlayClaims[overlaySlot(windowId, tabId, "history")]?.at(-1);
    const menu = claim?.state as (HistoryMenuIdentity & { pageId: string }) | null | undefined;
    if (!menu || event.instance !== menu.instance || event.document !== menu.document ||
        pageCommandReceipt(menu.pageId) !== menu.document) return;
    claim?.onHistoryEvent?.(event);
  },
  "pane.password": (_windowId: string, tabId: string, action: PasswordPromptAnswer, username: string, receipt: string, presentation: string) => {
    if (typeof receipt !== "string" || !receipt || typeof presentation !== "string" || !presentation) return "rejected";
    const shown = pageOf(tabId).passwordPrompt;
    if (shown && shown.receipt !== receipt) return "rejected";
    if (shown) patchPage(tabId, { passwordPrompt: null });
    return webviews.get(tabId)?.answerPasswordOffer({ receipt, presentation }, action, action === "save" || action === "update" ? { username } : undefined);
  },
  "pane.autofill": (_windowId: string, tabId: string, action: AutofillPromptAnswer, receipt: string, presentation: string) => {
    if (typeof receipt !== "string" || !receipt || typeof presentation !== "string" || !presentation) return "rejected";
    const shown = pageOf(tabId).autofillPrompt;
    if (shown && shown.receipt !== receipt) return "rejected";
    if (shown) patchPage(tabId, { autofillPrompt: null });
    return webviews.get(tabId)?.answerAutofillOffer({ receipt, presentation }, action);
  },
});

export function usePageFrame() {
  const [frame, setFrame] = useState<PageFrame | null>(null);
  const ref = useRef<View>(null);
  const onLayout = useCallback(
    () => ref.current?.measureInWindow((x, y, width, height) => setFrame((f) => (f && f.join() === [x, y, width, height].join() ? f : [x, y, width, height]))),
    [],
  );
  return { frame, ref, onLayout };
}

type OverlayClaim = { state: object | null; onHistoryEvent?: (event: PaneHistoryEvent) => void };
const overlayClaims: Record<string, OverlayClaim[]> = {};
const overlaySlot = (windowId: string, tabId: string, kind: string) => `${windowId}|${tabId}|${kind}`;

export function useNativePaneOverlay(active: boolean, windowId: string, tabId: string, kind: string, state: object | null, onHistoryEvent?: (event: PaneHistoryEvent) => void) {
  const key = state && JSON.stringify(state);
  const claim = useRef<OverlayClaim>({ state: null }).current;
  claim.onHistoryEvent = onHistoryEvent;
  useEffect(() => {
    if (!active) return;
    claim.state = state;
    const claims = (overlayClaims[overlaySlot(windowId, tabId, kind)] ??= []);
    if (!claims.includes(claim)) claims.push(claim);
    if (claims.at(-1) === claim) setOverlay(windowId, tabId, kind, state);
  }, [active, windowId, tabId, kind, key]);
  useEffect(() => {
    if (!active) return;
    const slot = overlaySlot(windowId, tabId, kind);
    return () => {
      const left = (overlayClaims[slot] ?? []).filter((c) => c !== claim);
      if (left.length) overlayClaims[slot] = left;
      else delete overlayClaims[slot];
      setOverlay(windowId, tabId, kind, left.at(-1)?.state ?? null);
    };
  }, [active, windowId, tabId, kind]);
}

export type PageFrame = [number, number, number, number];

const promptWindows: Record<string, { theme?: object; panes: Record<string, Record<string, unknown>> }> = {};

type PanePromptClaim = { native: boolean; hint: Record<string, unknown> };
const panePromptClaims: Record<string, PanePromptClaim[]> = {};

function publishPaneHint(windowId: string, tabId: string, claims: PanePromptClaim[]) {
  const owner = claims.filter((claim) => claim.native).at(-1) ?? claims.at(-1);
  if (owner) (promptWindows[windowId] ??= { panes: {} }).panes[tabId] = owner.hint;
  else if (promptWindows[windowId]) delete promptWindows[windowId].panes[tabId];
  publishPrompts();
}

let promptsQueued = false;

function publishPrompts() {
  if (promptsQueued) return;
  promptsQueued = true;
  queueMicrotask(() => {
    promptsQueued = false;
    publishSettingsTopic("pane.prompts", { v: VERSION, windows: promptWindows });
  });
}

export function useNativePanePromptsTheme(active: boolean, windowId: string, theme: Theme, form: { accent: string; control: string; controlBorder: string }) {
  const { dark, textPrimary, textSecondary, panel, panelBorder, panelShadowOpacity, goButton, goButtonText, toolbarHover, rowHover, icon } = theme;
  const prompt = {
    dark: !!dark,
    theme: { textPrimary, textSecondary, toolbarHover, rowHover, icon, accent: form.accent },
    control: form.control,
    controlBorder: form.controlBorder,
    goButton,
    goButtonText,
  };
  const cliShown = useCliIndicator((s) => s.shown);
  const cli = { shown: cliShown, command: cliCommand(), product: cliProduct(), theme: mediaTheme(theme) };
  const key = JSON.stringify({ dark, textPrimary, textSecondary, icon, panel, panelBorder, panelShadowOpacity, goButton, goButtonText, prompt, cli });
  useEffect(() => {
    if (!active) return;
    (promptWindows[windowId] ??= { panes: {} }).theme = JSON.parse(key);
    publishPrompts();
  }, [active, windowId, key]);
  useEffect(
    () => () => {
      if (!active) return;
      delete promptWindows[windowId];
      publishPrompts();
    },
    [active, windowId],
  );
}

export function useNativePanePromptsPane(windowId: string, tabId: string, native: boolean, hint: Record<string, unknown>) {
  const claim = useRef<PanePromptClaim>({ native, hint }).current;
  const key = JSON.stringify(hint);
  const slot = overlaySlot(windowId, tabId, "prompts");
  useEffect(() => {
    claim.native = native;
    claim.hint = hint;
    const claims = (panePromptClaims[slot] ??= []);
    if (!claims.includes(claim)) claims.push(claim);
    publishPaneHint(windowId, tabId, claims);
  }, [windowId, tabId, slot, native, key]);
  useEffect(() => () => {
    const remaining = (panePromptClaims[slot] ?? []).filter((entry) => entry !== claim);
    if (remaining.length) panePromptClaims[slot] = remaining;
    else delete panePromptClaims[slot];
    publishPaneHint(windowId, tabId, remaining);
  }, [windowId, tabId, slot]);
}

export function useNativeSadTab(active: boolean, windowId: string, tabId: string, mode: "crashed" | "unresponsive" | null, frame: PageFrame | null, theme: Theme) {
  const { dark, textPrimary, textSecondary, panel, panelBorder, panelShadowOpacity, goButton, goButtonText } = theme;
  useNativePaneOverlay(active, windowId, tabId, "sadTab", mode && frame ? { mode, frame, dark, textPrimary, textSecondary, panel, panelBorder, panelShadowOpacity, goButton, goButtonText } : null);
}
