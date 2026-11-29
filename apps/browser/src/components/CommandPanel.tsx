import { OutsidePressArea, Surface } from "@solara/shell";
import { memo, useEffect, useLayoutEffect, useRef, useState, type ComponentProps, type ReactNode } from "react";
import { AccessibilityInfo, Animated, Easing, View, type LayoutChangeEvent } from "react-native";
import { hex, useTheme } from "../lib/theme";
import { useWindowId } from "../store/hooks";
import { usePage } from "./layout/pageState";
import { dismissHover } from "./sidebar/hover";
import { useCardAnchors, useNativeWindowPreferences, useUrlAnchors } from "./layout/windowLayout";
import { barWidth } from "./NewTabPage";
import { markPanelFrame } from "../lib/perfMarks";
import { breadcrumb } from "@solara/core";
import { dismissNativePanel, nativeOmniboxAvailable, nativeUrlPrefixWidth, sidebarAddressBarAvailable, type WindowCommandPanel } from "@solara/settings";
import { NativeOmniboxBar } from "./omnibox/NativeOmniboxBar";
import { insecureLevel, URL_FIELD, urlTextLeft } from "./Toolbar";

const RIGHT_OF_URL = 40;
const ABOVE_PANE = 5.5;
const PANEL_RADIUS = 17;
const MIN_WIDTH = 420;
const WINDOW_MARGIN = 12;
const DROPDOWN_MIN_WIDTH = 350;
const DROPDOWN_PAST_FIELD = 137;
const DROPDOWN_RADIUS = 12;
const PANEL_OPEN_HEIGHT = 107;
const CENTRED_TOP_SHARE = 0.22;

const PANEL_TEXT_LEFT = 48;

const NATIVE_URL_TEXT_SHIFT = { x: 1.5, y: 0.5 };
const GROW_MS = 130;
const GROW_EASING = Easing.out(Easing.exp);

let reduceMotion = false;
AccessibilityInfo.isReduceMotionEnabled().then(
  (on) => (reduceMotion = on),
  () => {},
);
AccessibilityInfo.addEventListener("reduceMotionChanged", (on) => (reduceMotion = on));

type Box = { left: number; top: number; width: number; height: number };

type Panel = WindowCommandPanel & { tabId: string; peeking: boolean };
type PanelProps = { windowId: string; windowWidth: number; panel: Panel };

export const CommandPanel = memo(function CommandPanel({ windowWidth }: { windowWidth: number }) {
  const windowId = useWindowId();
  const panel = useNativeWindowPreferences(windowId, (value) => value?.activeTabId ? {
    ...value.commandPanel, tabId: value.activeTabId, peeking: value.peekTabId !== null,
  } : null);
  const anchor = useUrlAnchors((s) => s[windowId]);
  const open = panel?.open === true;
  useEffect(() => {
    if (open) dismissHover();
  }, [open]);
  if (!panel) return null;
  return (
    <>
      {nativeOmniboxAvailable() && anchor && (anchor.sidebar ? sidebarAddressBarAvailable() : !!panel.url) ? (
        <NativePanelHost windowWidth={windowWidth} panel={panel} anchor={anchor} />
      ) : null}
      <CommandPanelBody windowId={windowId} windowWidth={windowWidth} panel={panel} />
    </>
  );
});

type PanelGeometry = { left: number; top: number; width: number; from: Box | null };

function toolbarPanelGeometry(anchor: { left: number; top: number; width: number }, insecure: boolean, hasField: boolean, windowWidth: number, text: string, native: boolean): PanelGeometry {
  const room = (left: number, fallback: number) => (windowWidth > 0 ? windowWidth - left - WINDOW_MARGIN : fallback);
  const shift = native ? NATIVE_URL_TEXT_SHIFT : { x: 0, y: 0 };
  const aligned = Math.max(WINDOW_MARGIN, anchor.left + urlTextLeft(insecure, native) - PANEL_TEXT_LEFT + shift.x);
  const lead = native && !insecure ? schemeLead(text) : 0;
  const left = lead && aligned - lead >= WINDOW_MARGIN ? aligned - lead : aligned;
  const top = Math.max(0.5, anchor.top - ABOVE_PANE) + shift.y;
  const covering = anchor.left + anchor.width + RIGHT_OF_URL - left;
  const width = Math.min(Math.max(covering, MIN_WIDTH), room(left, covering));
  const from = hasField ? { left: anchor.left, top: anchor.top + URL_FIELD.top, width: anchor.width, height: URL_FIELD.height } : null;
  return { left, top, width, from };
}

