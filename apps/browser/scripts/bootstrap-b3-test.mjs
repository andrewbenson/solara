import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync } from "node:fs";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const [appPath, outputPath, control] = process.argv.slice(2);
assert.ok(appPath && outputPath && (!control || control === "--closed-sidebar"),
  "usage: node bootstrap-b3-test.mjs <Debug app> <scratch directory> [--closed-sidebar]");
const output = resolve(outputPath);
mkdirSync(output, { recursive: true });
const scratch = mkdtempSync(join(output, "bootstrap-b3-"));
const rep = reporter(join(scratch, "driver.log"), { name: "bootstrap-b3-test" });
const windowId = "w-bootstrap-b3";
const windowArgument = JSON.stringify(windowId);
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

const preferences = () => app.eval(`return JSON.parse(expo.modules.SolaraWindowShell.layoutPreferences(${windowArgument}));`);
const input = (action) => app.eval(`
  const core = expo.modules.SolaraCEF;
  return core.chromeWindows().then((windows) => core.devWindow(windows.find((window) => window.hasRoot).window, ${JSON.stringify(action)}));
`);
const onboarding = (action, argument = null) => app.eval(`
  return expo.modules.SolaraSettings.devOnboarding(${JSON.stringify(action)}, ${JSON.stringify(argument)}).then(JSON.parse);
`);
const settings = (action) => app.eval(`return expo.modules.SolaraSettings.devSettings(${JSON.stringify(action)}, null).then(JSON.parse);`);
const click = (id, [x, y, width, height]) => app.eval(
  `return ac.shell.devClick(${JSON.stringify(id)}, ${JSON.stringify({ x: x + width / 2, y: y + height / 2, queued: true })});`,
);
const settingsKey = (key, keyCode, modifiers = []) => app.eval(
  `return ac.shell.devKeyEquivalent("settings", ${JSON.stringify({ key, keyCode, modifiers, send: true, asKey: true })});`,
);

