import { readFileSync, writeFileSync } from "node:fs";
import { resolveInput } from "@solara/core";
import { LEGACY_KEYS, fromLegacyUrl } from "../../test-fixtures/legacy.ts";
import { runsJavaScript } from "../../test-fixtures/lib/scriptUrls.ts";
import { bookmarkUuidFor } from "../../test-fixtures/store/bookmarks.ts";
import { useBrowser } from "../../test-fixtures/workspace/legacyWorkspace.ts";
import { DEFAULT_SETTINGS } from "../../test-fixtures/store/settings.ts";

const [output] = process.argv.slice(2);
if (!output || process.argv.length !== 3) {
  throw new Error("usage: node --import ./test-fixtures/test-loader.mjs scripts/native/record-legacy-launch.mjs <output.json>");
}

const fixtures = new URL("../../../../native/SolaraKit/Tests/Fixtures/", import.meta.url);
const read = (path) => readFileSync(new URL(path, fixtures), "utf8");
const parseDocument = (text) => JSON.parse(text.startsWith("\uFEFF") ? text.slice(1) : text);
const byId = (rows) => Object.fromEntries(rows.map((row) => [row.id, row]));
const settingsKeys = [
  "defaultProfileId", "openLinksInLittleSolara", "littleSolaraSize", "shortcuts", "shortcutPrecedence",
  "chosen", "inferred", "migrations", "newTabButtonPosition", "hideToolbarWhileScrolling",
  "showSelectionSearch", "batterySaverWhen", "restoreSession", "allowJavaScriptFromAppleEvents", "extensionState",
];
const projectSettings = (settings) => Object.fromEntries(settingsKeys.map((key) => [key, settings[key]]));
const memberNames = ["openLinksInSmallYahu", "smallYahuSize"];
const shortcutIds = ["newSmallYahu", "toggleOpenLinksInSmallYahu"];
const rename = (source, names) => {
  if (source == null || typeof source !== "object" || Array.isArray(source)) return source;
  return Object.fromEntries(Object.entries(source).flatMap(([key, value]) => {
    if (!names.includes(key)) return [[key, value]];
    const current = LEGACY_KEYS[key];
    return Object.hasOwn(source, current) ? [] : [[current, value]];
  }));
};
const renameSettings = (saved) => {
  if (saved == null) return saved;
  const result = rename(saved, memberNames);
  for (const key of ["shortcuts", "shortcutPrecedence"]) {
    if (Object.hasOwn(result, key)) result[key] = rename(result[key], shortcutIds);
  }
  for (const key of ["chosen", "inferred"]) {
    if (Array.isArray(result[key])) result[key] = result[key].map((id) => memberNames.includes(id) ? LEGACY_KEYS[id] : id);
  }
  return result;
};

const old = parseDocument(read("legacy-launch/session.json"));
const records = { ...old, windows: byId(old.windows), tabs: byId(old.tabs) };
const projectSession = (state) => ({
  profileOrder: state.profileOrder,
  selectedProfile: state.windows.w.profileId,
  activeTab: state.windows.w.activeTabIds.work,
  focusedWindow: state.ui.focusedWindowId,
  lastProfile: state.ui.lastProfileId,
  url: state.tabs.a.url,
  pinnedUrl: state.tabs.a.pinnedUrl,
  favicon: state.tabs.a.favicon,
  title: state.tabs.a.title,
  customPayload: state.tabs.a.customPayload,
  sourceUrl: state.tabs.b.url,
  closedUrl: state.closedTabs[0].tab.url,
  settings: projectSettings(state.settings),
});

useBrowser.getState().hydrate(records);
const historicalSession = projectSession(useBrowser.getState());
useBrowser.getState().hydrate({ ...records, settings: renameSettings(old.settings) });
const session = projectSession(useBrowser.getState());
for (const key of ["url", "pinnedUrl", "favicon", "sourceUrl", "closedUrl"]) {
  session[key] = fromLegacyUrl(historicalSession[key]);
}

