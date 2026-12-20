import { type CustomSearchEngine, type EngineInput, type ExtensionSearchEngine } from "@solara/core";
import type { ShortcutPrecedence } from "@solara/shell";
import type { PageEngine } from "@solara/solaracore";

import type { DeveloperModeState } from "../lib/developerMode";

export type SearchEngineId = string;

export type BatterySaverWhen = "lowBattery" | "unplugged" | "never";

export type Settings = {
  warnBeforeQuitting: boolean;
  warnBeforeClosingWindow: boolean;
  restoreSession: boolean;
  loadAllProfilesAtLaunch: boolean;
  searchEngine: SearchEngineId;
  customSearchUrl: string;
  customSearchEngines: CustomSearchEngine[];
  extensionSearchEngines: ExtensionSearchEngine[];
  searchSuggestions: boolean;
  showSelectionSearch: boolean;
  commandBarPreference: "website" | "search";

  tabLayout: "sidebar" | "top";
  hideToolbarWhileScrolling: boolean;
  newTabPosition: "top" | "bottom" | "nextToCurrent";
  newTabButtonPosition: "top" | "bottom";
  newTabOpens: "page" | "commandBar";
  warnBeforeClosingLastTab: boolean;
  undoReopensClosedTab: boolean;
  warnBeforeMovingTabsToProfile: boolean;
  shareTabsAcrossWindows: boolean;
  tabReorderHaptics: boolean;
  extendWebsiteColor: boolean;
  cmdClickCreatesTabGroup: boolean;
  optShiftClickOpensInGroup: boolean;
  peekModifier: PeekModifier;
  pinnedLinkTarget: "peek" | "tab" | "littleSolara";
  splitLinkModifier: SplitLinkModifier;
  autoGroupMeetingTabs: boolean;
  cleanUpInactiveTabsAfterHours: number | null;
  suggestTabCleanUp: boolean;
  mutedSites: string[];
  neverTranslateSites: Record<string, string[]>;
  developerMode: Record<string, DeveloperModeState>;
  autoPictureInPicture: boolean;
  videoUpscaling: boolean;
  sidebarMediaControls: boolean;
  hoverCardMemoryUsage: boolean;
  sidebarPosition: "left" | "right";
  sidebarWidth: number;
  sidebarIconsOnly: boolean;
  showSidebarButton: boolean;
  showClearButton: boolean;
  balancedTopApps: boolean;
  pinnedTabIconRing: boolean;
  classicPinnedTabs?: boolean;
  selectedTabGlow: SelectedTabGlow;
  pageScrollBars: "system" | "thin";
  fadeUnloadedTabs: boolean;
  showUnreadBadges: boolean;
  sleepInactiveTabs: boolean;
  sleepTabsAfterMinutes: number;
  keepAwakeSites: string[];
  keepAwakeAdoptedProfiles: string[];
  warnBeforeClosingTabGroup: boolean;
  batterySaverWhen: BatterySaverWhen;
  extensionSidePanelWidth: number;

  showFullUrl: boolean;
  allowJavaScriptFromAppleEvents: boolean;
  cliControl: boolean;
  bookmarksBar: "always" | "newTab" | "never";
  hideBookmarksBarImport: boolean;

  appearance: "auto" | "light" | "dark";
  addressBar: "toolbar" | "sidebar";
  commandBarPlacement: "field" | "centred";
  spacesFollowAppearance: boolean;
  lightColorsKeepWhiteText?: boolean;

  defaultProfileId: string;

  shortcuts: Record<string, string[]>;
  shortcutPrecedence: Record<string, ShortcutPrecedence>;

  openLinksInLittleSolara: boolean;
  littleSolaraKeepsNewTabLinks: boolean;
  littleSolaraSize: [number, number];

  pageEngine: PageEngine;
  websiteEngines: Record<string, PageEngine>;
  protectedVideoInWebKit: boolean;

  chosen?: string[];
  inferred?: string[];
  migrations?: string[];
  fileOwn?: { covered: string[]; own: Record<string, unknown> };
};

