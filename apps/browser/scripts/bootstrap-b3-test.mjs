import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync } from "node:fs";
import { join, resolve } from "node:path";
import { assertNativeLaunch, launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const [appPath, outputPath, control] = process.argv.slice(2);
assert.ok(appPath && outputPath && (!control || control === "--closed-sidebar"),
  "usage: node bootstrap-b3-test.mjs <Debug app> <scratch directory> [--closed-sidebar]");
const output = resolve(outputPath);
mkdirSync(output, { recursive: true });
const scratch = mkdtempSync(join(output, "bootstrap-b3-"));
const rep = reporter(join(scratch, "driver.log"), { name: "bootstrap-b3-test" });
const windowId = "w-bootstrap-b3";
const defaultName = "Personal";
const workName = "B3 Work";
const renamed = "B3 Renamed";
let app;

async function until(what, read, matches = Boolean) {
  const deadline = Date.now() + 12000;
  let last;
  while (Date.now() < deadline) {
    last = await read();
    if (matches(last)) return last;
    await sleep(100);
  }
  assert.fail(`${what}: ${JSON.stringify(last)}`);
}

const nativeState = () => app.probe("workspace.commands", { action: "state" });
const snapshot = () => app.snapshot({ windowId });
const browser = (state) => state.windows.find(({ id }) => id === windowId);
const settings = (action, args = {}) => app.probe("settings.ui", { action, ...args });
const press = (id, key, keyCode, modifiers = []) => app.probe("input.key", {
  windowId: id, key, keyCode, modifiers, ...(modifiers.length ? { send: true } : { responder: true }),
});
const centre = ([x, y, width, height]) => ({ x: x + width / 2, y: y + height / 2 });
const click = (id, frame) => app.probe("input.click", { windowId: id, ...centre(frame), asKey: true });
const hasFrame = (frame) => Array.isArray(frame) && frame.length === 4 && frame.every(Number.isFinite) && frame[2] > 0 && frame[3] > 0;
const dotFrame = (column, dot) => [column.frame[0] + dot.rect[0], column.frame[1] + dot.rect[1], ...dot.rect.slice(2)];
const dotLabel = async (frame) => (await app.probe("sidebar.driver", {
  action: "accessibility", windowId, ...centre(frame),
})).label;
const menu = (command) => app.probe("workspace.commands", { action: "menu", windowId, command, argument: null });

try {
  app = await launch(resolve(appPath), {
    data: join(scratch, "data"),
    onboarded: true,
    probe: true,
    session: session({
      profiles: [{ id: "default", name: defaultName }],
      windows: [{ id: windowId, profileId: "default", sidebarOpen: !control, sidebarWidth: 260, activeTabIds: { default: "b3-tab" } }],
      tabs: [{ id: "b3-tab", windowId, profileId: "default", url: "solara://newtab", title: "New Tab" }],
      settings: { addressBar: "toolbar", tabLayout: "sidebar" },
    }),
  });
  await app.waitForSnapshot({ windowId }, (state) => browser(state)?.shell?.contract);
  assertNativeLaunch(await app.probe("storeUnavailable.state"));

  await rep.check("the native profile form, Settings and sidebar dots share the renamed profile", async () => {
    const initial = await nativeState();
    assert.equal(initial.windows[windowId].sidebarOpen, !control, "fixture sidebar state");
    await app.probe("layout.fixture", { action: "profileForm", windowId });
    const textField = (responder) => /NSTextView|NSTextField|FieldEditor|TextField/.test(String(responder));
    await until("Create Profile field focus", async () => browser(await snapshot())?.firstResponder, textField);
    await press(windowId, "\r", 36);
    const profileId = await until("native profile created", async () =>
      Object.entries((await nativeState()).profiles).find(([, profile]) => profile.name === workName)?.[0]);
    await settings("open", { pane: "profiles", profileId });
    const nameField = await until("rendered Settings profile name field", async () => {
      const { texts, frames } = await settings("capture");
      const row = texts?.find(([path, value]) => path.includes("TextField") && value === workName);
      return frames?.find(([path]) => path === row?.[0])?.[1];
    }, hasFrame);
    const hit = await app.probe("settings.fixtureClick", centre(nameField));
    assert.match(hit.firstResponderAfter ?? "", /NSTextView|NSTextField|FieldEditor|TextField/);
    await press("settings", "a", 0, ["command"]);
    await settings("type", { argument: renamed });
    await press("settings", "\r", 36);
    await until("native rename committed", async () => (await nativeState()).profiles[profileId]?.name === renamed);
    await settings("close");

    if (control) await app.probe("layout.fixture", { action: "toggleSidebar", windowId });
    const { work, personal, workFrame, labels } = await until("the two native profile dots are reachable", async () => {
      const window = browser(await snapshot());
      const column = window?.sidebarShell;
      const dots = column?.chrome?.dots?.filter((dot) => !dot.hidden && hasFrame(dot.rect)) ?? [];
      const work = dots.find(({ id }) => id === profileId);
      const personal = dots.find(({ id }) => id === "default");
      if (!work || !personal) return null;
      const frames = [dotFrame(column, personal), dotFrame(column, work)];
      if (!window.frame || frames.some((frame) => {
        const { x, y } = centre(frame);
        return x < 0 || y < 0 || x >= window.frame.width || y >= window.frame.height;
      })) return null;
      const labels = await Promise.all(frames.map(dotLabel));
      return labels.every((label) => label.startsWith("AXRadioButton|"))
        ? { work, personal, workFrame: frames[1], labels } : null;
    });
    assert.equal(work.selected, false);
    assert.equal(personal.selected, true);
    assert.match(labels[0], /^AXRadioButton\|Personal\|/);
    assert.match(labels[1], /^AXRadioButton\|B3 Renamed\|/);
    await click(windowId, workFrame);
    await until("the renamed profile is selected", async () => (await nativeState()).windows[windowId].profileId === profileId);
    await until("native dots reflect the selection", async () => {
      const dots = browser(await snapshot())?.sidebarShell?.chrome?.dots;
      return dots?.find(({ id }) => id === profileId)?.selected === true &&
        dots?.find(({ id }) => id === "default")?.selected === false;
    });
  });

  await rep.check("onboarding replays and advances through its native controls", async () => {
    await menu("showOnboarding");
    const read = async () => (await snapshot()).onboarding?.state;
    let state = await until("onboarding replay", read, (value) => value?.active);
    assert.equal(state.windowId, windowId);
    const visited = [];
    for (const step of ["intro", "source", "passwords", "layout", "tabs", "look", "searchPrivacy", "privacy", "pins", "home", "outro"]) {
      assert.equal(state.windowId, windowId);
      assert.equal(state.step, step);
      visited.push(step);
      const label = step === "outro" ? "Get Started" : "Skip";
      await sleep(step === "source" ? 700 : 350);
      const button = await until(`visible onboarding ${step} ${label}`, () => app.probe("onboarding.control", { label }),
        (value) => value.found && hasFrame(value.frame));
      await click(windowId, button.frame);
      state = await until(`onboarding advanced from ${step}`, read, (value) => !value?.active || value.step !== step);
    }
    assert.equal(Boolean(state?.active), false);
    rep.log(`Rendered onboarding steps: ${visited.join(", ")}`);
  });
} finally {
  await app?.quit();
}
process.exitCode = rep.summary() ? 0 : 1;
