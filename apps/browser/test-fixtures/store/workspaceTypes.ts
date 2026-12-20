import type { BookmarksSlice } from "./bookmarks";
import type { GroupsSlice } from "./groups";
import type { HistorySlice } from "./history";
import type { OrganizeSlice } from "./organize";
import type { PeekSlice } from "./peek";
import type { ProfilesSlice } from "./profiles";
import type { SettingsSlice } from "./settings";
import type { SplitsSlice } from "./splits";
import type { TabsSlice } from "./tabs";
import type { UiSlice } from "./ui";
import type { WindowsSlice } from "./windows";

export type BrowserState = ProfilesSlice &
  WindowsSlice &
  TabsSlice &
  GroupsSlice &
  OrganizeSlice &
  SplitsSlice &
  HistorySlice &
  BookmarksSlice &
  SettingsSlice &
  UiSlice &
  PeekSlice;
