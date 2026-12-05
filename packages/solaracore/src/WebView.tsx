import { toAppUrl, toEngineUrl } from "@solara/core";
import { requireNativeViewManager, requireOptionalNativeModule } from "expo-modules-core";
import { forwardRef, useImperativeHandle, useRef } from "react";
import { findNodeHandle, type NativeSyntheticEvent, type ViewProps } from "react-native";
import type { FaviconImage } from "./favicons";
import type { PageCookie, PageEngine } from "./webkit";

export type NavigationState = {
  url: string;
  title: string;
  canGoBack: boolean;
  canGoForward: boolean;
  isLoading: boolean;
  themeColor: string | null;
  themeColorSource: "meta" | "header" | "background" | null;
  initialDocumentAccessed?: boolean;
  committedInitial?: boolean;
  committedUrl?: string;
};

export type MediaState = { playing: boolean; muted: boolean };

export type NowPlaying = {
  title: string;
  artist: string;
  album: string;
  artwork: string | null;
  playbackState: "playing" | "paused" | "none";
  position: number;
  duration: number | null;
  playbackRate: number;
  timestamp: number;
  hasVideo: boolean;
  actions: string[];
  controllable: boolean;
};
export type MediaCommand = "play" | "pause" | "toggle" | "next" | "previous" | "seekBy" | "seekTo" | "stop";
export type MediaAccess = { camera: boolean; microphone: boolean; screen: boolean };

export type OpenDisposition = "foreground" | "background" | "window" | "popup" | "incognito" | "current" | "split" | "peek";

export type OpenWindowRequest = {
  url: string;
  disposition: OpenDisposition;
  adoptId?: string;
  userGesture?: boolean;
  postBody?: boolean;
  profile?: string;
  point?: { x: number; y: number };
};

export type BlockedPopup = { id: string; url: string; origin: string };

export type FindResult = { count: number; active: number; final: boolean };
export type PageCommand = {
  command: "search" | "ask" | "copyLinkToHighlight" | "escape";
  text: string;
  modifiers?: { metaKey?: boolean; shiftKey?: boolean; altKey?: boolean; middle?: boolean };
};
export type LoadError = { url: string; code: number; text: string };
export type NavigationEntry = { url: string; title: string; current: boolean };
export type CrashInfo = { status: number; reason: "abnormal" | "killed" | "crashed" | "oom" | "launchFailed" | "integrity" | "unknown"; code: number };

export type CertificatePrincipal = { commonName: string; displayName: string; organizations: string[]; country: string };
export type Certificate = {
  subject: CertificatePrincipal;
  issuer: CertificatePrincipal;
  validFrom: number;
  validUntil: number;
  serialNumber?: string;
  sha256?: string;
  chainLength: number;
};
export type SecurityInfo = {
  level: "secure" | "mixed" | "insecure" | "certificateError" | "local" | "none";
  url: string;
  origin: string | null;
  protocol?: string;
  certificate?: Certificate;
  certificateErrors?: string[];
  mixedContent?: "ran" | "displayed" | null;
  isEV?: boolean;
  chromium?: "none" | "secure" | "warning" | "dangerous" | null;
};

export type DownloadNavigation = { url: string; committedUrl: string; skipped: boolean };

export type PictureInPictureState = { kind: "video" | "document"; active: boolean };
export type ControlPress = { clickAt: number; control: number };
export type ActivateRequest = { reason: "page" | "window" | "pictureInPicture" };
export type DisplayMediaSource = {
  id: string;
  kind: "screen" | "window";
  name: string;
  app?: string;
  pid?: number;
  width: number;
  height: number;
};
export type DisplayMediaAudio = { tab: boolean; screen: boolean; window: "application" | "system" | null };

export type ZoomState = { zoom: number; host: string; isDefault: boolean; pinchScale: number };
export type ContentBlockedState = { count: number; url: string };

