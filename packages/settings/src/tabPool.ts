import { requireOptionalNativeModule, type EventSubscription } from "expo-modules-core";

export type PooledPageProps = {
  pageColor?: string | null;
  contentsBackgroundColor?: string | null;
  autoPictureInPicture?: boolean;
  shownUrl?: string | null;
  navigationSeq?: number | null;
  contextRevision?: number;
  wasNewTab?: boolean;
  newTabShownUrl?: string | null;
};

export type PooledPageIdentity = { tabId: string; sessionGeneration: string; registrationGeneration: number };
export type PooledPresentationName =
  | "onPageIssue"
  | "onReady"
  | "onNavigationChange"
  | "onDownloadNavigation"
  | "onLoadError"
  | "onProgress"
  | "onMedia"
  | "onPasswordPrompt"
  | "onAutofillPrompt"
  | "onStatus"
  | "onCrashed"
  | "onUnresponsive"
  | "onResponsive"
  | "onFullscreen"
  | "onMediaAccess"
  | "onSecurity"
  | "onContentBlocked"
  | "onDiscarded"
  | "onPageMessage";

type PooledPageEvents = {
  onPageCreated: { engine: "chromium" | "webkit"; seq: number };
  onPageGone: Record<string, never>;
} & { [K in PooledPresentationName]: unknown };

export type PooledPageEvent<K extends keyof PooledPageEvents> = PooledPageIdentity & { contextRevision: number; eventSeq?: number; payload: PooledPageEvents[K] };
export type LivePooledPage = PooledPageIdentity & { contextRevision: number; engine: "chromium" | "webkit"; ready: { browserId: number; tabId?: number } | null; navigation: unknown | null };

export type TabPool = {
  available(): boolean;
  pageCall(tabId: string, method: string, args: unknown[], registrationGeneration?: number): Promise<unknown>;
  claimFocusPage(generation: number, tabId: string): Promise<boolean>;
  setPageProps(tabId: string, props: PooledPageProps): Promise<void>;
  livePages?(): Promise<LivePooledPage[]>;
  addListener<K extends keyof PooledPageEvents>(name: K, listener: (event: PooledPageEvent<K>) => void): EventSubscription;
  addListener(name: "onPlaced", listener: (event: { places: Record<string, string> }) => void): EventSubscription;
};

export const tabPool = requireOptionalNativeModule<TabPool>("SolaraTabPool");

export function tabPoolAvailable(): boolean {
  try {
    return tabPool?.available() ?? false;
  } catch {
    return false;
  }
}
