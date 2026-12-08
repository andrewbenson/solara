import { settingsProbe } from "../../../scripts/lib/settings-probe.mjs";
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { DatabaseSync } from "node:sqlite";
import { parseArgs } from "node:util";
import { attach, launch, reporter, sleep } from "../../../scripts/lib/instance.mjs";

const HELP = `usage: node settings-shift-test.mjs <Debug Solara.app> [--port N] [--attach <data dir>] [--panes a,b] [--keep]

Opens Settings in a hidden instance and switches to every pane, the first one right after the window opens.
For each pane it records every view's frame, every text and every switch's value on the first frame the pane
is on screen and again once it has settled, and fails when anything moved, appeared, disappeared or changed.
Then it checks Settings search: ⌘F focuses the field, typing finds the row, Return opens its pane, scrolls the
row into view and highlights it, Escape clears the field.

The settings.ui probe captures every NSView's frame, text and switch state when a pane appears and again
1.2 s later. Its search result gives the query, highlight and the highlighted row's frame against the viewport.
`;

const { values: flags, positionals } = parseArgs({
  allowPositionals: true,
  options: { port: { type: "string" }, attach: { type: "string" }, panes: { type: "string" }, keep: { type: "boolean" }, help: { type: "boolean", short: "h" } },
});
if (flags.help || (!positionals[0] && !flags.attach)) {
  console.log(HELP);
  process.exit(flags.help ? 0 : 2);
}

const PANES = (flags.panes ?? "general,profiles,sync,tabs,appearance,privacy,passwords,autofill,extensions,search,shortcuts,liveFolders,calendar,advanced").split(",");
const near = (a, b) => a && b && a.length === b.length && a.every((v, i) => Math.abs(v - b[i]) <= 0.5);

const scratch = flags.attach ? null : mkdtempSync(join(tmpdir(), "ac-settings-shift-"));
const data = flags.attach ? resolve(flags.attach) : join(scratch, "data");
const importSources = scratch && join(scratch, "import-sources");
const rep = reporter(join(flags.attach ?? scratch, "settings-shift-test.log"), { name: "settings-shift-test" });

const press = (key, keyCode, modifiers = []) =>
  app.probe("input.key", { windowId: "settings", key, keyCode, modifiers, send: modifiers.length === 0 });
async function performSearch(driver, query, id, downs) {
  await driver.open("general");
  await sleep(400);
  const before = (await driver.ui("search")).focusRequest;
  await press("f", 3, ["command"]);
  await waitFor(() => driver.ui("search"), state => state.focusRequest !== before, 2000, "⌘F didn't focus the search field");
  await sleep(150);
  await driver.ui("type", query);
  const typed = await waitFor(() => driver.ui("search"), state => state.query === query, 2000, "typing didn't reach the search field");
  assert.equal(typed.results[downs], id, `result ${downs + 1}`);
  for (let index = 0; index < downs; index++) await press("\uf701", 125);
  await press("\r", 36);
  const shown = await waitFor(() => driver.ui("search"), state => state.flash === id && state.anchor, 3000, `${id} wasn't highlighted`);
  await sleep(600);
  const later = await driver.ui("search");
  const state = later?.anchor ? later : shown;
  return { results: typed.results, nav: state.pane, frame: state.anchor, viewport: state.viewport };
}

async function waitFor(read, accept, timeout, label) {
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline) {
    const value = await read();
    if (accept(value)) return value;
    await sleep(30);
  }
  throw new Error(label);
}