const mounted = (component, label) => app.eval(`
  const label = ${JSON.stringify(label)};
  const root = acPerf.findFibers(${JSON.stringify(component)}).find((fiber) => fiber.child);
  if (!root) return null;
  function* descendants(node) {
    for (let child = node.child; child; child = child.sibling) {
      yield child;
      yield* descendants(child);
    }
  }
  const button = [...descendants(root)].find((fiber) =>
    fiber.memoizedProps?.accessibilityLabel === label && fiber.stateNode?.measureInWindow);
  if (!button) return null;
  const props = button.memoizedProps;
  const subtree = [...descendants(button)];
  const text = subtree.some((fiber) => fiber.memoizedProps?.children === label);
  const ink = subtree.find((fiber) => fiber.memoizedProps?.style?.borderRadius === 3)?.memoizedProps.style.opacity ?? null;
  return new Promise((done) => button.stateNode.measureInWindow((x, y, width, height) =>
    done({ frame: [x, y, width, height], role: props.accessibilityRole, label: props.accessibilityLabel,
      selected: props.accessibilityState?.selected ?? null, text, ink })));
`);
const hasFrame = (frame) => Array.isArray(frame) && frame.every(Number.isFinite) && frame[2] > 0 && frame[3] > 0;
const hasControl = (value) => value?.role === "button" && hasFrame(value.frame);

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
    env: { SOLARA_NATIVE_WINDOW_LAYOUT: "0", SOLARA_NATIVE_SHELL: "0", SOLARA_B3_MIRROR_TEST: "1" },
  });
  await app.ready({ test: `return !!globalThis.ac?.store.getState().windows[${windowArgument}];` });
  assert.equal(await app.eval(`return expo.modules.SolaraWindowShell.nativeLayout(${windowArgument});`), false);
  assert.equal(await app.eval("return ac.pauseProfileWindowMirror();"), true);

  await rep.check("the Swift form and Settings update the rendered profile label, dots and accessibility with a stale mirror", async () => {
    await app.eval(`
      ac.actions.createProfile(${windowArgument}, { name: ${JSON.stringify(workName)}, shareWith: "default" })
        .then((id) => { globalThis.b3CreatedProfile = id; });
      return true;
    `);
    const field = (responder) => /NSTextView|NSTextField|FieldEditor|TextField/.test(responder);
    await until("Create Profile field focus", () => input("type:"), field);
    const key = await input("keys:0:\r:36");
    const profileId = await until(`native create receipt after Return (${key})`, () => app.eval("return globalThis.b3CreatedProfile ?? null;"));
    await app.eval(`ac.openSettings("profiles", ${JSON.stringify(profileId)}); return true;`);
    const nameField = await until("rendered Settings profile name field", async () => {
      const { texts, frames } = await settings("capture");
      const row = texts?.find(([path, value]) => path.includes("TextField") && value === workName);
      return frames?.find(([path]) => path === row?.[0])?.[1];
    }, hasFrame);
    const settingsHit = await click("settings", nameField);
    assert.match(settingsHit.firstResponderAfter ?? "", /NSTextView|NSTextField|FieldEditor|TextField/,
      JSON.stringify({ frame: nameField, ...settingsHit }));
    await settingsKey("a", 0, ["command"]);
    assert.equal((await app.eval(`return ac.shell.devTypeKeys("settings", ${JSON.stringify(renamed)}, 15);`)).length, renamed.length);
    await settingsKey("\r", 36);
    await until("native rename committed", preferences, (value) => value?.profileChrome?.dots.some(({ name }) => name === renamed));
    await settings("close");

    assert.equal((await preferences()).sidebarOpen, !control, "fixture sidebar state");
    const dot = await until("visible, unselected renamed profile dot", () => mounted("ProfileDots", renamed),
      (value) => hasControl(value) && value.selected === false && value.ink === 0.2);
    const initial = await until("visible, selected Personal dot", () => mounted("ProfileDots", defaultName),
      (value) => hasControl(value) && value.selected === true && value.ink === 0.85);
    const axAt = ([x, y, width, height]) => input(`ax:${x + width / 2},${y + height / 2}`);
    assert.match(await axAt(initial.frame), /AXButton\|Personal\|/);
    assert.match(await axAt(dot.frame), /AXButton\|B3 Renamed\|/);
    const hit = await click(windowId, dot.frame);
    assert.ok(hit.hit && hit.hit !== "nil", JSON.stringify(hit));
    const current = await until("visible active profile label", () => mounted("ProfileIndicator", renamed),
      (value) => hasControl(value) && value.text);
    assert.match(await axAt(current.frame), /AXButton\|B3 Renamed\|/);
    await until("visible, selected renamed profile dot", () => mounted("ProfileDots", renamed),
      (value) => hasControl(value) && value.selected === true && value.ink === 0.85);
    await until("visible, unselected Personal dot", () => mounted("ProfileDots", defaultName),
      (value) => hasControl(value) && value.selected === false && value.ink === 0.2);
    rep.log(`Rendered ${renamed} label and selected dot after clicking its accessible button`);
    assert.deepEqual(await app.eval(`return { profile: ac.store.getState().windows[${windowArgument}].profileId,
      hasNewProfile: !!ac.store.getState().profiles[${JSON.stringify(profileId)}] };`), { profile: "default", hasNewProfile: false });
  });

  await rep.check("onboarding replays and advances through its rendered controls with the same stale mirror", async () => {
    await app.eval(`return expo.modules.SolaraApp.devWorkspaceMenuCommand(${windowArgument}, "showOnboarding", null);`);
    let state = await until("onboarding replay", () => onboarding("state"), (value) => value.active);
    assert.equal(state.windowId, windowId);
    assert.equal(state.step, "intro");
    const visited = [];
    for (const step of ["intro", "source", "layout", "tabs", "look", "searchPrivacy", "pins", "home", "outro"]) {
      assert.equal(state.windowId, windowId);
      assert.equal(state.step, step);
      visited.push(step);
      const label = step === "outro" ? "Get Started" : "Skip";
      await sleep(step === "source" ? 700 : 350);
      const button = await until(`visible onboarding ${step} ${label}`, () => onboarding("control", label),
        (value) => value.found && hasFrame(value.frame));
      const hit = await click(windowId, button.frame);
      state = await until(`onboarding advanced from ${step} after clicking ${label} (${JSON.stringify(hit)})`, () => onboarding("state"),
        (value) => !value.active || value.step !== step);
    }
    assert.equal(state.active, false);
    rep.log(`Rendered onboarding steps: ${visited.join(", ")}`);
  });
} finally {
  await app?.quit();
}
process.exitCode = rep.summary() ? 0 : 1;