export type PasswordPrompt = {
  state: "save" | "update" | "saved" | "retired";
  origin: string;
  username: string;
  passwordLength: number;
  federation: string;
  usernames: string[];
  receipt?: string;
  presentation?: string;
};
export type PasswordPromptAnswer = "save" | "update" | "never" | "nope" | "dismiss";
export type PasswordOffer = { receipt: string; presentation: string };
export type PasswordOfferOutcome = "applied" | "declined" | "dismissed" | "retired" | "rejected";
export type AutofillPrompt = {
  receipt: string;
  presentation: string;
  kind: "saveAddress" | "updateAddress" | "saveCard";
  origin: string;
  title: string;
  message: string;
  accept: string;
  decline: string;
  footer: string;
  lines: string[];
  changes?: { field: "name" | "address" | "email" | "phone" | "other"; from: string; to: string }[];
  newLabel?: string;
  oldLabel?: string;
};
export type AutofillPromptAnswer = "accept" | "decline" | "dismiss";
export type AutofillOffer = { receipt: string; presentation: string };
export type AutofillOfferOutcome = PasswordOfferOutcome;
export type ExtensionActionResult = "none" | "popup" | "sidePanel";

export type PageNativeIdentity = { tabId: string; sessionGeneration: string; registrationGeneration: number };
export type StoreReportDisposition = { kind: "fallback" } | ({ kind: "reserved"; eventSeq?: number } & Omit<PageNativeIdentity, "tabId">) | { kind: "rejected"; sessionGeneration?: string; registrationGeneration?: number };
export type PageCreated = PageNativeIdentity & { generation: string; reestablished?: boolean };
export type PageIssue = PageNativeIdentity & { accepted?: boolean; clearNewTabShown?: boolean; contextRevision?: number; navigation?: { seq: number; url: string; userInitiated?: boolean } | null };

export type WebViewProps = ViewProps & {
  acceptStoreReport?: (report: StoreReportDisposition) => boolean;
  onStoreEventHandled?: (report: StoreReportDisposition) => void;
  onPageCreated?: (page: PageCreated) => void;
  onPageIssue?: (issue: PageIssue) => void;
  engine?: PageEngine;
  url?: string;
  profile?: string;
  adoptId?: string;
  transferKey?: string;
  pageContext?: { windowId?: string; navigationSeq: number | null; contextRevision: number; wasNewTab: boolean; newTabShownUrl: string | null };
  temporary?: boolean;
  temporarySource?: string;
  standalone?: boolean;
  extensionHost?: "popup" | "sidePanel";
  visible?: boolean;
  warm?: boolean;
  neighbour?: boolean;
  pageBackgroundColor?: string;
  contentsBackgroundColor?: string;
  pageColor?: string;
  shownUrl?: string;
  autoPictureInPicture?: boolean;
  onNavigationChange?: (state: NavigationState) => void;
  onProgress?: (progress: number) => void;
  onFavicon?: (url: string, candidates: string[]) => void;
  onMedia?: (state: MediaState) => void;
  onNowPlaying?: (state: NowPlaying | null) => void;
  onMediaAccess?: (access: MediaAccess) => void;
  onOpenWindow?: (request: OpenWindowRequest) => void;
  onPopupBlocked?: (popup: BlockedPopup) => void;
  onFindResult?: (result: FindResult) => void;
  onFullscreen?: (fullscreen: boolean) => void;
  onStatus?: (text: string) => void;
  onCrashed?: (info: CrashInfo) => void;
  onUnresponsive?: () => void;
  onResponsive?: () => void;
  onLoadError?: (error: LoadError) => void;
  onSecurity?: (info: SecurityInfo) => void;
  onZoom?: (zoom: ZoomState) => void;
  onContentBlocked?: (state: ContentBlockedState) => void;
  onDownloadNavigation?: (navigation: DownloadNavigation) => void;
  onPictureInPicture?: (state: PictureInPictureState) => void;
  onActivateRequest?: (request: ActivateRequest) => void;
  onWindowClose?: (withWindow: boolean) => void;
  onCommand?: (command: PageCommand) => void;
  onPageFocus?: () => void;
  onPagePress?: () => void;
  onPageMessage?: (kind: string, data: unknown) => void;
  onReady?: (browserId: number, chromeTabId: number) => void;
  onDiscarded?: (url: string) => void;
  onPasswordPrompt?: (prompt: PasswordPrompt) => void;
  onAutofillPrompt?: (prompt: AutofillPrompt | null, receipt: string) => void;
  onPreferredSize?: (size: { width: number; height: number }) => void;
};

