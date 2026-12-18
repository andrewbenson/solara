import assert from "node:assert/strict";
import { mkdirSync } from "node:fs";
import { join, resolve } from "node:path";
import { launch, session, sleep } from "../../../scripts/lib/instance.mjs";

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
    data: join(output, "data"), onboarded: true, probe: true, session: fixture,
    env: { SOLARA_REACT_NATIVE: "0" },
  });
  const write = (action, args = {}) => app.probe("settings.write", { action, arguments: args });
  const settings = (action, args = {}) => app.probe("settings.ui", { action, ...args });
  const browser = (state) => state.windows.find((window) => window.id === windowId);
  const isField = (responder) => /NSTextView|NSTextField|FieldEditor|TextField/.test(responder);
  await app.waitForSnapshot({ windowId }, (state) => browser(state)?.visible);
  await settings("open", { pane: "profiles", profileId: target });
  await until("Profiles settings", () => settings("search"), (state) => state.pane === "profiles");
  const before = await write("state");
  await app.probe("layout.fixture", { action: "profileForm", windowId, staleShare: true });
  const focusedForm = () => app.snapshot({ windowId });
  await until("Create Profile field focus", focusedForm, (state) => isField(browser(state)?.firstResponder));
  const removed = await write("delete", { id: target, confirmed: true });
  assert.equal(removed.deleted, true, JSON.stringify(removed));
  assert.ok(removed.profiles.every(({ id }) => id !== target));
  await settings("close");
  await until("Create Profile field remains focused after deleting the target", focusedForm,
    (state) => isField(browser(state)?.firstResponder));
  await app.probe("input.key", { windowId, key: "\r", keyCode: 36, modifiers: [], responder: true });
  const originalIds = new Set(before.profiles.map(({ id }) => id));
  const { profiles } = await until("Create Profile result", () => write("state"),
    ({ profiles }) => profiles.some(({ id, name }) => !originalIds.has(id) && name === "Shared After Delete"));
  const created = profiles.filter(({ id }) => !originalIds.has(id));
  assert.equal(created.length, 1);
  const group = (profile) => profile.dataId ?? profile.id;
  assert.equal(group(created[0]), group(profiles.find((profile) => profile.id === "default")),
    "creation should use the surviving Default data group");
  console.log("PASS deleting the selected sharing target while the form is open uses the surviving Default data group");
} finally {
  await app?.quit();
}
