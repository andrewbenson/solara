import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, copyFileSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { pageProbe } from "../../../scripts/lib/page-probe.mjs";

const HELP = "node apps/browser/scripts/newtab-notices-test.mjs <Debug Solara.app> <scratch>";
const args = process.argv.slice(2);
if (args.includes("--help") || args.includes("-h")) { console.log(HELP); process.exit(0); }
assert.equal(args.length, 2, HELP);
const [appPath, scratch] = args.slice(0, 2).map(value => resolve(value));
assert.ok(!appPath.startsWith("/Applications/") && !appPath.includes("/build-vista/"), "use an isolated Debug app");
const bundleId = execFileSync("/usr/libexec/PlistBuddy", ["-c", "Print CFBundleIdentifier", join(appPath, "Contents/Info.plist")], { encoding: "utf8" }).trim();
assert.ok(bundleId.endsWith(".dev"), "use the isolated dev identity");
process.env.AC_UITEST_WAIT ??= "480";
process.env.AC_KEEP_DATA = "1";
mkdirSync(scratch, { recursive: true });
process.env.TMPDIR = join(scratch, "tmp");
mkdirSync(process.env.TMPDIR, { recursive: true });
const captures = join(scratch, "captures");
mkdirSync(captures, { recursive: true });
const rep = reporter(join(scratch, "newtab-notices-test.log"), { name: "newtab-notices-test" });
let app;
let launching;
let cleaning;
let stopping = false;
let failed = false;
const cleanup = () => cleaning ??= (async () => {
  const deadline = setTimeout(() => process.exit(1), 30_000);
  try { await (app ?? await launching?.catch(() => null))?.quit({ graceful: false }); }
  finally { clearTimeout(deadline); }
})();
const stop = async (code, reason) => {
  stopping = true;
  console.error(reason);
  await cleanup();
  process.exit(code);
};
for (const [signal, code] of [["SIGINT", 130], ["SIGTERM", 143], ["SIGHUP", 129]]) process.once(signal, () => void stop(code, signal));
const deadline = setTimeout(() => void stop(1, "newtab-notices-test exceeded 570 seconds"), 570_000);
const driver = () => {
  assert.ok(!stopping, "test is stopping");
  return pageProbe(app);
};
const until = async (name, sample, accept, ms = 5000) => {
  const end = Date.now() + ms;
  let last;
  do {
    if (!app.stillOwned()) throw new Error(`instance exited waiting for ${name}`);
    last = await sample();
    if (accept(last)) return last;
    await sleep(60);
  } while (Date.now() < end);
  const diagnostics = name === "postcard dismissed" ? await noticeDiagnostics() : null;
  throw new Error(`${name}: ${JSON.stringify(last)}${diagnostics ? " diagnostics=" + JSON.stringify(diagnostics) : ""}`);
};
const banner = (mode = "state", argument = null, windowId = "w1") =>
  driver().run("notice", { windowId, kind: "checkInBanner", mode, argument });
const postcard = (kind = "releaseNotesPostcard", mode = "state", argument = null, windowId = "w1") =>
  driver().run("notice", { windowId, kind, mode, argument });
const postcardDismissReady = () => until("postcard dismiss control ready", () => postcard("releaseNotesPostcard", "find", "Dismiss release notes"), value => value.found && value.enabled);
const focusPostcardDismiss = async () => {
  assert.equal((await postcard("releaseNotesPostcard", "focus", "What's new in Solara")).accepted, true);
  await postcardDismissReady();
  assert.equal((await postcard("releaseNotesPostcard", "focus", "Dismiss release notes")).accepted, true);
};
const hero = (windowId = "w1") => driver().run("hero", { windowId });
const key = (windowId, key, keyCode, modifiers = []) =>
  app.probe("input.key", { windowId, key, keyCode, modifiers, send: true });