export type WebViewHandle = {
  nativeTag(): number | null;
  loadUrl(url: string, options?: { userInitiated?: boolean }): Promise<void>;
  goBack(): Promise<void>;
  goForward(): Promise<void>;
  goToOffset(offset: number): Promise<void>;
  reload(): Promise<void>;
  forceReload(): Promise<void>;
  stopLoading(): Promise<void>;
  focus(): Promise<void>;
  setMuted(muted: boolean): Promise<void>;
  zoomStep(direction: 1 | -1 | 0): Promise<void>;
  find(text: string, forward: boolean, findNext: boolean): Promise<void>;
  stopFinding(clearSelection: boolean): Promise<void>;
  print(): Promise<void>;
  runPageCommand(name: "savePage" | "systemPrint" | "caretBrowsing"): Promise<void>;
  showDevTools(panel?: string): Promise<void>;
  executeJavaScript(code: string): Promise<void>;
  evaluate<T = unknown>(code: string): Promise<T | null>;
  navigationEntries(): Promise<NavigationEntry[]>;
  capturePicture(scale: number): Promise<{ data: string; frame: [number, number, number, number] } | null>;
  downloadFavicon(url: string): Promise<FaviconImage | null>;
  downloadImage(url: string, maxPixels: number): Promise<FaviconImage | null>;

  mediaCommand(action: MediaCommand, seconds?: number): Promise<void>;
  requestPictureInPicture(press: ControlPress): Promise<boolean>;
  takeControlPress(press: ControlPress): Promise<boolean>;
  exitPictureInPicture(): Promise<void>;

  getSecurityInfo(): Promise<SecurityInfo | null>;
  pageCookies(urls: string[]): Promise<PageCookie[]>;
  openBlockedPopup(id: string, always?: boolean): Promise<void>;
  clearSiteData(): Promise<{ cookies: number | false; storage: boolean }>;

  answerPasswordOffer(offer: PasswordOffer, answer: PasswordPromptAnswer, edits?: { username?: string; password?: string }): Promise<PasswordOfferOutcome>;
  answerAutofillOffer(offer: AutofillOffer, answer: AutofillPromptAnswer): Promise<AutofillOfferOutcome>;
  executeExtensionAction(extensionId: string): Promise<ExtensionActionResult | null>;

  resolveDisplayMedia(id: string, sourceId: string | null, audio?: boolean): Promise<void>;
  mediaCaptureSourceId(): Promise<string | null>;

  resolveUnresponsive(terminate: boolean): Promise<void>;
  discard(options?: { unload?: boolean }): Promise<DiscardOutcome>;
  reasonsNotToSleep(): Promise<string[] | null>;
  sleepIfEligible(options?: { waivingPinned: true }): Promise<DiscardOutcome>;
  setFrozen(frozen: boolean): Promise<void>;
};

export type DiscardOutcome = "discarded" | "already" | "refused" | "unsupported";

type Evt<T> = (e: NativeSyntheticEvent<T>) => void;
type NativeEvents = {
  onPageCreated: PageCreated;
  onPageIssue: PageIssue;
  onNavigationChange: NavigationState;
  onProgress: { progress: number };
  onFavicon: { url: string; urls: string[] };
  onMedia: MediaState;
  onNowPlaying: { state: NowPlaying | null };
  onMediaAccess: MediaAccess;
  onOpenWindow: OpenWindowRequest;
  onPopupBlocked: BlockedPopup;
  onFindResult: FindResult;
  onFullscreen: { fullscreen: boolean };
  onStatus: { text: string };
  onCrashed: CrashInfo;
  onUnresponsive: object;
  onResponsive: object;
  onLoadError: LoadError;
  onSecurity: SecurityInfo;
  onZoom: ZoomState;
  onContentBlocked: ContentBlockedState;
  onDownloadNavigation: DownloadNavigation;
  onPictureInPicture: PictureInPictureState;
  onActivateRequest: ActivateRequest;
  onWindowClose: object;
  onCommand: PageCommand;
  onPageFocus: object;
  onPagePress: object;
  onPageMessage: { kind: string; data: unknown };
  onReady: { browserId: number; tabId?: number };
  onDiscarded: { url: string };
  onPasswordPrompt: PasswordPrompt;
  onAutofillPrompt: AutofillPrompt | { receipt: string; closed: true };
  onPreferredSize: { width: number; height: number };
};
type Handlers = keyof NativeEvents;
type NativeProps = Omit<WebViewProps, Handlers | "acceptStoreReport"> & { [K in Handlers]?: Evt<NativeEvents[K]> };