type UrlAnchor = NonNullable<ReturnType<typeof useUrlAnchors.getState>[string]>;

function dropdownGeometry(anchor: UrlAnchor, windowWidth: number): PanelGeometry {
  const shown = anchor.left >= 0;
  const left = shown ? anchor.left : WINDOW_MARGIN;
  const room = windowWidth > 0 ? windowWidth - left - WINDOW_MARGIN : DROPDOWN_MIN_WIDTH;
  const width = Math.min(Math.max(DROPDOWN_MIN_WIDTH, anchor.width + DROPDOWN_PAST_FIELD), room);
  const from = shown && anchor.sidebar ? { left, top: anchor.top, width: anchor.width, height: anchor.sidebar.height } : null;
  return { left, top: anchor.top, width, from };
}

function nativePanelGeometry(anchor: UrlAnchor, insecure: boolean, windowWidth: number, text: string) {
  if (!anchor.sidebar) return toolbarPanelGeometry(anchor, insecure, true, windowWidth, text, true);
  return sidebarAddressBarAvailable() ? { ...dropdownGeometry(anchor, windowWidth), radius: DROPDOWN_RADIUS, variant: "sidebar" } : null;
}

const NativePanelHost = memo(function NativePanelHost({ windowWidth, panel, anchor }: Omit<PanelProps, "windowId"> & { anchor: UrlAnchor }) {
  const theme = useTheme();
  const { tabId, url, centred, peeking, developer } = panel;
  const insecure = usePage(tabId, (p) => !!insecureLevel(p));
  const open = panel.open && panel.newTabKind === null && !centred;
  const text = open ? panel.initialText : url;
  const ready = !panel.open && !centred && !peeking && !developer;
  const geometry = nativePanelGeometry(anchor, insecure, windowWidth, text);
  const json = JSON.stringify({ open, ready, tabId, text, fill: theme.panel, border: theme.panelBorder,
    shadowOpacity: theme.panelShadowOpacity, radius: PANEL_RADIUS, ...geometry });
  return <NativeOmniboxBar variant={anchor.sidebar ? "sidebar" : "panel"} tabId={tabId} initialText={text} panel={json} idle={!open} />;
});

const CommandPanelBody = memo(function CommandPanelBody({ windowId, windowWidth, panel }: PanelProps) {
  const theme = useTheme();
  const { tabId: activeId, newTabKind, centred } = panel;
  const hasField = !!panel.url;
  const insecure = usePage(panel.open ? activeId : undefined, (p) => !!insecureLevel(p));
  const anchor = useUrlAnchors((s) => (panel.open ? s[windowId] : undefined));
  const card = useCardAnchors((s) => (panel.open && (newTabKind !== null || centred) ? s[windowId] : undefined));
  if (!panel.open) return null;
  if (newTabKind !== null) return card ? <CentredBar windowId={windowId} tabId={activeId} kind={newTabKind} card={card} /> : null;

  const onCancel = () => dismissNativePanel(windowId, activeId);
  const surface = (radius: number) => panelSurface(theme, radius);

  if (centred && card) {
    return (
      <Grow from={null} frame={centredFrame(card)} openHeight={PANEL_OPEN_HEIGHT} radius={PANEL_RADIUS} surface={surface(PANEL_RADIUS)}>
        <OutsidePressArea onOutsidePress={onCancel}>
          <NativeOmniboxBar key={activeId} variant="panel" floating tabId={activeId} initialText={panel.initialText} />
        </OutsidePressArea>
      </Grow>
    );
  }
  if (!anchor) return null;

  if (anchor.sidebar) {
    if (nativeOmniboxAvailable() && sidebarAddressBarAvailable()) return null;
    const { left, width, from } = dropdownGeometry(anchor, windowWidth);
    return (
      <Grow from={from} frame={{ left, top: anchor.top, width }} openHeight={anchor.sidebar.height} radius={DROPDOWN_RADIUS} surface={surface(DROPDOWN_RADIUS)}>
        <OutsidePressArea onOutsidePress={onCancel}>
          <NativeOmniboxBar key={activeId} variant="sidebar" tabId={activeId} initialText={panel.initialText} />
        </OutsidePressArea>
      </Grow>
    );
  }

  const native = nativeOmniboxAvailable();
  if (native && hasField) return null;
  const { left, top, width, from } = toolbarPanelGeometry(anchor, insecure, hasField, windowWidth, panel.initialText, native);
  return (
    <Grow from={from} frame={{ left, top, width }} openHeight={PANEL_OPEN_HEIGHT} radius={PANEL_RADIUS} surface={surface(PANEL_RADIUS)}>
      <OutsidePressArea onOutsidePress={onCancel}>
        <NativeOmniboxBar key={activeId} variant="panel" tabId={activeId} initialText={panel.initialText} />
      </OutsidePressArea>
    </Grow>
  );
});

