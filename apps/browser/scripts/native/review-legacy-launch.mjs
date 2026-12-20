import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { stripTypeScriptTypes } from "node:module";
import { fileURLToPath } from "node:url";
import { resolveInput } from "@solara/core";
import { fromLegacy, fromLegacyUrl } from "../../test-fixtures/legacy.ts";
import { useBrowser } from "../../test-fixtures/workspace/legacyWorkspace.ts";
import { migrateSavedSettings } from "../../test-fixtures/store/settings.ts";
import { downloadSession } from "../../test-fixtures/workspace/ui.ts";
import { closedWindowPresentation, inPinnedContainer, newId, snapshotTab } from "../../test-fixtures/workspace/model.ts";
import { parkWindowPins } from "../../test-fixtures/workspace/parkedPins.ts";
import { bookmarkUuidFor } from "../../test-fixtures/workspace/bookmarks.ts";
import { leftDownloadStaging } from "@solara/solaracore";

const repo = new URL("../../../../", import.meta.url);
const source = execFileSync("git", ["-C", fileURLToPath(repo), "show", "cf98128d9^:apps/browser/src/lib/persist.ts"], { encoding: "utf8" });
const chunk = (start, end) => source.slice(source.indexOf(start), source.indexOf(end));
const historicalCode = [
  chunk("function parsed<T>", "function write("),
  chunk("const byId", "type SessionV2"),
  chunk("export function loadSession", "let flush:").replace("export function", "function"),
].join("\n");
const loadSession = new Function(
  "leftDownloadStaging", "downloadSession", "parkWindowPins", "newId", "closedWindowPresentation", "inPinnedContainer", "snapshotTab",
  "let droppedPrivateDownloads = false;\n" + stripTypeScriptTypes(historicalCode) + "\nreturn loadSession",
)(leftDownloadStaging, downloadSession, parkWindowPins, newId, closedWindowPresentation, inPinnedContainer, snapshotTab);
const read = (value) => ({ contents: JSON.stringify(value) });
const hydrate = (data) => {
  useBrowser.getState().hydrate(data);
  return useBrowser.getState();
};

const raw = JSON.parse(readFileSync(new URL("native/SolaraKit/Tests/Fixtures/legacy-launch/session.json", repo), "utf8"));
const original = hydrate(loadSession(read(raw), null));
assert.equal(original.windows.w.profileId, "work");
assert.equal(original.windows.w.activeTabIds.work, "a");
assert.equal(original.ui.lastProfileId, "work");
assert.equal(original.tabs.a.url, raw.tabs[0].url);
assert.equal(original.settings.openLinksInSmallYahu, raw.settings.openLinksInSmallYahu);
assert.deepEqual(original.settings.littleSolaraSize, raw.settings.littleSolaraSize);
const aliasOnly = { ...raw, settings: { smallYahuSize: [801, 601], openLinksInSmallYahu: false } };
assert.deepEqual(hydrate(loadSession(read(aliasOnly), null)).settings.littleSolaraSize, [900, 640]);
assert.deepEqual(fromLegacy(aliasOnly.settings).littleSolaraSize, [801, 601]);
assert.equal(resolveInput(fromLegacyUrl(" NETNYAHOO://history ".trim())), "solara://history");

const retained = {
  version: 2,
  settings: { restoreSession: false, appearance: "dark", opaque: "\ud800" },
  windows: [{ id: "w", profileId: "default", tabIds: ["t"], activeTabIds: { default: "t" }, keptOnClose: true }],
  tabs: [{ id: "t", windowId: "w", profileId: "default", url: "https://retained.example/" }],
};
for (let attempt = 0; attempt < 2; attempt += 1) {
  const state = hydrate(loadSession(read(retained), null));
  assert.equal(state.windows.w.activeTabIds.default, "t");
  assert.equal(state.tabs.t.url, retained.tabs[0].url);
  assert.equal(state.settings.appearance, "dark");
  assert.equal(state.settings.opaque.charCodeAt(0), 0xd800);
}

assert.equal(loadSession({ missing: true }, read({ downloads: [{ filename: "existing.txt" }] })), null);
assert.throws(() => loadSession(read({ ...retained, tabs: [...retained.tabs, null] }), null), TypeError);
const markers = "toolbarStaysOnScroll,selectionSearchOff";
assert.deepEqual(migrateSavedSettings({ migrations: markers, chosen: [], showSelectionSearch: true, hideToolbarWhileScrolling: true }),
  { migrations: markers, chosen: [], showSelectionSearch: true, hideToolbarWhileScrolling: true });
const unknown = migrateSavedSettings({ extensionState: { label: "netnyahoo://history", smallYahuSize: "opaque" } });
assert.deepEqual(unknown.extensionState, { label: "netnyahoo://history", smallYahuSize: "opaque" });
assert.equal(bookmarkUuidFor("bm-1"), "de8f26f1-cf94-4896-bcf5-f260fa6f106a");
assert.notEqual(bookmarkUuidFor("\u00e9"), bookmarkUuidFor("e\u0301"));
const profileFallback = hydrate(loadSession(read({
  version: 2,
  profiles: { default: { id: "default", name: "Personal" }, work: { id: "work", name: "Work" } },
  profileOrder: ["work", "default"],
  settings: { defaultProfileId: null },
}), null));
assert.equal(profileFallback.settings.defaultProfileId, "work");

const firstId = "\u00e9";
const secondId = "e\u0301";
const distinctProfiles = hydrate(loadSession(read({
  version: 2,
  profiles: { [firstId]: { id: firstId, name: "First" }, [secondId]: { id: secondId, name: "Second" } },
  profileOrder: [firstId, secondId],
  lastProfileId: firstId,
  windows: [{ id: "w", profileId: firstId, tabIds: ["second", "first"], activeTabIds: {} }],
  tabs: [{ id: "second", windowId: "w", profileId: secondId }, { id: "first", windowId: "w", profileId: firstId }],
}), null));
assert.equal(distinctProfiles.windows.w.profileId, firstId);
assert.equal(distinctProfiles.windows.w.activeTabIds[firstId], "first");
assert.equal(distinctProfiles.ui.lastProfileId, firstId);
console.log("Historical loadSession and current JS hydration, URL, Settings and bookmark assertions passed");