const focusEditor = async (windowId) => {
  const { windows } = await app.snapshot({ windowId, fields: ["windows.id", "windows.newTab"] });
  const frame = windows.find(({ id }) => id === windowId)?.newTab?.frame;
  assert.ok(frame?.width > 0, "the New Tab editor is visible");
  await app.probe("input.key", { windowId, key: "l", keyCode: 37, modifiers: ["command"] });
};
const prepareEditor = async (windowId = "w1", text = "notice selection fixture") => {
  await until("New Tab editor mounted", () => hero(windowId), value => value?.mounted && value.fieldAttached);
  await focusEditor(windowId);
  await until("New Tab editor focused", () => hero(windowId), value => value?.focused);
  await key(windowId, "a", 0, ["command"]);
  for (const char of text) {
    await app.probe("input.key", { windowId, key: char, keyCode: 0, modifiers: [], responder: true });
  }
  await key(windowId, "a", 0, ["command"]);
  await key(windowId, "\uf702", 123, []);
  for (let i = 0; i < 3; i++) await key(windowId, "\uf703", 124, []);
  for (let i = 0; i < 6; i++) await key(windowId, "\uf703", 124, ["shift"]);
  return until("hero edit selected", () => hero(windowId), value => value?.focused && value.fieldValue === text &&
    value.fieldSelection?.start === 3 && value.fieldSelection?.end === 9);
};
const nativeNotices = (mode, argument = null) => driver().run("noticeState", { mode, argument: argument && JSON.stringify(argument) });
const fixture = () => nativeNotices("fixture");
const noticeState = () => nativeNotices("state");
const openNotes = (windowId) => nativeNotices("open", { windowId, version: "1.0" });
const closeNotes = () => nativeNotices("close");
const queueNotes = () => nativeNotices("queue", { version: "1.0" });
const noticeDiagnostics = async () => ({ native: await postcard(), notices: await noticeState() });
const capture = async (appearance, phase) => {
  const name = `${appearance}-${phase}`;
  const pageOpen = phase === "page";
  const hovered = phase === "hover";
  const dark = appearance === "dark";
  const kind = pageOpen ? "releaseNotesPage" : "releaseNotesPostcard";
  await until(name + " settled", () => postcard(kind), view =>
    view.active && view.dark === dark && !view.leaving && view.hovered === hovered &&
    view.trace.at(-1)?.elapsed > 2 && view.motion.opacity === 1 && view.motion.drop === 0 &&
    view.motion.tooltip === Number(hovered) && Math.abs(view.motion.progress - 1) < 1e-10);
  await until(name + " banner", () => banner(), view =>
    view.active && view.visible && view.dark === dark && view.hovered === (phase !== "rest") &&
    !view.leaving && view.opacity === 1 && view.scale === (phase === "rest" ? 1 : 1.02));
  if (pageOpen) {
    const settled = await postcard(kind, "motion", "4");
    assert.equal(settled.motion.progress, 1);
  }
  const { artifact } = await app.probe("view.capture", { windowId: "w1" });
  copyFileSync(join(app.data, artifact), join(captures, name + ".png"));
  const snapshot = await app.snapshot({ windowId: "w1", fields: [
    "root.consistent", "windows.id", "windows.frame", "windows.newTab", "windows.overlays",
    "tabs.id", "tabs.title", "tabs.url",
  ] });
  const state = { snapshot, glass: (await hero()).glass, banner: await banner(), postcard: await postcard(), page: await postcard("releaseNotesPage") };
  writeFileSync(join(captures, name + ".json"), JSON.stringify(state, null, 2));
  assert.equal(snapshot.consistent, true);
  assert.equal(state.glass.radius, 20);
  assert.equal(state.page.active, pageOpen);
  assert.equal(state.postcard.active, !pageOpen);
  const notice = pageOpen ? state.page : state.postcard;
  assert.equal(notice.version, "1.0");
  assert.equal(notice.dark, dark);
  assert.equal(notice.hovered, hovered);
  assert.deepEqual(notice.card.slice(2), [320, 200]);
  if (name === "dark-rest" || name === "dark-page") {
    const directory = join(app.data, name + "-metal");
    mkdirSync(directory);
    const shaders = await driver().run("captureShaders", { directory });
    writeFileSync(join(captures, name + "-metal.json"), JSON.stringify(shaders, null, 2));
  }
};
const check = async (name, fn) => { if (!await rep.check(name, fn)) throw new Error(`stopping after ${name}`); };
try {
  launching = launch(appPath, { data: join(scratch, "data"), ready: false, fresh: true, onboarded: true, probe: true, keepData: true, startTimeout: 25_000, files: { "bench-offline": "" }, session: session({
    profiles: ["Personal", "Work"],
    windows: [{ id: "w1", profileId: "default", frame: [80, 80, 1100, 800], activeTabIds: { default: "a" } }, { id: "w2", profileId: "work", frame: [100, 100, 1100, 800], activeTabIds: { work: "b" } }],
    tabs: [{ id: "a", windowId: "w1", url: "", title: "" }, { id: "b", windowId: "w2", url: "", title: "" }],
    settings: { appearance: "dark", newTabOpens: "page", addressBar: "toolbar", searchSuggestions: false, warnBeforeClosingWindow: false, warnBeforeClosingLastTab: false },
  }), env: { SOLARA_NATIVE_SHELL: "1", SOLARA_NATIVE_NEWTAB: "1" } });
  app = await launching;
  await driver().waitForWindows("w1", "w2");
  for (const id of ["w1", "w2"]) {
    await until(id + " restored New Tab", () => driver().personalize(id), view => view.active);
  }
  await fixture();
  await until("native notices mounted", async () => [await banner(), await postcard()], value => value.every(item => item.active));
  await check("capture settled check-in, 1.0 postcard and release page in both appearances", async () => {
    for (const appearance of ["dark", "light"]) {
      await driver().setting("appearance", appearance);
      await capture(appearance, "rest");
      await banner("hover", "true");
      await postcard("releaseNotesPostcard", "hover", "true");
      await capture(appearance, "hover");
      assert.equal((await postcard("releaseNotesPostcard", "key", "What's new in Solara|Space")).accepted, true);
      await until("notes page opened", noticeState, value => value.page?.windowId === "w1" && !value.pending);
      await capture(appearance, "page");
      assert.equal((await postcard("releaseNotesPage", "press", "Close release notes")).accepted, true);
      await until("page closed", () => noticeState().then(state => state.page), value => value === null);
      await queueNotes();
      await banner("hover", "false");
      await sleep(1000);
    }
    return { captures };
  });
  await check("keyboard opening and closing release notes preserves the New Tab edit", async () => {
    await fixture();
    await until("postcard ready", () => postcard(), value => value.active);
    const before = await prepareEditor();
    assert.equal((await postcard("releaseNotesPostcard", "focus", "What's new in Solara")).accepted, true);
    await postcard("releaseNotesPostcard", "key", "What's new in Solara|Space");
    await until("notes page ready", () => postcard("releaseNotesPage"), value => value.active);
    assert.equal((await postcard("releaseNotesPage", "focus", "Close release notes")).accepted, true);
    await postcard("releaseNotesPage", "key", "Close release notes|Return");
    await until("notes page closed", () => noticeState().then(state => state.page), value => value === null);
    const restored = await until("hero focus restored after page", () => hero(), value => value?.focused);
    assert.equal(restored.fieldValue, before.fieldValue);
    assert.deepEqual(restored.fieldSelection, before.fieldSelection);
    await fixture();
    return true;
  });
  await check("keyboard notice dismissal restores the New Tab edit and selection", async () => {
    for (const kind of ["releaseNotesPostcard", "checkInBanner"]) {
      await fixture();
      await until("notice ready", () => kind === "checkInBanner" ? banner() : postcard(), value => value.active && value.visible !== false);
      const before = await prepareEditor();
      if (kind === "checkInBanner") {
        assert.equal((await banner("focus", "Dismiss")).accepted, true);
        assert.equal((await banner("key", "Dismiss|Return")).accepted, true);
        await until("banner dismissed", () => noticeState().then(state => state.doneAt), value => typeof value === "number");
      } else {
        await focusPostcardDismiss();
        assert.equal((await postcard(kind, "key", "Dismiss release notes|Space")).accepted, true);
        await until("postcard dismissed", () => noticeState().then(state => state.pending), value => value === null);
      }
      const restored = await until("hero focus restored", () => hero(), value => value?.focused);
      assert.equal(restored.fieldValue, before.fieldValue);
      assert.deepEqual(restored.fieldSelection, before.fieldSelection);
    }
    await fixture();
    return true;
  });
  await check("a dismissing notice preserves focus moved to a different field", async () => {
    for (const kind of ["releaseNotesPostcard", "checkInBanner"]) {
      await fixture();
      await until("notice ready", () => kind === "checkInBanner" ? banner() : postcard(), value => value.active && value.visible !== false);
      await prepareEditor();
      if (kind === "checkInBanner") {
        assert.equal((await banner("focus", "Dismiss")).accepted, true);
      } else {
        await focusPostcardDismiss();
      }
      const dismissed = kind === "checkInBanner"
        ? await banner("key", "Dismiss|Return")
        : await postcard(kind, "key", "Dismiss release notes|Space");
      assert.equal(dismissed.accepted, true);
      await focusEditor("w2");
      const other = await prepareEditor("w2", "other window selected");
      await sleep(500);
      const retained = await hero("w2");
      assert.equal((await hero()).focused, false, kind + " restored focus in the window that lost it");
      assert.equal(retained.focused, true);
      assert.equal(retained.fieldValue, other.fieldValue);
      assert.deepEqual(retained.fieldSelection, other.fieldSelection);
    }
    await fixture();
    return true;
  });
  await check("delayed dismissals cannot cross a profile replacement or close another window's new page", async () => {
    await fixture();
    await banner("hover", "true");
    assert.equal((await banner("press", "Dismiss")).accepted, true);
    await driver().run("switchProfile", { windowId: "w1", profileId: "work" });
    await sleep(500);
    assert.equal(await noticeState().then(state => state.doneAt), null);
    await until("work notices mounted", async () => [await banner(), await postcard()], value => value.every(item => item.active && item.profileId === "work"));
    await postcard("releaseNotesPostcard", "hover", "true");
    await postcardDismissReady();
    assert.equal((await postcard("releaseNotesPostcard", "press", "Dismiss release notes")).accepted, true);
    await driver().run("switchProfile", { windowId: "w1", profileId: "default" });
    await sleep(500);
    assert.equal(await noticeState().then(state => state.pending?.version), "1.0");
    await until("default postcard mounted", () => postcard(), value => value.active && value.profileId === "default");
    assert.equal((await postcard("releaseNotesPostcard", "press", "What's new in Solara")).accepted, true);
    await until("first page mounted", () => postcard("releaseNotesPage"), value => value.active);
    assert.equal((await postcard("releaseNotesPage", "press", "Close release notes")).accepted, true);
    await openNotes("w2");
    await sleep(600);
    assert.equal(await noticeState().then(state => state.page?.windowId), "w2");
    assert.equal((await postcard("releaseNotesPage", "press", "Close release notes", "w2")).accepted, true);
    await until("replacement page closed", () => noticeState().then(state => state.page), value => value === null);
    await fixture();
    await until("fixture restored", () => postcard(), value => value.active);
    return true;
  });
  await check("VoiceOver dismissal retires postcard once and the check-in only after its exit", async () => {
    await postcard("releaseNotesPostcard", "hover", "true");
    await postcardDismissReady();
    assert.equal((await postcard("releaseNotesPostcard", "press", "Dismiss release notes")).accepted, true);
    await until("postcard retired", () => noticeState().then(state => state.pending), value => value === null);
    await banner("hover", "true");
    assert.equal((await banner("key", "Dismiss|Return")).accepted, true);
    await until("check-in done", () => noticeState().then(state => state.doneAt), value => typeof value === "number");
    await until("banner removed", () => banner(), value => !value.active || value.visible === false);
    const other = await banner("state", null, "w2");
    assert.ok(!other.active || other.visible === false);
    assert.equal(await noticeState().then(state => state.page), null);
    return true;
  });
  await check("navigation removes hosts and remount respects dismissed state", async () => {
    await driver().navigate("a", "about:blank");
    await until("hosts gone", async () => [await banner(), await postcard()], value => value.every(item => !item.active));
    await driver().openNewTab("w1");
    await sleep(500);
    assert.equal((await banner()).active, false, "no check-in host on a fresh tab with no notices due");
    assert.equal((await postcard()).active, false);
    await fixture();
    await until("notices remounted", async () => [await banner(), await postcard()], value => value.every(item => item.active));
    return true;
  });
  await check("page is confined to the opening window and profile switches fence native state", async () => {
    assert.equal((await postcard("releaseNotesPostcard", "press", "What's new in Solara")).accepted, true);
    await until("page mounted", () => postcard("releaseNotesPage"), value => value.active);
    assert.equal((await postcard("releaseNotesPage", "state", null, "w2")).active, false);
    await driver().run("switchProfile", { windowId: "w1", profileId: "work" });
    await sleep(500);
    const state = await postcard("releaseNotesPage");
    assert.ok(!state.active || state.profileId === "work");
    await closeNotes();
    return state;
  });
} catch (error) { failed = true; rep.record("notices test aborted", { error }); }
finally {
  try { await cleanup(); } catch (error) { failed = true; rep.record("cleanup", { error }); }
  clearTimeout(deadline);
}
rep.summary();
console.log(`evidence: ${scratch}`);
process.exitCode = failed ? 1 : 0;