function schemeLead(text: string) {
  if (!/^[a-z][a-z0-9+.-]*:\/\//i.test(text)) return 0;
  const host = breadcrumb(text).host;
  const at = host ? text.indexOf(host, text.indexOf("://") + 3) : -1;
  return at > 0 ? nativeUrlPrefixWidth(text.slice(0, at), text) : 0;
}

function panelSurface(theme: ReturnType<typeof useTheme>, radius: number) {
  return {
    fill: hex(theme.panel),
    cornerRadius: radius,
    borderColor: hex(theme.panelBorder),
    borderWidth: 0.5,
    shadowColor: "#000000",
    shadowOpacity: theme.panelShadowOpacity,
    shadowRadius: 24,
    shadowOffset: [0, 10] as [number, number],
  };
}

function centredFrame(card: Box) {
  const width = barWidth(card.width);
  const left = card.left + (card.width - width) / 2;
  const top = card.top + Math.max(WINDOW_MARGIN, Math.round(card.height * CENTRED_TOP_SHARE));
  return { left, top, width };
}

function CentredBar({ windowId, tabId, kind, card }: { windowId: string; tabId: string; kind: string; card: Box }) {
  const theme = useTheme();
  const onCancel = () => dismissNativePanel(windowId, tabId);
  return (
    <Grow
      from={null}
      frame={centredFrame(card)}
      openHeight={PANEL_OPEN_HEIGHT}
      radius={PANEL_RADIUS}
      surface={panelSurface(theme, PANEL_RADIUS)}
    >
      <OutsidePressArea onOutsidePress={onCancel}>
        <NativeOmniboxBar key={`newTab:${kind}`} variant="panel" floating tabId={tabId} opensTab />
      </OutsidePressArea>
    </Grow>
  );
}

function Grow({
  from,
  frame,
  openHeight,
  radius,
  surface,
  children,
}: {
  from: Box | null;
  frame: { left: number; top: number; width: number };
  openHeight: number;
  radius: number;
  surface: Omit<ComponentProps<typeof Surface>, "style">;
  children: ReactNode;
}) {
  const fade = !!from && reduceMotion;
  const [progress] = useState(() => new Animated.Value(from ? 0 : 1));
  const start = useRef(fade ? null : from);
  const [height, setHeight] = useState<number | null>(null);
  const onLayout = (e: LayoutChangeEvent) => {
    const measured = e.nativeEvent.layout.height;
    if (height === null && measured >= (from?.height ?? 0)) setHeight(measured);
  };
  useLayoutEffect(() => markPanelFrame("mount"), []);
  useEffect(() => {
    if (!from || height === null) return;
    markPanelFrame("growStart");
    Animated.timing(progress, { toValue: 1, duration: GROW_MS, easing: GROW_EASING, useNativeDriver: true }).start(({ finished }) => finished && markPanelFrame("growEnd"));
  }, [height === null]);

  const box = start.current;
  let outer: object = fade ? { opacity: progress } : {};
  let inner: object = {};
  if (box) {
    const h = height ?? openHeight;
    const at = (v: number) => progress.interpolate({ inputRange: [0, 1], outputRange: [v, 1] });
    const shift = (v: number) => progress.interpolate({ inputRange: [0, 1], outputRange: [v, 0] });
    const scaleX = at(box.width / frame.width);
    const scaleY = at(box.height / h);
    const x = shift(box.left + box.width / 2 - (frame.left + frame.width / 2));
    const y = shift(box.top + box.height / 2 - (frame.top + h / 2));
    outer = { transform: [{ translateX: x }, { translateY: y }, { scaleX }, { scaleY }] };
    inner = {
      transform: [
        { scaleX: Animated.divide(1, scaleX) },
        { scaleY: Animated.divide(1, scaleY) },
        { translateX: Animated.multiply(x, -1) },
        { translateY: Animated.multiply(y, -1) },
      ],
    };
  }
  return (
    <Animated.View onLayout={onLayout} style={[{ position: "absolute", ...frame }, outer]}>
      <Surface {...surface} style={{ position: "absolute", top: 0, left: 0, right: 0, bottom: 0 }} />
      <View style={box ? { overflow: "hidden", borderRadius: radius } : undefined}>
        <Animated.View style={inner}>{children}</Animated.View>
      </View>
    </Animated.View>
  );
}
