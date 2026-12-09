#!/usr/bin/env node
import assert from "node:assert/strict";
import { copyFileSync, mkdirSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const HELP = "node apps/browser/scripts/group-panel-test.mjs <Debug Solara.app> <scratch dir>";
const args = process.argv.slice(2);
if (args.includes("--help")) { console.log(HELP); process.exit(0); }
const positional = args.filter(arg => !arg.startsWith("--"));
assert.equal(positional.length, 2, HELP);
assert.ok(args.every((arg) => !arg.startsWith("--") || arg === "--shell=1"), HELP);
const appPath = resolve(positional[0]);
assert.ok(!appPath.startsWith("/Applications/") && !appPath.includes("/build-vista/"), "use an isolated Debug app");
const scratch = resolve(positional[1]);
mkdirSync(scratch, { recursive: true });
const rep = reporter(join(scratch, "group-panel-test.log"), { name: "group-panel-test" });
process.env.AC_UITEST_WAIT ??= "120";
let app;
let launching;
let cleanup;
const clean = () => cleanup ??= (async () => { const owned = app ?? await launching?.catch(() => null); if (owned) await owned.quit(); })();
const stop = async code => { try { await Promise.race([clean(), sleep(20_000)]); } finally { process.exit(code); } };
for (const [signal, code] of [["SIGINT", 130], ["SIGTERM", 143], ["SIGHUP", 129]]) process.once(signal, () => void stop(code));
const deadline = setTimeout(() => { console.error("group-panel-test exceeded 540 seconds"); void stop(1); }, 540_000);
const windowId = "w1";
const probe = (action, args = {}) => app.probe("sidebar.driver", { action, windowId, ...args });
const press = (key, keyCode) => app.probe("input.key", { windowId, key, keyCode, modifiers: [], responder: true });
const pointer = (x, y) => probe("pointer", { x, y });
const until = async (name, sample, accept, ms = 8000) => {
  const end = Date.now() + ms;
  let last;
  do {
    assert.ok(app.stillOwned(), `instance exited waiting for ${name}`);
    last = await sample();
    if (accept(last)) return last;
    await sleep(60);
  } while (Date.now() < end);
  throw new Error(`${name}: ${JSON.stringify(last)}`);
};
const browser = ({ windows }) => windows.find(({ id }) => id === windowId);
const view = () => app.snapshot({ windowId, fields: ["windows.hoverCard", "windows.selectedTabId"] });
const state = async () => browser(await view())?.hoverCard;
const selected = async () => browser(await view())?.selectedTabId;
const capture = async (name) => {
  const { artifact } = await app.probe("view.capture", { windowId });
  copyFileSync(join(app.data, artifact), join(scratch, `${name}.png`));
  writeFileSync(join(scratch, `${name}.json`), JSON.stringify(await state(), null, 2));
};
const check = async (name, body) => { assert.ok(await rep.check(name, body), name); };
try {
  launching = launch(appPath, { data: join(scratch, "data"), startTimeout: 20_000, fresh: true, onboarded: true, probe: true,
    ready: false, files: { "bench-offline": "" },
    session: session({ profiles: ["Personal"], windows: [{ id: "w1", profileId: "default", frame: [80, 80, 1100, 800], tabIds: ["a", "b", "c"], activeTabIds: { default: "a" } }],
      tabs: [{ id: "a", url: "about:blank", title: "Alpha", lastActiveAt: 1730000000000 }, { id: "b", url: "about:blank", title: "Bravo", lastActiveAt: 1729999940000 }, { id: "c", url: "about:blank", title: "Charlie", lastActiveAt: 1729999880000 }],
      settings: { appearance: "dark", searchSuggestions: false, warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false } }) });
  app = await launching;
  await app.waitForSnapshot({ windowId }, (value) => browser(value)?.tabIds?.length === 3);
  const show = async (name) => {
    const { id: groupId } = await probe("group", { name });
    await probe("card", { groupId });
    return until("native group", state, (value) => value?.phase === "shown" && value.kind === "group");
  };
  await check("the native sidebar draws a group card", async () => {
    const current = await show("Group");
    assert.deepEqual([...current.rows].sort(), ["a", "b", "c"]);
    assert.equal(current.frame[2], 264);
    assert.ok(Math.abs(current.frame[3] - 194.5) <= 0.5);
    assert.equal((await app.probe("storeUnavailable.state")).reactNativeStarted, false);
    await capture("all");
  });
  await check("pointer entry focuses search, typing filters, and Return chooses the matching tab", async () => {
    const [x, y, width] = (await state()).frame;
    await pointer(x + width / 2, y + 20);
    await until("search focus", state, (value) => value?.typingInCard === true);
    for (const [key, code] of [["B", 11], ["r", 15], ["a", 0], ["v", 9], ["o", 31]]) await press(key, code);
    const filtered = await until("one matching row", state, (value) => Object.keys(value?.buttons ?? {}).length === 1);
    assert.deepEqual(Object.keys(filtered.buttons), ["Bravo"]);
    await capture("filtered");
    for (const [key, code] of [["M", 46], ["i", 34], ["s", 1], ["s", 1]]) await press(key, code);
    await until("zero matching rows", state, (value) => Object.keys(value?.buttons ?? {}).length === 0);
    await capture("empty");
    for (let index = 0; index < 4; index++) await press("\u007f", 51);
    await until("one row restored", state, (value) => Object.keys(value?.buttons ?? {}).join() === "Bravo");
    await press("\r", 36);
    await until("Bravo selected", selected, (id) => id === "b");
    await until("closed after choose", state, (value) => value?.phase === "hidden");
  });
  await check("a native row action selects its tab", async () => {
    await pointer(900, 600);
    const reopened = await show("Another group");
    const [x, y, width, height] = reopened.buttons.Charlie;
    await app.probe("input.click", { windowId, x: x + width / 2, y: y + height / 2, asKey: true });
    await until("Charlie selected", selected, (id) => id === "c");
  });
} finally {
  clearTimeout(deadline);
  await clean();
}
assert.ok(rep.results.every(result => result.ok));