async function checkArcThemePicker(driver) {
  const probe = (choose) => driver.write("arcThemeChoices", { id: "default", choose });
  const waitForChoices = async (test) => {
    const deadline = Date.now() + 8000;
    let last;
    do {
      last = await probe();
      if (Array.isArray(last.choices) && test(last.choices)) return last.choices;
      await sleep(100);
    } while (Date.now() < deadline);
    throw new Error(`Profile theme picker did not load the expected Arc choices: ${JSON.stringify(last)}`);
  };

  await driver.open("profiles", "default");
  assert.deepEqual(await waitForChoices(() => true), [], "unavailable Arc discovery");
  await driver.open("general");
  await untilSnapshot("settings general before reopening the profile", (state) =>
    state.windows.some((w) => w.kind === "settings" && w.settings?.search?.pane === "general"));

  const theme = (name) => JSON.parse(readFileSync(new URL(`../../../packages/import/fixtures/arc-themes/${name}.json`, import.meta.url), "utf8"));
  const spec = join(scratch, "arc-theme-fixture.json");
  writeFileSync(spec, JSON.stringify({
    browser: "arc",
    spaces: [
      { id: "z", name: "Research", profile: "Profile 2", emoji: "🔬", theme: theme("basic-appearance") },
      { id: "b", name: "Studio", theme: theme("single-orange") },
      { id: "a", name: "Review", profile: "Profile 2", theme: theme("single-orange") },
      { id: "invalid", name: "Invalid", theme: {} },
      { id: "missing", name: "No Theme" },
    ],
  }));
  const fixture = fileURLToPath(new URL("../../../packages/settings/scripts/sidebar-fixture.py", import.meta.url));
  execFileSync("python3", [fixture, spec, importSources], { timeout: 10000 });
  const sidebar = join(importSources, "Arc", "StorableSidebar.json");
  const original = readFileSync(sidebar);

  await driver.open("profiles", "default");
  assert.deepEqual(await waitForChoices((choices) => choices.length > 0), [
    { id: "z", name: "Research", emoji: "🔬" },
    { id: "a", name: "Review", emoji: null },
    { id: "b", name: "Studio", emoji: null },
  ]);
  const installation = {
    account: "paired-mac", deviceId: "paired-mac", cid: "b".repeat(32),
    transaction: "a".repeat(64), generation: 1, stopGeneration: 0,
    folder: join(scratch, "sync-fixture"), folderIdentity: "fixture:folder",
    phase: "key-saved", route: "settings", priorState: "fixture",
  };
  const waiting = {
    v: 2, enabled: true, joining: true, profiles: { default: { syncId: "profile-link", enabled: true } },
    folder: installation.folder, deviceId: installation.deviceId, joinTransaction: installation.transaction, stopGeneration: 0,
    installation, bootstrap: { phase: "awaiting-profile", transaction: installation.transaction, generation: 1 },
  };
  const syncPath = join(data, "sync.json");
  const previousSync = existsSync(syncPath) ? readFileSync(syncPath, "utf8") : null;
  const waitingText = JSON.stringify(waiting);
  const saveSync = (text) => {
    writeFileSync(syncPath + ".fixture", text, { mode: 0o600 });
    renameSync(syncPath + ".fixture", syncPath);
  };
  saveSync(waitingText);
  try {
    const { theme: applied } = await probe("z");
    assert.equal(applied?.mode, "auto", "the paired Mac saves a Profiles theme before Sync is ready");
    assert.equal(applied.translucency, 0);
    assert.deepEqual(applied.stops[0].color, { r: 0.86, g: 0.9, b: 0.97, a: 1 });
    assert.deepEqual(applied.dark.stops[0].color, { r: 0.08, g: 0.1, b: 0.16, a: 1 });
    await driver.navigate("general");
    await driver.navigate("profiles", "default");
    assert.deepEqual((await probe()).theme, applied, "the saved theme survives reopening Profiles");
    assert.equal((await driver.workspace("flush")).result, "saved");
    const persisted = new DatabaseSync(join(data, "solara.sqlite"), { readOnly: true });
    try {
      const row = persisted.prepare("SELECT payload FROM profile WHERE id = ?").get("default");
      assert.deepEqual(JSON.parse(row.payload).theme, applied, "the paired Mac's local theme survives in the workspace database");
    } finally {
      persisted.close();
    }
    assert.equal(readFileSync(syncPath, "utf8"), waitingText, "the pairing phase and profile link stay as seeded");
  } finally {
    if (previousSync === null) rmSync(syncPath, { force: true });
    else saveSync(previousSync);
  }
  assert.deepEqual(readFileSync(sidebar), original, "Arc sidebar file is unchanged");
}

let app;
const untilSnapshot = async (what, accept, ms = 5000) => {
  const deadline = Date.now() + ms;
  let last;
  while (Date.now() < deadline) {
    last = await app.snapshot().catch((e) => ({ error: e.message }));
    if (!last.error && accept(last)) return last;
    await sleep(100);
  }
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};
async function checkProfileDeletion(driver) {
  const settings = driver.write;
  const { id } = await settings("create", { name: "Settings deletion fixture" });
  assert.ok(id, "fixture profile created");
  const { windowOrder: [windowId] } = await driver.workspace();
  await driver.workspace("switchProfile", { windowId, profileId: id });
  await driver.navigate("profiles", id);
  const canceled = await settings("delete", { id, confirmed: false });
  assert.equal(canceled.direct, true);
  assert.equal(canceled.deleted, false);
  assert.equal(canceled.settingsProfile, id);
  assert.ok(canceled.windows.some((window) => window.profileId === id), "the canceled profile is still shown");
  const deleted = await settings("delete", { id, confirmed: true });
  assert.equal(deleted.deleted, true);
  assert.equal(deleted.settingsProfile, null);
  assert.ok(!deleted.profileOrder.includes(id) && deleted.profileOrder.includes("default"));
  assert.ok(deleted.windows.every((window) => window.profileId !== id), "no window shows the deleted profile");
  const last = await settings("delete", { id: "default", confirmed: true });
  assert.equal(last.deleted, false);
  assert.deepEqual(last.profileOrder, ["default"]);
}