const unwrap: { [K in Handlers]: (e: NativeEvents[K]) => Parameters<NonNullable<WebViewProps[K]>> } = {
  onPageCreated: (e) => [e],
  onPageIssue: (e) => [e],
  onNavigationChange: (e) => [{ ...e, url: toAppUrl(e.url) }],
  onProgress: (e) => [e.progress],
  onFavicon: (e) => [e.url, e.urls],
  onMedia: (e) => [e],
  onNowPlaying: (e) => [e.state],
  onMediaAccess: (e) => [e],
  onOpenWindow: (e) => [{ ...e, url: toAppUrl(e.url) }],
  onPopupBlocked: (e) => [{ ...e, url: toAppUrl(e.url) }],
  onFindResult: (e) => [e],
  onFullscreen: (e) => [e.fullscreen],
  onStatus: (e) => [e.text],
  onCrashed: (e) => [e],
  onUnresponsive: () => [],
  onResponsive: () => [],
  onLoadError: (e) => [{ ...e, url: toAppUrl(e.url) }],
  onSecurity: (e) => [e],
  onZoom: (e) => [e],
  onContentBlocked: (e) => [e],
  onDownloadNavigation: (e) => [{ ...e, url: toAppUrl(e.url), committedUrl: toAppUrl(e.committedUrl) }],
  onPictureInPicture: (e) => [e],
  onActivateRequest: (e) => [e],
  onWindowClose: (e) => [!!(e as { withWindow?: boolean }).withWindow],
  onCommand: (e) => [e],
  onPageFocus: () => [],
  onPagePress: () => [],
  onPageMessage: (e) => [e.kind, e.data],
  onReady: (e) => [e.browserId, e.tabId ?? 0],
  onDiscarded: (e) => [toAppUrl(e.url)],
  onPasswordPrompt: (e) => [e],
  onAutofillPrompt: (e) => ("closed" in e ? [null, e.receipt] : [e, e.receipt]),
  onPreferredSize: (e) => [e],
};

type NativeHandle = Omit<
  WebViewHandle,
  "evaluate" | "loadUrl" | "downloadFavicon" | "answerPasswordOffer" | "answerAutofillOffer" | "discard" | "sleepIfEligible" | "nativeTag" | "requestPictureInPicture" | "takeControlPress"
> & {
  requestPictureInPicture(clickAt: number, control: number): Promise<boolean>;
  takeControlPress(clickAt: number, control: number): Promise<boolean>;
  evaluate(code: string): Promise<string | null>;
  downloadFavicon(url: string): Promise<FaviconImage | null>;
  loadUrl(url: string, userInitiated?: boolean): Promise<void>;
  answerPasswordOffer(receipt: string, presentation: string, answer: string, username: string | null, password: string | null): Promise<string>;
  answerAutofillOffer(receipt: string, presentation: string, answer: string): Promise<string>;
  discard(unload: boolean): Promise<DiscardOutcome>;
  sleepIfEligible(waivingPinned: boolean): Promise<DiscardOutcome>;
};

const NativeWebView = requireNativeViewManager<NativeProps>("SolaraCEF");
let NativeWebKitView: typeof NativeWebView | undefined;
const webKitView = () => (NativeWebKitView ??= requireNativeViewManager<NativeProps>("SolaraWebKit"));

const VIEW_RETRIES = 3;
const isViewMissing = (error: unknown) =>
  (error as { code?: unknown } | null)?.code === "ERR_ARGUMENT_CAST" &&
  /Unable to find the '\w+' view with tag/.test(String((error as { message?: unknown }).message));

type HandleCall = <T>(fallback: T, fn: (view: NativeHandle) => Promise<T>) => Promise<T>;

