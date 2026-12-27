import { closeDriver, workspace } from "../../../scripts/lib/workspace-probe.mjs";
import { acceptanceProbe } from "../../../scripts/lib/acceptance-probe.mjs";
import assert from "node:assert/strict";
import { execFile, execFileSync } from "node:child_process";
import { readFileSync, renameSync, writeFileSync, existsSync, mkdirSync, mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { dirname, isAbsolute, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { promisify } from "node:util";
import { frontApp, launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const appArg = args.find((arg) => !arg.startsWith("--"));
if (!appArg) {
  console.error("usage: node cli-commands-test.mjs <Solara.dev app> --scratch=/absolute/path [--python=/path/to/python] [--keep-data]\n\nExercises terminal inventories, filters, find/history, background open and permission refusals in a hidden Terminal fixture.");
  process.exit(2);
}
const root = resolve(dirname(fileURLToPath(import.meta.url)), "../../..");
const python = args.find((arg) => arg.startsWith("--python="))?.slice(9) || "python3";
const scratchRoot = args.find((arg) => arg.startsWith("--scratch="))?.slice(10);
assert.ok(scratchRoot && isAbsolute(scratchRoot), "--scratch must be an absolute path");
assert.equal(execFileSync("/usr/libexec/PlistBuddy", ["-c", "Print CFBundleIdentifier", join(resolve(appArg), "Contents/Info.plist")], { encoding: "utf8", timeout: 5000 }).trim(), "network.benson.solara.dev");
mkdirSync(scratchRoot, { recursive: true });
const scratch = mkdtempSync(join(scratchRoot, "c"));
const data = join(scratch, "data");
const keep = args.includes("--keep-data");
process.env.TMPDIR = scratch;
if (keep) process.env.AC_KEEP_DATA = "1";
const rep = reporter(join(scratch, "cli-commands-test.log"), { name: "cli-commands-test" });
const execute = promisify(execFile);
const deadline = Date.now() + 480_000;
let app;
const server = createServer((req, res) => {
  const path = new URL(req.url, "http://fixture.test").pathname;
  res.writeHead(200, { "content-type": "text/html; charset=utf-8", "cache-control": "no-store" });
  res.end(`<!doctype html><title>CLI fixture ${path.slice(1)}</title><link rel="icon" href="data:,"><h1>CLI fixture ${path.slice(1)}</h1>`);
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const url = (name) => `http://127.0.0.1:${server.address().port}/${name}`;
const workId = "p-work-1";
const fixture = session({
  profiles: ["Personal", { id: workId, name: "Work" }],
  windows: [{ id: "w1", activeTabIds: { default: "a" } }, { id: "w2", profileId: workId, activeTabIds: { [workId]: "work-tab" } }, { id: "w3", activeTabIds: { default: "z" } }],
  tabs: [
    { id: "a", url: url("alpha"), title: "CLI fixture alpha" },
    { id: "duplicate", url: url("alpha"), title: "CLI fixture duplicate" },
    { id: "pin", url: url("pinned"), pinned: true, pinnedUrl: url("pinned"), title: "CLI fixture pinned" },
    { id: "work-tab", windowId: "w2", profileId: workId, url: url("work"), title: "CLI fixture work" },
    { id: "z", windowId: "w3", url: url("third"), title: "CLI fixture third" },
  ],
});
const access = async (enabled, workLevel = "act") => {
  const key = join(data, "Control", "cli.key");
  const deadline = Date.now() + 12000;
  while (enabled && !existsSync(key) && app.alive && Date.now() < deadline) await sleep(100);
  assert.ok(existsSync(key));
  const file = join(data, "AgentGrants.json");
  const policy = JSON.parse(readFileSync(file, "utf8"));
  if (enabled) {
    policy.clients.terminal.cap = "act";
    for (const profile of Object.values(policy.profiles)) profile.level = "act";
    policy.profiles[workId].level = workLevel;
  } else delete policy.clients.terminal;
  writeFileSync(file + ".next", JSON.stringify(policy), { mode: 0o600, flag: "wx" });
  renameSync(file + ".next", file);
  while (!enabled && existsSync(key) && app.alive && Date.now() < deadline) await sleep(100);
  assert.equal(existsSync(key), enabled);
};
const invoke = async (words, { json = true, code = 0 } = {}) => {
  assert.ok(!app || app.alive, "Solara instance exited");
  const remaining = deadline - Date.now();
  assert.ok(remaining > 0, "CLI e2e exceeded its eight-minute deadline");
  let result;
  try {
    result = await execute(python, ["-B", "-m", "solara_cli", ...words, "--data-dir", data, ...(json ? ["--json"] : [])], {
      cwd: root,
      env: { ...process.env, PYTHONPATH: join(root, "apps/cli"), PYTHONDONTWRITEBYTECODE: "1", SOLARA_DATA_DIR: data, TMPDIR: scratch },
      timeout: Math.min(20_000, remaining),
      maxBuffer: 4 * 1024 * 1024,
    });
    result.code = 0;
  } catch (error) { result = error; }
  assert.equal(result.code, code, `${words.join(" ")}: ${result.stderr || result.message || result.stdout}`);
  if (code !== 0) {
    assert.equal(result.stdout, "", "refusal wrote a success result");
    assert.ok(result.stderr.trim(), "refusal must explain its reason");
    assert.doesNotMatch(result.stderr, /Traceback|KeyError|AttributeError/);
    return result.stderr;
  }
  assert.equal(result.stderr, "", words.join(" "));
  if (!json) return result.stdout;
  const resultObject = JSON.parse(result.stdout);
  const key = words[0] === "find" ? "matches" : words[0];
  return resultObject[key] ?? resultObject;
};
const poll = async (read, accepts, what, milliseconds = 10_000) => {
  const end = Math.min(deadline, Date.now() + milliseconds);
  let last;
  while (Date.now() < end) {
    assert.ok(app.alive, "Solara instance exited");
    last = await read();
    if (accepts(last)) return last;
    await sleep(150);
  }
  throw new Error(`${what} did not settle: ${JSON.stringify(last)}`);
};
const state = async () => {
  const s = await app.probe("settings.workspace", { action: "state" });
  return { windows: Object.values(s.windows).map(({ id, profileId, tabIds, activeTabIds }) => ({ id, profileId, tabIds, activeTabIds })), tabs: Object.values(s.tabs).map(({ id, windowId, profileId, url, muted, pinned, customTitle, unloaded }) => ({ id, windowId, profileId, url, muted, pinned, customTitle, unloaded })), groups: s.groups };
};
try {
  app = await launch(resolve(appArg), { data, session: fixture, onboarded: true, keepData: true, probe: true, env: { TMPDIR: scratch, SOLARA_TEST_AGENTS: "1" } });
  await access(true);
  rep.log(`instance pid ${app.pid}; data ${data}`);
  await rep.check("inventories return canonical sidebar IDs and filter profiles/windows", async () => {
    const profiles = await invoke(["profiles"]);
    assert.deepEqual(new Set(profiles.map((row) => row.id)), new Set(["default", workId]));
    const windows = await invoke(["windows", "--profile", "Work"]);
    assert.deepEqual(windows.map((row) => row.id), ["w2"]);
    const rows = await invoke(["tabs"]);
    for (const row of fixture.tabs) assert.ok(rows.some((actual) => actual.id === row.id));
    assert.ok(rows.every((row) => typeof row.id === "string"));
    const thirdWindow = await invoke(["tabs", "--window", "w3"]);
    assert.ok(thirdWindow.some((row) => row.id === "z"));
    assert.ok(thirdWindow.every((row) => row.windowId === "w3"));
    const workTabs = await invoke(["tabs", "--profile", workId]);
    assert.ok(workTabs.some((row) => row.id === "work-tab"));
    assert.ok(workTabs.every((row) => row.profileId === workId));
    const grouped = await invoke(["group", "create", "CLI group", "--tabs", "a", "duplicate"]);
    assert.deepEqual(new Set((await invoke(["tabs", "--group", grouped.id, "--window", "w1"])).map((row) => row.id)), new Set(["a", "duplicate"]));
    assert.deepEqual(await invoke(["tabs", "--group", "missing"]), []);
    const awake = await invoke(["tabs", "--awake"]);
    const asleep = await invoke(["tabs", "--asleep"]);
    assert.ok(awake.every(row => !row.asleep) && asleep.every(row => row.asleep));
    assert.deepEqual([...awake, ...asleep].map(row => row.id).sort(), rows.map(row => row.id).sort());
    const driver = acceptanceProbe(() => app);
    const browser = await poll(() => driver.browserOf("a"), Boolean, "alpha browser");
    const id = await driver.engine("chromeTabId", browser);
    assert.ok(Number.isInteger(id) && id >= 0);
    const sample = async () => JSON.parse(await driver.engine("engineCall", "ac_tabs_memory", "", JSON.stringify({ tabIds: [id] }))).tabs.find(row => row.tabId === id)?.bytes;
    await poll(async () => {
      const before = await sample();
      const memory = await invoke(["tabs", "--memory"]);
      const row = memory.find(item => item.id === "a" && item.url === url("alpha"));
      return before > 0 && row?.bytes === before && await sample() === before;
    }, Boolean, "CLI memory agrees with ac_tabs_memory", 30000);
    assert.match(await invoke(["tabs"], { json: false }), /a|alpha/);
  });
  await rep.check("find combines selected sources and history respects profiles", async () => {
    const tabs = await invoke(["find", "alpha", "--tabs"]);
    assert.ok(tabs.some((row) => row.id === "a"));
    assert.ok(tabs.every((row) => row.source === "tab"));
    const pins = await invoke(["find", "pinned", "--pins"]);
    assert.ok(pins.some((row) => row.url === url("pinned") && row.source === "pin"));
    const history = await poll(() => invoke(["history", "--days", "1", "--limit", "500"]), (rows) => rows.some((row) => row.profileId === "default" && row.url === url("alpha")) && rows.some((row) => row.profileId === workId && row.url === url("work")), "fixture history", 45_000);
    assert.ok(history.length <= 500);
    const scoped = await invoke(["history", "work", "--profile", "Work", "--limit", "500"]);
    assert.ok(scoped.length && scoped.every((row) => row.profileId === workId));
    const domains = await invoke(["history", "--domains", "--profile", workId]);
    assert.ok(domains.some((row) => row.domain === "127.0.0.1" && row.visits > 0));
    const found = await invoke(["find", "work", "--history", "--profile", "Work"]);
    assert.ok(found.length && found.every((row) => row.source === "history" && row.profileId === workId));
  });
  await rep.check("background open succeeds and unsupported destinations are refused", async () => {
    const selection = async () => {
      const s = await app.probe("settings.workspace", { action: "state" });
      return { focusedWindowId: s.focusedWindowId, windows: Object.values(s.windows).map(({ id, profileId, activeTabIds }) => ({ id, profileId, activeTabIds })) };
    };
    const selectedBefore = await selection();
    const opened = await invoke(["open", url("opened")]);
    assert.equal(typeof opened.id, "string");
    assert.equal(opened.success, true);
    await poll(() => invoke(["tabs"]), (rows) => rows.some((row) => row.id === opened.id && row.url === url("opened") && !row.active), "opened canonical tab");
    assert.deepEqual(await selection(), selectedBefore, "background open changed the selected tab or profile");
    assert.notEqual(frontApp()?.pid, app.pid, "hidden instance became frontmost");
    const before = await state();
    for (const flags of [["--profile", "missing"], ["--window", "missing"]]) {
      assert.match(await invoke(["open", url("forbidden"), ...flags], { code: 2 }), /unavailable/i);
      assert.deepEqual(await state(), before);
    }
  });
  await rep.check("canonical actions refuse unavailable tabs without changing state", async () => {
    for (const action of ["activate", "close", "reload", "duplicate", "mute", "sleep"]) {
      const before = await state();
      const error = await invoke(["tab", action, "missing"], { code: 2 });
      assert.match(error, /unavailable/i);
      assert.deepEqual(await state(), before, `${action} refusal mutated sidebar state`);
    }
  });
  await rep.check("bulk cleanup previews are inert and unsafe apply is refused", async () => {
    const before = await state();
    const preview = await invoke(["tab", "close-duplicates", "--window", "w3", "--dry-run"]);
    assert.equal(preview.dryRun, true);
    assert.deepEqual(await state(), before);
    assert.deepEqual(preview.ids, []);
    for (const action of ["close-duplicates", "sleep-idle"]) {
      const plan = await invoke(["tab", action]);
      assert.equal(plan.dryRun, true);
      assert.deepEqual(await invoke(["tab", action, "--dry-run"]), plan);
      assert.deepEqual(await state(), before);
      await invoke(["tab", action, "--window", "missing", "--apply"], { code: 2 });
      assert.deepEqual(await state(), before);
    }
  });
  await rep.check("view commands respect the caller, target and profile destination", async () => {
    const target = ["--window", "w3"];
    const { commands } = await invoke(["run", "--list", ...target]);
    const available = name => commands.find(row => row.name === name)?.available;
    for (const name of ["toggleSidebar", "toggleFullUrl", "setAppearance:dark", "setBookmarksBar:always", "setSidebarPosition:right",
      "nextProfile", "previousProfile", "switchProfile:" + workId, "taskManager", "keyboardShortcuts", "showHistory", "manageBookmarks", "downloads"]) {
      assert.equal(available(name), true, name);
    }
    for (const name of ["devTools", "toggleDevTools", "javaScriptConsole", "inspectElements", "findNext", "findPrevious"]) {
      assert.equal(available(name), false, name);
    }
    assert.match(await invoke(["run", "quit", ...target], { code: 2 }), /quit is excluded.*Quits/);
    assert.match(await invoke(["run", "setAppearance", ...target], { code: 2 }), /Needs a destination or value/);
    assert.match(await invoke(["run", "findNext", ...target], { code: 2 }), /existing find query/);
    assert.match(await invoke(["run", "toggleDevTools", ...target], { code: 2 }), /requires Developer access/);
    const before = await workspace(app);
    await invoke(["run", "toggleSidebar", ...target]);
    const after = await workspace(app);
    assert.equal(after.windows.w3.sidebarOpen, !before.windows.w3.sidebarOpen);
    assert.equal(after.windows.w1.sidebarOpen, before.windows.w1.sidebarOpen);
    await invoke(["run", "toggleSidebar", ...target]);
    await invoke(["run", "toggleFullUrl", ...target]);
    await invoke(["run", "toggleFullUrl", ...target]);
    await invoke(["run", "switchProfile:" + workId, ...target]);
    assert.equal((await workspace(app)).windows.w3.profileId, workId);
    await invoke(["run", "previousProfile", ...target]);
    assert.equal((await workspace(app)).windows.w3.profileId, "default");
    assert.notEqual(frontApp()?.pid, app.pid);
  });
  await rep.check("private profile/window/tab IDs stay absent from convenience listings", async () => {
    const privateState = await app.probe("driver.b", { action: "privateFixtureWindow", windowId: "w1", url: url("private") });
    assert.ok(privateState.tabId);
    const menu = await invoke(["run", "--list", "--window", "w1"]);
    assert.equal(menu.commands.find(row => row.name === "taskManager")?.available, false);
    assert.ok(!JSON.stringify(menu).includes(privateState.profileId));
    for (const args of [["run", "--list", "--window", privateState.windowId], ["run", "duplicateTab", "--window", privateState.windowId],
      ["wake", privateState.tabId], ["split", "a", privateState.tabId]]) {
      assert.match(await invoke(args, { code: 2 }), /unavailable/i);
    }
    assert.ok(!(await invoke(["profiles"])).some((row) => row.id === privateState.profileId));
    assert.ok(!(await invoke(["windows"])).some((row) => row.id === privateState.windowId));
    assert.ok(!(await invoke(["tabs"])).some((row) => row.id === privateState.tabId));
    const memory = await invoke(["tabs", "--memory"]);
    assert.ok(!memory.some(row => row.id === privateState.tabId || row.url === url("private")));
    assert.ok(!(await invoke(["find", "private", "--tabs"])).some((row) => row.url === url("private")));
  });
  await rep.check("memory follows profile renames and keeps discarded tabs", async () => {
    const driver = acceptanceProbe(() => app);
    await driver.command("updateProfile", "default", { name: "CLI renamed" });
    const read = async () => (await invoke(["tabs", "--memory"])).find(row => row.id === "a");
    await poll(read, row => row?.profile === "CLI renamed", "renamed memory profile");
    const foreground = await driver.command("newTab", "w1", { url: url("foreground") });
    await driver.activate(foreground);
    await poll(() => driver.mounted(foreground), Boolean, "foreground tab");
    assert.equal(await driver.page("a", "discard"), "discarded");
    await poll(read, row => row?.discarded === true && row.bytes === null, "sleeping memory row");
  });
  await rep.check("wake reloads the discarded page without selecting it", async () => {
    const before = (await state()).windows.find(w => w.id === "w1").activeTabIds;
    assert.equal((await invoke(["wake", "a"])).success, true);
    await poll(() => invoke(["tabs"]), rows => rows.some(t => t.id === "a" && !t.asleep), "awake page");
    assert.deepEqual((await state()).windows.find(w => w.id === "w1").activeTabIds, before);
  });
  await rep.check("menu actions use the requested window and only exact names", async () => {
    const target = ["--window", "w3"];
    const { commands } = await invoke(["run", "--list", ...target]);
    const duplicate = commands.find(item => item.name === "duplicateTab");
    assert.ok(duplicate?.available);
    assert.equal(typeof duplicate.shortcut, "string");
    assert.ok(!commands.some(item => ["openSettings", "clearBrowsingData", "autofill", "newIncognitoWindow", "updates", "restartToUpdate", "std:checkForUpdates:", "std:installPendingUpdate:"].includes(item.name)));
    assert.match(await invoke(["run", "duplicateTa", ...target], { code: 2 }), /Unknown.*duplicateTab/);
    const tabs = () => invoke(["tabs", ...target]);
    const count = (await tabs()).length;
    await invoke(["run", duplicate.title, ...target]);
    await poll(tabs, rows => rows.length === count + 1, "duplicate in w3");
    await invoke(["run", "duplicateTab", ...target]);
    await poll(tabs, rows => rows.length === count + 2, "second duplicate in w3");
  });
  await rep.check("split, separate, reopen and open Little Solara without app focus", async () => {
    const a = (await invoke(["open", url("split-a"), "--window", "w1"])).id;
    const b = (await invoke(["open", url("split-b"), "--window", "w1"])).id;
    await invoke(["split", a, b]);
    const splits = async () => Object.values((await workspace(app)).splits);
    await poll(splits, rows => rows.some(row => row.tabIds.includes(a) && row.tabIds.includes(b)), "split");
    await invoke(["split", "--separate", b]);
    await poll(splits, rows => !rows.some(row => row.tabIds.includes(a)), "separation");
    await invoke(["tab", "close", a]);
    await invoke(["tab", "close", b]);
    assert.equal((await invoke(["reopen", "2"])).count, 2);
    await poll(() => invoke(["tabs"]), rows => ["split-a", "split-b"].every(name => rows.some(t => t.url === url(name))), "restored tabs");
    const little = await invoke(["little", url("little"), "--profile", "default"]);
    await poll(() => closeDriver(app, "inventory"), value => value.windows.some(w => w.id === little.id && w.visible), "Little window");
    const s = await workspace(app);
    assert.equal(s.windows[little.id].kind, "small");
    assert.ok(Object.values(s.tabs).some(t => t.windowId === little.id && t.url === url("little")));
    assert.notEqual(frontApp()?.pid, app.pid);
  });
  await rep.check("blocked windows and closed tabs stay invisible", async () => {
    const visible = await invoke(["open", url("visible-closed"), "--window", "w1"]);
    const hidden = await invoke(["open", url("blocked-closed"), "--window", "w2"]);
    await invoke(["tab", "close", visible.id]);
    await invoke(["tab", "close", hidden.id]);
    await access(true, "off");
    await poll(() => invoke(["windows"]), rows => !rows.some(w => w.id === "w2"), "blocked window");
    for (const args of [["run", "--list", "--window", "w2"], ["run", "duplicateTab", "--window", "w2"],
      ["little", url("forbidden"), "--profile", workId], ["wake", "work-tab"], ["split", "a", "work-tab"]]) {
      assert.match(await invoke(args, { code: 2 }), /unavailable/i);
    }
    const menu = await invoke(["run", "--list", "--window", "w1"]);
    assert.ok(!JSON.stringify(menu).includes(workId));
    for (const name of ["nextProfile", "previousProfile", "switchProfile:" + workId]) {
      const refusal = await invoke(["run", name, "--window", "w1"], { code: 2 });
      assert.doesNotMatch(refusal, /p-work-1|Work|w2/);
      assert.match(refusal, /unavailable/i);
    }
    const receipt = await invoke(["reopen"]);
    assert.equal(receipt.count, 1);
    const s = await workspace(app);
    assert.ok(Object.values(s.tabs).some(t => t.url === url("visible-closed")));
    assert.ok(!Object.values(s.tabs).some(t => t.url === url("blocked-closed")));
    assert.ok(s.closedTabs.some(entry => entry.tab.url === url("blocked-closed")));
    await access(true);
  });
  await rep.check("Settings revocation prevents all convenience reads and actions", async () => {
    await access(false);
    for (const words of [["profiles"], ["windows"], ["tabs"], ["find", "alpha"], ["history"], ["open", url("forbidden")], ["tab", "close", "a"]]) {
      await invoke(words, { code: 2 });
    }
  });
} finally {
  try { await app?.quit(); }
  finally {
    server.closeAllConnections();
    await new Promise((done) => server.close(done));
  }
  if (!keep && !rep.failed.length) rmSync(data, { recursive: true, force: true });
  rep.say(`scratch: ${scratch}`);
}
process.exit(rep.summary() ? 0 : 1);
