import assert from "node:assert/strict";
import { existsSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const appArg = args.find((arg) => !arg.startsWith("--"));
if (!appArg) {
  console.error("usage: node onboarding-test.mjs <Debug Solara.app> [--port=<DevTools port>] [--keep-data] [--first-run]");
  process.exit(2);
}
const firstRun = args.includes("--first-run");
const extraEnv = Object.fromEntries(args.filter((arg) => arg.startsWith("--env=")).map((arg) => arg.slice(6).split("=")));
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-onboarding-"));
const data = join(scratch, "data");
const rep = reporter(join(scratch, "onboarding-test.log"), { name: "onboarding-test" });
const savedPath = join(data, "onboarding.json");
const saved = () => JSON.parse(readFileSync(savedPath, "utf8"));
const isField = (responder) => /NSTextView|NSTextField|FieldEditor|TextField/.test(responder);

let app;
try {
  app = await launch(resolve(appArg), {
    data, port: args.find((arg) => arg.startsWith("--port="))?.slice(7), probe: true,
    files: firstRun ? {} : { "onboarding.json": JSON.stringify({ version: 1, startedAt: 1, step: "intro" }) },
    env: { SOLARA_ONBOARDING: "1", ...extraEnv, SOLARA_REACT_NATIVE: "0" },
  });
  const wait = (accept) => app.waitForSnapshot({ textFields: true, shortcuts: true }, (snapshot) => snapshot.consistent && accept(snapshot));
  const intro = await wait(({ onboarding, newTabAvailable }) => newTabAvailable === true &&
    onboarding.state.active && onboarding.state.visible && onboarding.state.step === "intro" &&
    Boolean(onboarding.state.windowId));
  const windowId = intro.onboarding.state.windowId;
  const browser = (state, id = windowId) => state.windows.find((window) => window.id === id);
  const fixture = (action) => app.probe("onboarding.fixture", { action, windowId });

  if (firstRun) await rep.check("fresh launch starts on the native intro in its own window", async () => {
    assert.ok(browser(intro)?.visible);
    const deadline = Date.now() + 8000;
    while (!existsSync(savedPath) && Date.now() < deadline) await sleep(100);
    assert.ok(saved().startedAt > 1);
  });

  let barHeight;
  await rep.check("the home step has no text field behind its card", async () => {
    assert.equal((await fixture("home")).step, "home");
    const home = await wait((state) => state.onboarding.state.step === "home" &&
      state.onboarding.defaultBrowserRow.found === true && browser(state)?.newTab?.frame?.height > 0);
    const window = browser(home);
    assert.ok(!isField(window.firstResponder), `onboarding responder: ${window.firstResponder}`);
    assert.equal(window.textFieldCount, 0);
    assert.equal(window.shortcutFields.length, 0);
    barHeight = window.newTab.frame.height;
  });

  const settledRow = async () => {
    let last = null;
    const settled = await wait(({ onboarding }) => {
      const frame = JSON.stringify(onboarding.defaultBrowserRow.frame);
      const same = frame === last;
      last = frame;
      return same;
    });
    return settled.onboarding.defaultBrowserRow;
  };
  const row = await settledRow();
  const toggle = "a click on the first row's checkbox toggles it";
  assert.equal(row.found, true);
  if (row.enabled === false) {
    rep.record(toggle, { skip: "this build is the system's default browser, so the row is disabled" });
  } else await rep.check(toggle, async () => {
    assert.ok(["0", "1"].includes(row.value));
    const [x, y, width, height] = row.frame;
    const click = await app.probe("input.click", { windowId, x: x + width - 24, y: y + height / 2 });
    assert.equal(click.delivered, true);
    await wait(({ onboarding }) => onboarding.defaultBrowserRow.value === (row.value === "1" ? "0" : "1"));
  });

  await rep.check("another window keeps its New Tab field during onboarding", async () => {
    const { id } = await fixture("newWindow");
    assert.ok(id && id !== windowId);
    try {
      const state = await wait((state) => browser(state, id)?.newTab?.focused === true);
      assert.equal(state.windows.length, 2);
      assert.equal(state.onboarding.state.windowId, windowId);
      assert.ok(!isField(browser(state).firstResponder));
      assert.equal(browser(state).textFieldCount, 0);
      assert.equal(browser(state).shortcutFields.length, 0);
      const other = browser(state, id);
      assert.ok(isField(other.firstResponder));
      assert.equal(other.shortcutFields.length, 1);
      assert.match(other.shortcutFields[0].role, /^AXText(Field|Area)$/);
    } finally {
      await app.probe("sidebar.driver", { action: "closeWindow", windowId: id });
    }
  });

  await rep.check("after onboarding the New Tab field is back and focused, in a bar of the same height", async () => {
    await wait((state) => state.windows.length === 1 && browser(state)?.key === true);
    await fixture("finish");
    const dismissed = await wait((state) => state.onboarding.state.active === false && browser(state)?.newTab?.frame?.height > 0);
    const nextBarHeight = browser(dismissed).newTab.frame.height;
    assert.ok(barHeight > 0);
    assert.equal(nextBarHeight, barHeight);
    rep.say(`New Tab bar height after dismissal: ${barHeight} -> ${nextBarHeight} pt`);
    const focused = await wait((state) => browser(state)?.newTab?.focused === true);
    const window = browser(focused);
    assert.ok(isField(window.firstResponder));
    assert.equal(window.shortcutFields.length, 1);
    assert.match(window.shortcutFields[0].role, /^AXText(Field|Area)$/);
    return window.firstResponder;
  });

  await rep.check("native onboarding advances through every step and saves the outro", async () => {
    await app.probe("workspace.commands", { action: "menu", command: "showOnboarding", windowId, argument: null });
    const replay = await wait(({ onboarding }) => onboarding.state.active && onboarding.state.visible &&
      onboarding.state.windowId === windowId && onboarding.state.step === "intro");
    const pages = [];
    let state = replay.onboarding.state;
    for (let index = 0; index < 40 && state.active; index++) {
      pages.push(`${state.step}:${state.sub}`);
      state = await app.probe("onboarding.next");
      await sleep(300);
    }
    await wait(({ onboarding }) => onboarding.state.active === false);
    const deadline = Date.now() + 8000;
    let record;
    do {
      record = saved();
      if (record.completedAt && record.step === "outro") break;
      await sleep(200);
    } while (Date.now() < deadline);
    assert.deepEqual(pages.slice(0, 4), ["intro:0", "source:0", "passwords:0", "layout:0"]);
    assert.deepEqual(pages.slice(pages.indexOf("privacy:0") - 1, pages.indexOf("privacy:0") + 2), ["searchPrivacy:1", "privacy:0", "pins:0"]);
    assert.ok(pages.some((page) => page.startsWith("outro:")), pages.join(" "));
    assert.ok(record.completedAt);
    assert.equal(record.step, "outro");
    return pages;
  });
} finally {
  await app?.quit();
  if (!keep) rmSync(data, { recursive: true, force: true });
  else rep.say(`data: ${data}`);
}
process.exitCode = rep.summary() ? 0 : 1;