function webViewHandle(call: HandleCall, nativeTag: () => number | null): WebViewHandle {
  const answerCredential = <T,>(fallback: T, answer: (view: NativeHandle) => Promise<T>) =>
    call(fallback, answer).catch(() => { throw new Error("Credential answer failed"); });
  const passwordOutcomes: readonly string[] = ["applied", "declined", "dismissed", "retired", "rejected"];
  return {
    nativeTag,
    loadUrl: (url, options) =>
      call(undefined, (n) => n.loadUrl(toEngineUrl(url), options?.userInitiated ?? false)),
    goBack: () => call(undefined, (n) => n.goBack()),
    goForward: () => call(undefined, (n) => n.goForward()),
    goToOffset: (offset) => call(undefined, (n) => n.goToOffset(offset)),
    reload: () => call(undefined, (n) => n.reload()),
    forceReload: () => call(undefined, (n) => n.forceReload()),
    stopLoading: () => call(undefined, (n) => n.stopLoading()),
    focus: () => call(undefined, (n) => n.focus()),
    setMuted: (muted) => call(undefined, (n) => n.setMuted(muted)),
    zoomStep: (direction) => call(undefined, (n) => n.zoomStep(direction)),
    find: (text, forward, findNext) => call(undefined, (n) => n.find(text, forward, findNext)),
    stopFinding: (clear) => call(undefined, (n) => n.stopFinding(clear)),
    print: () => call(undefined, (n) => n.print()),
    runPageCommand: (name) => call(undefined, (n) => n.runPageCommand(name)),
    showDevTools: (panel) => call(undefined, (n) => n.showDevTools(panel)),
    executeJavaScript: (code) => call(undefined, (n) => n.executeJavaScript(code)),
    evaluate: async <T,>(code: string) => {
      const json = await call(null, (n) => n.evaluate(code));
      if (json == null) return null;
      try {
        return JSON.parse(json) as T;
      } catch {
        return null;
      }
    },
    navigationEntries: async () => (await call([], (n) => n.navigationEntries())).map((e) => ({ ...e, url: toAppUrl(e.url) })),
    capturePicture: (scale) => call(null, (n) => n.capturePicture(scale)),
    downloadImage: (url, maxPixels) => call(null, (n) => n.downloadImage(url, maxPixels)),
    downloadFavicon: (url) => call(null, (n) => n.downloadFavicon(url)),
    mediaCommand: (action, seconds) => call(undefined, (n) => n.mediaCommand(action, seconds)),
    requestPictureInPicture: (press) => call(false, (n) => n.requestPictureInPicture(press.clickAt, press.control)),
    takeControlPress: (press) => call(false, (n) => n.takeControlPress(press.clickAt, press.control)),
    exitPictureInPicture: () => call(undefined, (n) => n.exitPictureInPicture()),
    getSecurityInfo: () => call(null, (n) => n.getSecurityInfo()),
    pageCookies: (urls) => call<PageCookie[]>([], (n) => n.pageCookies(urls)),
    openBlockedPopup: (id, always) => call(undefined, (n) => n.openBlockedPopup(id, always)),
    clearSiteData: () => call({ cookies: false, storage: false }, (n) => n.clearSiteData()),
    answerPasswordOffer: async (offer, answer, edits) => {
      const outcome = await answerCredential<string>("rejected", (n) =>
        n.answerPasswordOffer(offer.receipt, offer.presentation, answer, edits?.username ?? null, edits?.password ?? null));
      return (passwordOutcomes.includes(outcome) ? outcome : "rejected") as PasswordOfferOutcome;
    },
    answerAutofillOffer: async (offer, answer) => {
      const outcome = await answerCredential<string>("rejected", (n) => n.answerAutofillOffer(offer.receipt, offer.presentation, answer));
      return (passwordOutcomes.includes(outcome) ? outcome : "rejected") as AutofillOfferOutcome;
    },
    executeExtensionAction: (extensionId) => call(null, (n) => n.executeExtensionAction(extensionId)),
    resolveDisplayMedia: (id, sourceId, audio = false) => call(undefined, (n) => n.resolveDisplayMedia(id, sourceId, audio)),
    mediaCaptureSourceId: () => call(null, (n) => n.mediaCaptureSourceId()),
    resolveUnresponsive: (terminate) => call(undefined, (n) => n.resolveUnresponsive(terminate)),
    discard: (options) => call<DiscardOutcome>("refused", (n) => n.discard(options?.unload ?? false)),
    reasonsNotToSleep: () => call<string[] | null>(null, (n) => n.reasonsNotToSleep()),
    sleepIfEligible: (options) => call<DiscardOutcome>("refused", (n) => n.sleepIfEligible(options?.waivingPinned ?? false)),
    setFrozen: (frozen) => call(undefined, (n) => n.setFrozen(frozen)),
  };
}