const preferences = [
  ["missing", undefined],
  ["archived implicit choices", parseDocument(read("sessions/legacy-settings/session.json")).settings],
  ["archived explicit choices", parseDocument(read("sessions/legacy-settings-chosen/session.json")).settings],
  ["explicit opt-in", { chosen: ["batterySaver", "showSelectionSearch"], inferred: [], batterySaver: true, showSelectionSearch: true }],
  ["current null takes precedence", { openLinksInSmallYahu: true, openLinksInLittleSolara: null, shortcuts: { newSmallYahu: ["n"], newLittleSolara: [""] } }],
  ["legacy bookkeeping aliases", { smallYahuSize: [500, 400], chosen: ["smallYahuSize", null, 7], inferred: ["smallYahuSize", 7] }],
  ["opaque entries alongside migrated preferences", {
    newTabPosition: "top", batterySaver: false, chosen: [null, 7, 7, {}, {}, "newTabPosition", "batterySaver"],
    inferred: [null, "newTabPosition", "showSelectionSearch"],
  }],
  ["current values with completed migrations", { migrations: ["toolbarStaysOnScroll", "selectionSearchOff"], hideToolbarWhileScrolling: true, showSelectionSearch: true, restoreSession: false }],
  ["string migration markers", { migrations: "toolbarStaysOnScroll,selectionSearchOff", chosen: [], hideToolbarWhileScrolling: true, showSelectionSearch: true }],
  ["partial string migration markers", { migrations: "toolbarStaysOnScroll😀", chosen: [], hideToolbarWhileScrolling: true, showSelectionSearch: true }],
  ["opaque Settings", {
    openLinksInSmallYahu: true,
    newSmallYahu: "opaque top-level data",
    extensionState: { label: "netnyahoo://history", smallYahuSize: "opaque", nested: [{ newSmallYahu: "netnyahoo://yahu" }] },
    shortcuts: { newSmallYahu: ["netnyahoo://history"], external: { smallYahuSize: "opaque" } },
  }],
].map(([name, input]) => {
  useBrowser.getState().hydrate({ settings: renameSettings(input) });
  return { name, input: input ?? null, expected: projectSettings(useBrowser.getState().settings) };
});

const search = "https://search.example/?q=";
const urls = [
  " NETNYAHOO://history?q=a ", "netnyahoo://settings/sync", "netnyahoo://yahu?level=2", "chrome://yahu",
  "chrome://yahu/\u0301", "netnyahoo://yahu#\u0301", "netnyahoo://yahoo", "chrome://yahuu",
  "View-Source:NETNYAHOO://downloads", "view-source:chrome://yahu#x", " https://example.com/?next=netnyahoo://yahu ",
  "netnyahoo://YAHU/?two words", "netnyahoo://", "", "about:blank", "? netnyahoo://history",
  "\uFEFFnetnyahoo://settings\u00A0", "view-source:netnyahoo://yahu?q=two words", "netnyahoo://yahu:123",
  "netnyahoo://yahu@host", "chrome://YAHU/\u0301",
  "javascript:0", "\u0000Ja\nVaScript:0", "view-source:javascript:0",
].map((input) => ({
  input,
  renamed: fromLegacyUrl(input),
  resolved: resolveInput(fromLegacyUrl(input.trim()), search),
  runsJavaScript: runsJavaScript(input, DEFAULT_SETTINGS),
}));

const admission = [
  read("sessions/unparseable-session/session.json"), read("sessions/wrong-version/session.json"),
  '{"version":02}', '{"version":2.}', '{"version":2,"settings":{"appearance":"dark\n"}}',
  '{"version":2,"settings":{"appearance":"d\\u0061rk\t"}}', '{"version":2,"settings":{},}',
  '{"version":2,"unused":1e+}', '{"version":2,"unused":"\\q"}', '{"version":2,"unused":true}false',
  '{"version":2e0,"unused":"\\ud800","settings":{"appearance":"d\\u0061rk"}}',
  '{"version":2,"settings":{"defaultProfileId":"\\ud800"}}',
  '{"version":2,"settings":{"future":{"\\ud800":1,"\\ufffd":2}}}',
  '{"version":1,"version":2,"settings":{"sidebarWidth":1e2}}', '{"version":2,"unused":1e999}',
  '\uFEFF{"version":2}', '\uFEFF\uFEFF{"version":2}', '{"version":2,"unused":+1}', '{"version":2,"unused":[0,]}',
  '{"version":2,"unused":{"a\n":0}}', '{"version":2,"unused":0}\t\r\n ',
].map((input) => {
  try {
    const parsed = parseDocument(input);
    const expected = parsed?.version === 2 ? "accepted" : "version";
    const hasLoneSurrogate = (value) => typeof value === "string" && /[\uD800-\uDFFF]/u.test(value);
    const hasUnrepresentableKey = (value) => value != null && typeof value === "object"
      && Object.entries(value).some(([key, item]) => hasLoneSurrogate(key) || hasUnrepresentableKey(item));
    const refuses = hasUnrepresentableKey(parsed) || hasLoneSurrogate(parsed?.settings?.defaultProfileId);
    return { input, expected, nativeExpected: refuses ? "unrepresentable" : expected };
  } catch {
    return { input, expected: "syntax", nativeExpected: "syntax" };
  }
});

const bookmarkIds = [
  "bm-1", "é", "e\u0301", "\ud800", "\udc00", "\u{f0000}", "a😀z",
  "8d05c91f-ba6c-45d6-bc0c-623a10af00da", "8D05C91F-BA6C-45D6-BC0C-623A10AF00DA",
].map((input) => ({ input, expected: bookmarkUuidFor(input) }));

writeFileSync(output, JSON.stringify({ historicalSession, session, preferences, search, urls, admission, bookmarkIds }, null, 2) + "\n");