try {
  app = flags.attach
    ? attach(data)
    : await launch(resolve(positionals[0]), {
        data, port: flags.port, onboarded: true,
        env: { SOLARA_IMPORT_SOURCE_DIR: importSources },
      });
  const driver = settingsProbe(app);
  await sleep(6000);
  await driver.workspace("siteFixtures");

  let from = "general";
  for (const [i, pane] of PANES.entries()) {
    const source = pane === from ? (pane === "general" ? "tabs" : "general") : from;
    await rep.check(`${pane}${i === 0 ? " (right after opening)" : ""}`, async () => {
      await driver.open(source);
      await sleep((i === 0 ? 0 : 500) + 300);
      const result = await driver.switchPane(pane);
      if (result.error) throw new Error(result.error);
      if (result.problemCount) throw new Error([`${result.problemCount} changes after the first frame (shown ${result.shownAfter} ms after the click)`, ...result.problems].join("\n"));
      const snapshot = await untilSnapshot(`native settings ${pane}`, (state) => state.windows.some((w) => w.kind === "settings" && w.settings?.layout?.pane === pane));
      const layout = snapshot.windows.find((w) => w.kind === "settings")?.settings.layout;
      if (layout.firstViewCount !== result.firstViewCount || layout.settledViewCount !== result.settledViewCount ||
        layout.firstSwitchCount !== result.firstSwitchCount || layout.settledSwitchCount !== result.settledSwitchCount) throw new Error(`native settings layout ${JSON.stringify(layout)}`);
      return `${result.firstViewCount} views, ${result.firstSwitchCount} switches, shown after ${result.shownAfter} ms, nothing changed`;
    });
    from = pane;
  }

  for (const [query, id, downs] of [["cookies", "privacy.blockCookieBanners", 0], ["dark", "appearance.theme", 0], ["licenses", "advanced.licenses", 0], ["password", "passwords.offerToSave", 1], ["peek", "tabs.peekModifier", 0], ["clean up", "tabs.cleanUp", 0]]) {
    await rep.check(`search "${query}"${downs ? ` ↓×${downs}` : ""} opens ${id}`, async () => {
      const out = await performSearch(driver, query, id, downs);
      const [, y, , h] = out.frame;
      if (out.nav !== id.split(".")[0]) throw new Error(`opened ${out.nav}`);
      const [top, bottom] = [out.viewport[1], out.viewport[1] + out.viewport[3]];
      if (!(y >= top && y + h <= bottom)) throw new Error(`row isn't in view: y ${y}, height ${h}, view ${top}–${bottom}`);
      const snapshot = await untilSnapshot(`native settings row ${id}`, (state) => state.windows.some((w) => w.kind === "settings" && w.settings?.search?.flash === id && w.settings.search.anchor));
      const search = snapshot.windows.find((w) => w.kind === "settings")?.settings.search;
      if (search.query !== query || search.pane !== out.nav || search.results.length !== out.results.length ||
        search.results.some((value, index) => value !== out.results[index]) || !near(search.anchor, out.frame) || !near(search.viewport, out.viewport))
        throw new Error(`native settings search ${JSON.stringify(search)} vs ${JSON.stringify(out)}`);
      await press("\u001b", 53);
      await waitFor(() => driver.ui("search"), state => state.query === "", 2000, "Escape didn't clear the field");
      await untilSnapshot("native settings search cleared", (state) => state.windows.some((w) => w.kind === "settings" && w.settings?.search?.query === ""));
      return `${out.results.length} results, row at y ${y}`;
    });
  }
  if (importSources && PANES.includes("profiles")) {
    await rep.check("Profiles theme picker saves an Arc theme on a paired Mac before Sync is ready", () => checkArcThemePicker(driver));
    await rep.check("Profile deletion requires confirmation and preserves the last profile", () => checkProfileDeletion(driver));
  }
} catch (error) {
  rep.record("setup", { error });
} finally {
  if (!flags.attach && !flags.keep) await app?.quit();
}
const passed = rep.summary();
if (!flags.attach && !flags.keep) rmSync(scratch, { recursive: true, force: true });
process.exit(passed ? 0 : 1);