export const PAGE_GONE = "ERR_NO_PAGE";

export type PageInvoke = (method: string, args: unknown[]) => Promise<unknown>;

const noteRefusedPageCall = (method: string, error: unknown) => {
  if (method === "answerPasswordOffer" || method === "answerAutofillOffer") {
    console.warn("[pool] credential answer refused");
    return;
  }
  const { code, message } = (error ?? {}) as { code?: unknown; message?: unknown };
  console.warn(`[pool] ${method} refused: ${typeof code === "string" ? code : "no code"}${typeof message === "string" && message ? ` (${message})` : ""}`);
};

export function pooledWebViewHandle(invoke: PageInvoke): WebViewHandle {
  const view = new Proxy({} as NativeHandle, {
    get: (_, method) => (...args: unknown[]) =>
      invoke(String(method), args).catch((error: unknown) => {
        noteRefusedPageCall(String(method), error);
        throw error;
      }),
  });
  const call: HandleCall = async (fallback, fn) => {
    try {
      return await fn(view);
    } catch (error) {
      if ((error as { code?: unknown } | null)?.code === PAGE_GONE) return fallback;
      throw error;
    }
  };
  return webViewHandle(call, () => null);
}

export type ViewEventName = Handlers;
export type ViewEventPayload<K extends ViewEventName> = NativeEvents[K];

export const unwrapPageEvent = <K extends Handlers>(name: K, payload: NativeEvents[K]) =>
  unwrap[name](payload);

const pageAuthority = requireOptionalNativeModule<{ isPageCurrent(tabId: string, sessionGeneration: string, registrationGeneration: number): boolean }>("SolaraStoreAdapter");

export function deliverWebViewEvent<K extends Handlers>(props: WebViewProps, name: K, payload: NativeEvents[K] & { storeReport?: StoreReportDisposition }): boolean {
  const report = payload.storeReport;
  if (report?.kind === "rejected") return false;
  if (report?.kind === "reserved" && (!props.transferKey || !pageAuthority?.isPageCurrent(props.transferKey, report.sessionGeneration, report.registrationGeneration))) return false;
  if (report && props.acceptStoreReport?.(report) === false) return false;
  const handler = props[name] as ((...args: unknown[]) => void) | undefined;
  if (!handler) return false;
  handler(...unwrapPageEvent(name, payload));
  if (report) props.onStoreEventHandled?.(report);
  return true;
}

export const WebView = forwardRef<WebViewHandle, WebViewProps>(function WebView(props, ref) {
  const native = useRef<NativeHandle>(null);
  useImperativeHandle(ref, () => {
    const call: HandleCall = async (fallback, fn) => {
      for (let attempt = 0; ; attempt++) {
        const view = native.current;
        if (!view) return fallback;
        try {
          return await fn(view);
        } catch (error) {
          if (!isViewMissing(error)) throw error;
          if (attempt >= VIEW_RETRIES || native.current !== view) return fallback;
          await new Promise((resolve) => setTimeout(resolve, 16 * (attempt + 1)));
        }
      }
    };
    return webViewHandle(call, () => findNodeHandle(native.current as Parameters<typeof findNodeHandle>[0]));
  });

  const nativeProps: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(props)) {
    if (key === "engine" || key === "acceptStoreReport" || key === "onStoreEventHandled") continue;
    if (key === "url" || key === "shownUrl") {
      nativeProps[key] = typeof value === "string" ? toEngineUrl(value) : value;
      continue;
    }
    const map = unwrap[key as Handlers] as ((e: unknown) => unknown[]) | undefined;
    nativeProps[key] =
      map && typeof value === "function"
        ? (e: NativeSyntheticEvent<NativeEvents[Handlers] & { storeReport?: StoreReportDisposition }>) => deliverWebViewEvent(props, key as Handlers, e.nativeEvent)
        : value;
  }

  const Native = props.engine === "webkit" ? webKitView() : NativeWebView;
  return (
    <Native
      // @ts-expect-error expo view managers accept a ref to their AsyncFunctions
      ref={native}
      {...(nativeProps as NativeProps)}
    />
  );
});