export type SelectedTabGlow = "full" | "soft" | "off";

export type PeekModifier = "alt" | "shift" | "off";

export type SplitLinkModifier = "altShift" | "alt";

export const DEFAULT_PROFILE_ID = "default";

const TOOLBAR_STAYS_ON_SCROLL = "toolbarStaysOnScroll";
const SELECTION_SEARCH_OFF = "selectionSearchOff";

export const DEFAULT_SETTINGS: Settings = {
  warnBeforeQuitting: true,
  warnBeforeClosingWindow: true,
  restoreSession: true,
  loadAllProfilesAtLaunch: false,
  searchEngine: "google",
  customSearchUrl: "",
  customSearchEngines: [],
  extensionSearchEngines: [],
  searchSuggestions: true,
  showSelectionSearch: false,
  commandBarPreference: "website",
  tabLayout: "sidebar",
  hideToolbarWhileScrolling: false,
  newTabPosition: "top",
  newTabButtonPosition: "top",
  newTabOpens: "page",
  warnBeforeClosingLastTab: true,
  undoReopensClosedTab: false,
  warnBeforeMovingTabsToProfile: true,
  shareTabsAcrossWindows: false,
  tabReorderHaptics: true,
  extendWebsiteColor: true,
  cmdClickCreatesTabGroup: true,
  optShiftClickOpensInGroup: true,
  peekModifier: "shift",
  pinnedLinkTarget: "peek",
  splitLinkModifier: "altShift",
  autoGroupMeetingTabs: true,
  cleanUpInactiveTabsAfterHours: null,
  suggestTabCleanUp: true,
  mutedSites: [],
  neverTranslateSites: {},
  developerMode: {},
  autoPictureInPicture: true,
  videoUpscaling: true,
  sidebarMediaControls: true,
  hoverCardMemoryUsage: true,
  sidebarPosition: "left",
  sidebarWidth: 190,
  sidebarIconsOnly: false,
  showSidebarButton: true,
  showClearButton: true,
  balancedTopApps: false,
  pinnedTabIconRing: false,
  selectedTabGlow: "full",
  pageScrollBars: "system",
  fadeUnloadedTabs: false,
  showUnreadBadges: true,
  sleepInactiveTabs: true,
  sleepTabsAfterMinutes: 30,
  keepAwakeSites: [],
  keepAwakeAdoptedProfiles: [],
  warnBeforeClosingTabGroup: true,
  batterySaverWhen: "lowBattery",
  extensionSidePanelWidth: 360,
  showFullUrl: false,
  allowJavaScriptFromAppleEvents: false,
  cliControl: false,
  bookmarksBar: "never",
  hideBookmarksBarImport: false,
  appearance: "auto",
  addressBar: "toolbar",
  commandBarPlacement: "field",
  spacesFollowAppearance: true,
  defaultProfileId: DEFAULT_PROFILE_ID,
  shortcuts: {},
  shortcutPrecedence: {},
  openLinksInLittleSolara: true,
  littleSolaraKeepsNewTabLinks: false,
  littleSolaraSize: [900, 640],
  pageEngine: "chromium",
  websiteEngines: {},
  migrations: [TOOLBAR_STAYS_ON_SCROLL, SELECTION_SEARCH_OFF],
  protectedVideoInWebKit: true,
};

export function ownSetting<K extends keyof Settings>(settings: Settings, name: K): Settings[K] | undefined {
  const file = settings.fileOwn;
  if (!file?.covered.includes(name)) return settings[name];
  return file.own[name] as Settings[K] | undefined;
}

export type SettingsSlice = {
  settings: Settings;
  updateSettings(patch: Partial<Settings>, options?: { fromSync?: boolean }): void;
  setSearchEngine(id: string): void;
  addCustomEngine(input: EngineInput): { id: string } | { error: string };
  updateCustomEngine(id: string, input: EngineInput): string | null;
  removeCustomEngine(id: string): void;
};
