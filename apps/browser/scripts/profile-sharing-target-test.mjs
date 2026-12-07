import assert from "node:assert/strict";
import { mkdirSync } from "node:fs";
import { join, resolve } from "node:path";
import { launchWithReactNative as launch, session, sleep } from "../../../scripts/lib/instance.mjs";

const [appPath, outputPath] = process.argv.slice(2);
assert.ok(appPath && outputPath, "usage: node profile-sharing-target-test.mjs <Debug app> <scratch directory>");
const output = resolve(outputPath);
mkdirSync(output, { recursive: true });
const windowId = "w-stale-profile";
const target = "p-retired";
const fixture = session({
  profiles: [{ id: "default", name: "Default" }, { id: target, name: "Retired" }],
  windows: [{ id: windowId, profileId: "default" }],
  tabs: [{ id: "home", windowId, url: "solara://newtab", title: "New Tab" }],
});
let app;

async function until(what, read, accepts = Boolean) {
  const end = Date.now() + 12000;
  let last;
  while (Date.now() < end) {
    last = await read();
    if (accepts(last)) return last;
    await sleep(100);
  }
  assert.fail(`${what}: ${JSON.stringify(last)}`);
}

try {
  app = await launch(resolve(appPath), {
    data: join(output, "data"), onboarded: true, session: fixture,
    env: { SOLARA_NATIVE_WINDOW_LAYOUT: "0" },
  });
  const call = (action, value) => app.eval(`return expo.modules.SolaraSettings.devSettingsWrites(${JSON.stringify(action)}, ${JSON.stringify(JSON.stringify(value))}).then(JSON.parse);`);
  const input = (action) => app.eval(`
    const core = expo.modules.SolaraCEF;
    return core.chromeWindows().then((windows) => core.devWindow(windows.find((window) => window.hasRoot).window, ${JSON.stringify(action)}));
  `);
  await app.ready({ test: `return !!ac?.store.getState().windows[${JSON.stringify(windowId)}];` });
  await app.eval('ac.openSettings("profiles", "p-retired"); return true;');
  await until("Profiles settings", () => app.eval('return expo.modules.SolaraSettings.devSettings("search", null).then(JSON.parse);'), (s) => s.pane === "profiles");
  await app.eval(`
    ac.actions.createProfile(${JSON.stringify(windowId)}, { name: "Shared After Delete", shareWith: ${JSON.stringify(target)} })
      .then((id) => { globalThis.staleShareResult = id; });
    return true;
  `);
  await until("Create Profile field focus", () => input("type:"), (responder) => /NSTextView|NSTextField|FieldEditor|TextField/.test(responder));
  const removed = await call("delete", { id: target, confirmed: true });
  assert.equal(removed.deleted, true, JSON.stringify(removed));
  assert.ok(removed.profiles.every(({ id }) => id !== target));
  await app.eval('return expo.modules.SolaraSettings.devSettings("close", null);');
  await input("keys:0:\r:36");
  const id = await until("Create Profile result", () => app.eval("return globalThis.staleShareResult ?? null;"), (value) => typeof value === "string");
  assert.ok(id, "Create Profile must succeed");
  const { profiles } = await call("state", {});
  const group = (profile) => profile.dataId ?? profile.id;
  assert.equal(group(profiles.find((p) => p.id === id)), group(profiles.find((p) => p.id === "default")), "creation should use the surviving Default data group");
  console.log("PASS deleting the selected sharing target while the form is open uses the surviving Default data group");
} finally {
  await app?.quit();
}
