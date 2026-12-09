import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { launch, session } from "../../../scripts/lib/instance.mjs";

const [appArg, outputArg, mode] = process.argv.slice(2);
assert.ok(appArg && outputArg && (mode === undefined || mode === "--distribution"), "usage: node native-layout-default-test.mjs <Debug app> <fresh output directory> [--distribution]");
const appPath = resolve(appArg);
const output = resolve(outputArg);
assert.equal(execFileSync("/usr/libexec/PlistBuddy", ["-c", "Print CFBundleIdentifier", join(appPath, "Contents/Info.plist")], { encoding: "utf8" }).trim(), "network.benson.solara.dev");
const distribution = mode === "--distribution";
const nativeLayout = process.env.SOLARA_NATIVE_WINDOW_LAYOUT !== "0";
for (const key of ["SOLARA_NATIVE_SHELL", "SOLARA_SHELL_PANES", "SOLARA_NATIVE_PAGES_POOL", "SOLARA_SHELL_MAIN_TOP", "SOLARA_NATIVE_TOP_STRIP", "SOLARA_TAB_POOL"]) {
  assert.equal(process.env[key], undefined, `layout acceptance requires no ${key} override`);
}
mkdirSync(output, { recursive: true });
let app;
try {
  app = await launch(appPath, {
    data: join(output, "data"), fresh: true, onboarded: true, probe: true, keepData: true,
    env: distribution ? { SOLARA_RELEASE_LAUNCH: "1" } : {},
    session: session({ windows: [{ id: "w1", activeTabIds: { default: "a" } }], tabs: [{ id: "a", url: "about:blank", title: "Default layout" }] }),
    ready: false,
  });
  await app.waitForSnapshot({ windowId: "w1", fields: ["windows.shell"] },
    ({ windows }) => Boolean(windows.find(({ id }) => id === "w1")?.shell?.contract));
  if (distribution) {
    const shell = await app.probe("window.fixture", { action: "layout", windowId: "w1" });
    assert.equal(shell.testFacilities, false, "distribution launch policy");
    assert.equal(shell.nativeLayout, nativeLayout);
  }
  const evidence = [];
  for (const layout of distribution ? [] : ["sidebar", "top"]) {
    await app.probe("window.fixture", { action: "settings", windowId: "w1", settings: { tabLayout: layout } });
    const native = await app.waitForSnapshot(
      { windowId: "w1", reactBlockerStep: 24, fields: ["windows.shell", "windows.reactBlockers"] },
      ({ windows }) => windows.some((window) => window.id === "w1" && window.shell?.contract &&
        Array.isArray(window.shell.contract.topStrip) === (layout === "top")), { timeout: 10000 },
    );
    const window = native.windows.find(({ id }) => id === "w1");
    const shell = await app.probe("window.fixture", { action: "layout", windowId: "w1" });
    const value = { shell, blockers: window.reactBlockers };
    evidence.push({ layout, ...value, native });
    assert.equal(value.shell.nativeLayout, nativeLayout);
    assert.equal(Array.isArray(window.shell.contract.topStrip), layout === "top", "requested native layout is applied");
    assert.equal(value.shell.layoutControllerSubscriptions, nativeLayout ? 1 : 0);
    if (nativeLayout) {
      assert.equal(value.shell.legacyLayoutReason, null);
      assert.ok(value.shell.layout?.current && value.shell.layout.maxError <= 0.5);
      assert.equal((await app.probe("storeUnavailable.state")).reactNativeStarted, false);
      assert.deepEqual(value.blockers, [], "no empty RN pointer blocker on the native path");
    } else {
      assert.match(value.shell.legacyLayoutReason, /disabled|unavailable/);
    }
    const contract = native.windows.find(window => window.id === "w1")?.shell?.contract;
    assert.ok(contract, "native ownership probe is required");
    assert.equal(contract.nativeLayout, nativeLayout);
    assert.equal(contract.ownerCount, 1);
    assert.equal(contract.hostCounts.WindowLayoutController, nativeLayout ? 1 : 0);
    assert.equal(contract.legacyLayoutStoreSubscriptions, nativeLayout ? 0 : 1);
    assert.equal(contract.childStoreSubscriptions, 0);
    assert.ok(contract.pageIdentities.some(page => page.tabId === "a"), "default page is owned by the native pool");
  }
  if (distribution) {
    console.log(`PASS distribution launch policy and windowNativeLayout=${nativeLayout}`);
  } else {
    writeFileSync(join(output, "evidence.json"), JSON.stringify(evidence, null, 2));
    console.log(nativeLayout ? "PASS selected native owner, pooled page, no RN layout/gesture hosts or empty pointer blockers" : "PASS legacy layout keeps the legacy window owner and pooled page");
  }
} finally {
  if (app) await app.quit();
}
