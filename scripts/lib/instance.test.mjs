import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, readdirSync, rmSync, utimesSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { binaryPids, binaryOf, bundledJsRefusal, launchWithReactNative, commandIsBinary, crashReportsForInstance, isAlive, keepCrashReports, launch, realPath, reporter } from "./instance.mjs";

const lowerHome = (path) => path.replace(/^\/Users\/([^/]+)\/Developer\/Personal\//, "/Users/$1/Developer/personal/");

test("a binary matches its command line whatever the path's case", () => {
  const binary = "/Users/me/Developer/Personal/solara/apps/browser/build-x/Solara.app/Contents/MacOS/Solara";
  assert.ok(commandIsBinary(binary, binary.toLowerCase()));
  assert.ok(commandIsBinary(`${binary} --flag`, binary.replace("Personal", "personal")));
  assert.ok(!commandIsBinary(`${binary}Helper --type=renderer`, binary));
  assert.ok(!commandIsBinary("/Applications/Solara.app/Contents/MacOS/Solara", binary));
});

test("realPath gives the spelling on disk", { skip: process.platform !== "darwin" }, () => {
  const dir = mkdtempSync(join(tmpdir(), "instance-case-"));
  try {
    assert.equal(realPath(dir.toUpperCase().replace(/^\/PRIVATE/, "/private")), realPath(dir));
  } finally {
    rmSync(dir, { recursive: true });
  }
});

const app = process.env.INSTANCE_TEST_APP;
test("an instance launched by a differently cased path is recorded and quits", { skip: !app && "set INSTANCE_TEST_APP to a Debug Solara.app" }, async () => {
  const data = mkdtempSync(join(tmpdir(), "instance-case-data-"));
  const binary = realPath(binaryOf(app));
  const before = binaryPids(binary);
  let instance = null;
  try {
    instance = await launch(lowerHome(realPath(app)), { data, onboarded: true });
    assert.ok(instance.stillOwned(), "the launched app is the one recorded");
    assert.equal((await instance.quit()).how, "quit");
    assert.ok(!isAlive(instance.pid));
  } finally {
    if (instance?.stillOwned()) await instance.quit({ graceful: false });
    const left = [...binaryPids(binary)].filter((pid) => !before.has(pid));
    rmSync(data, { recursive: true, force: true });
    assert.deepEqual(left, [], "no instance left running");
  }
});

test("crash reports outlive the instance's data dir, and folders without one keep nothing", () => {
  const root = mkdtempSync(join(tmpdir(), "instance-crash-"));
  try {
    const data = join(root, "data");
    mkdirSync(join(data, "Crashpad", "pending"), { recursive: true });
    mkdirSync(join(data, "crashes"), { recursive: true });
    writeFileSync(join(data, "Crashpad", "settings.dat"), "");
    assert.equal(keepCrashReports(data, 7, root, 0), null);
    writeFileSync(join(data, "Crashpad", "pending", "a.dmp"), "dump");
    writeFileSync(join(data, "crashes", "crash-7.txt"), "signal 11 (segv)\n");
    const kept = keepCrashReports(data, 7, root, 0);
    assert.ok(kept?.startsWith(join(root, "solara-crash-7-")));
    rmSync(data, { recursive: true, force: true });
    assert.deepEqual(readdirSync(join(kept, "Crashpad", "pending")), ["a.dmp"]);
    assert.deepEqual(readdirSync(join(kept, "crashes")), ["crash-7.txt"]);
    assert.equal(keepCrashReports(join(root, "missing"), 8, root, 0), null);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("collection excludes prior launches and copies each unchanged report once", () => {
  const root = mkdtempSync(join(tmpdir(), "instance-crash-scope-"));
  try {
    const data = join(root, "data");
    mkdirSync(join(data, "crashes"), { recursive: true });
    mkdirSync(join(data, "Crashpad", "pending"), { recursive: true });
    const launchedAt = Date.now() - 10000;
    for (const [name, at] of [["crashes/crash-7.txt", launchedAt - 10000], ["crashes/crash-8.txt", launchedAt + 1000],
      ["crashes/crash-9.txt", launchedAt + 1000], ["Crashpad/pending/old.dmp", launchedAt - 10000], ["Crashpad/pending/new.dmp", launchedAt + 1000]]) {
      writeFileSync(join(data, name), "report");
      utimesSync(join(data, name), at / 1000, at / 1000);
    }
    assert.deepEqual(crashReportsForInstance(data, 8, launchedAt).sort(), ["Crashpad/pending/new.dmp", "crashes/crash-8.txt"]);
    const kept = keepCrashReports(data, 8, root, launchedAt);
    assert.deepEqual(readdirSync(join(kept, "crashes")), ["crash-8.txt"]);
    assert.deepEqual(readdirSync(join(kept, "Crashpad", "pending")), ["new.dmp"]);
    assert.equal(keepCrashReports(data, 8, root, launchedAt), null);
    const prior = keepCrashReports(data, 7, root, launchedAt - 20000);
    assert.deepEqual(readdirSync(join(prior, "crashes")), ["crash-7.txt"]);
    assert.deepEqual(readdirSync(join(prior, "Crashpad", "pending")), ["old.dmp"]);
    assert.deepEqual(crashReportsForInstance(data, 10, Date.now()), []);
  } finally {
    rmSync(root, { recursive: true, force: true });
  }
});

test("a run's scratch is disposable only once a check has run and every check passed", async () => {
  const dir = mkdtempSync(join(tmpdir(), "instance-report-"));
  try {
    const rep = reporter(join(dir, "run.log"));
    assert.equal(rep.disposable, false);
    await rep.check("passes", () => {});
    assert.equal(rep.disposable, true);
    await rep.check("fails", () => { throw new Error("no"); });
    assert.equal(rep.disposable, false);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("js: \"none\" refuses a build with no bundled JS before it takes the UI gate or launches", async () => {
  const dir = mkdtempSync(join(tmpdir(), "instance-bundle-"));
  try {
    const app = join(dir, "Solara.app");
    mkdirSync(join(app, "Contents/Resources"), { recursive: true });
    await assert.rejects(launchWithReactNative(app, { js: "none", data: join(dir, "data") }), /has no bundled JS/);
    assert.ok(!readdirSync(dir).includes("data"));
    assert.match(bundledJsRefusal(app, { js: "none", ready: false }), /no bundled JS/);
    assert.match(bundledJsRefusal(app, {}), /no bundled JS/);
    assert.match(bundledJsRefusal(app, { js: "live" }), /own bundled JS/);
    writeFileSync(join(app, "Contents/Resources/main.jsbundle"), "");
    assert.equal(bundledJsRefusal(app, { js: "none" }), null);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test("token-control discovery reads only a valid port from its scratch control file", async () => {
  const { controlPort } = await import("./instance.mjs");
  const data = mkdtempSync(join(tmpdir(), "instance-control-"));
  try {
    assert.equal(controlPort(data), null);
    mkdirSync(join(data, "Chromium"));
    const file = join(data, "Chromium", "SolaraControl.json");
    for (const value of ["{", "null", "{}", '{"port":0}', '{"port":"9222"}', '{"port":65536}']) {
      writeFileSync(file, value);
      assert.equal(controlPort(data), null);
    }
    writeFileSync(file, '{"port":9222,"token":"secret"}');
    assert.equal(controlPort(data), 9222);
  } finally {
    rmSync(data, { recursive: true, force: true });
  }
});
