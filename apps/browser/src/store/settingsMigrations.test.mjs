import assert from "node:assert/strict";
import { test } from "node:test";
const { useBrowser } = await import("../../test-fixtures/workspace/legacyWorkspace.ts");
const { DEFAULT_SETTINGS, migrateSavedSettings } = await import("../../test-fixtures/workspace/settings.ts");

const S = () => useBrowser.getState();

test("the toolbar stays put while scrolling by default", () => {
  assert.equal(DEFAULT_SETTINGS.hideToolbarWhileScrolling, false);
  S().hydrate({});
  assert.equal(S().settings.hideToolbarWhileScrolling, false);
});

test("a profile saved with the old default is turned off once", () => {
  const saved = { ...DEFAULT_SETTINGS, hideToolbarWhileScrolling: true, chosen: ["hideToolbarWhileScrolling"], inferred: [], migrations: undefined };
  S().hydrate({ settings: saved });
  assert.equal(S().settings.hideToolbarWhileScrolling, false);
  assert.ok(S().settings.migrations.includes("toolbarStaysOnScroll"));
  assert.ok(S().settings.chosen.includes("hideToolbarWhileScrolling"), "stays chosen so sync carries the change");
});

test("turning it back on survives the next launch", () => {
  S().hydrate({ settings: { ...DEFAULT_SETTINGS, hideToolbarWhileScrolling: true, migrations: undefined } });
  S().updateSettings({ hideToolbarWhileScrolling: true });
  const relaunched = JSON.parse(JSON.stringify(S().settings));
  S().hydrate({ settings: relaunched });
  assert.equal(S().settings.hideToolbarWhileScrolling, true);
});

test("a new profile that turns it on keeps it on", () => {
  S().hydrate({});
  S().updateSettings({ hideToolbarWhileScrolling: true });
  S().hydrate({ settings: JSON.parse(JSON.stringify(S().settings)) });
  assert.equal(S().settings.hideToolbarWhileScrolling, true);
});

test("the battery saver migration still runs alongside it", () => {
  const migrated = migrateSavedSettings({ batterySaver: false, hideToolbarWhileScrolling: true, chosen: ["batterySaver"] });
  assert.equal(migrated.batterySaverWhen, "never");
  assert.equal("batterySaver" in migrated, false);
  assert.equal(migrated.hideToolbarWhileScrolling, false);
  assert.deepEqual(migrated.migrations, ["toolbarStaysOnScroll", "selectionSearchOff"]);
  assert.equal(migrateSavedSettings(undefined), undefined);
});

test("the selection Search bubble starts off, and turns off once for profiles that never chose it", () => {
  S().hydrate({});
  assert.equal(S().settings.showSelectionSearch, false);
  const untouched = migrateSavedSettings({ showSelectionSearch: true, chosen: [], inferred: [], migrations: ["toolbarStaysOnScroll"] });
  assert.equal(untouched.showSelectionSearch, false);
  assert.deepEqual(untouched.migrations, ["toolbarStaysOnScroll", "selectionSearchOff"]);
  const inferred = migrateSavedSettings({ showSelectionSearch: true, chosen: ["showSelectionSearch", "sidebarWidth"], inferred: ["showSelectionSearch", "sidebarWidth"], migrations: [] });
  assert.equal(inferred.showSelectionSearch, false);
  assert.deepEqual(inferred.chosen, ["sidebarWidth"]);
  assert.deepEqual(inferred.inferred, ["sidebarWidth"]);
});

test("someone who chose the selection Search bubble keeps their choice", () => {
  const chosenOn = migrateSavedSettings({ showSelectionSearch: true, chosen: ["showSelectionSearch"], inferred: [], migrations: ["toolbarStaysOnScroll"] });
  assert.equal(chosenOn.showSelectionSearch, true);
  const legacy = migrateSavedSettings({ showSelectionSearch: true });
  assert.equal(legacy.showSelectionSearch, true);
  S().hydrate({});
  S().updateSettings({ showSelectionSearch: true });
  S().hydrate({ settings: JSON.parse(JSON.stringify(S().settings)) });
  assert.equal(S().settings.showSelectionSearch, true);
});

test("pinned tabs stand out unless someone picks the classic look, and that choice survives a relaunch", () => {
  S().hydrate({});
  assert.equal(S().settings.classicPinnedTabs ?? false, false);
  S().updateSettings({ classicPinnedTabs: true });
  S().hydrate({ settings: JSON.parse(JSON.stringify(S().settings)) });
  assert.equal(S().settings.classicPinnedTabs, true);
  assert.ok(S().settings.chosen.includes("classicPinnedTabs"));
});
