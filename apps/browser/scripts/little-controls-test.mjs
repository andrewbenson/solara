import assert from "node:assert/strict";
import { execFileSync, spawn } from "node:child_process";
import { once } from "node:events";
import { copyFileSync, mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { escapeHtml } from "../../../scripts/lib/fixture-html.mjs";
import { launch, session, sleep } from "../../../scripts/lib/instance.mjs";
import { closeDriver, command, workspace } from "../../../scripts/lib/workspace-probe.mjs";

const scratch = mkdtempSync(join(tmpdir(), "little-controls-"));
const output = resolve(process.argv[3] ?? scratch);
mkdirSync(output, { recursive: true });
const gurl = join(scratch, "gurl");
const reserve = join(scratch, "reserve");
const helper = join(scratch, "reserve.swift");
writeFileSync(helper, `import Carbon.HIToolbox
var ref: EventHotKeyRef?
let result = RegisterEventHotKey(UInt32(CommandLine.arguments[1])!, UInt32(controlKey | optionKey | cmdKey),
  EventHotKeyID(signature: 0x534F4C54, id: 1), GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
print(result)
fflush(stdout)
if CommandLine.arguments.count > 2 && result == noErr { _ = readLine() }
if let ref { UnregisterEventHotKey(ref) }
`);
for (const [source, binary] of [[fileURLToPath(new URL("../../../.claude/skills/release/scripts/gurl.swift", import.meta.url)), gurl], [helper, reserve]]) {
  execFileSync("swiftc", [source, "-o", binary], { timeout: 90000 });
}
const server = createServer((req, res) => {
  res.setHeader("Content-Type", "text/html; charset=utf-8");
  res.end(`<title>Little Solara · ${escapeHtml(req.url.slice(1))}</title><input><div style="height:3000px"></div>`);
});
server.listen(0, "127.0.0.1");
await once(server, "listening");
const url = name => `http://127.0.0.1:${server.address().port}/${name}`;
const until = async (label, read) => {
  const deadline = Date.now() + 10000;
  while (Date.now() < deadline) {
    const value = await read();
    if (value) return value;
    await sleep(80);
  }
  throw new Error("Timed out waiting for " + label);
};
const free = code => Number(execFileSync(reserve, [String(code)], { timeout: 5000, encoding: "utf8" })) === 0;
let app;
const state = () => workspace(app);
const drive = (action, windowId = "w1") => closeDriver(app, action, { windowId });
const info = id => drive("little", id);
const set = patch => command(app, "updateSettings", patch);
const number = id => until("window " + id, async () => (await closeDriver(app, "inventory")).windows.find(w => w.id === id && w.visible)?.number);
const event = async (id, event) => (await closeDriver(app, "event", { number: await number(id), event })).value;
const small = async () => Object.values((await state()).windows).find(w => w.kind === "small");
const closed = id => until("closed " + id, async () => !(await state()).windows[id]);
const click = async (id, button) => {
  const [x, y] = (await info(id)).bar.frames[button];
  await app.probe("sidebar.groupFixture", { action: "littleClick", windowId: id, x: x + 14, y: y + 14 });
  await sleep(250);
};
const swipe = windowId => app.probe("input.swipe", { windowId, x: 300, y: 300, steps: [{ phase: "swipe", dx: 3, atMs: 0 }], ignorePreference: true });
const track = (windowId, phase = "ended") => app.probe("input.swipe", {
  windowId, x: 300, y: 300, ignorePreference: true, steps: [
    { phase: "began", dx: 0, atMs: 0 },
    ...Array.from({ length: 8 }, (_, i) => ({ phase: "changed", dx: 20, atMs: 16 * (i + 1) })),
    { phase, dx: 0, atMs: 200 },
  ],
});
const spread = async (windowId, y, scale, cancel = false) =>
  (await app.probe("peek.fixture", { action: "magnify", windowId, x: 300, y, scale, cancel })).claimed;
async function link(name, active = false, hasMain = true) {
  if (hasMain) await event("w1", "fakeAppActive:" + Number(active));
  execFileSync(gurl, [String(app.pid), url(name)], { timeout: 15000 });
  const w = await until("GURL " + name, small);
  await until("page " + name, async () => (await state()).tabs[w.tabIds[0]]?.title === "Little Solara · " + name);
  await event(w.id, "fakeAppActive:1");
  await sleep(350);
  assert.equal((await info(w.id)).returnArmed, !active);
  return w;
}
async function start(mode) {
  app = await launch(resolve(process.argv[2]), {
    data: join(scratch, mode), probe: true, onboarded: true, env: { SOLARA_ACCEPT_EXTERNAL_URLS: "1", SOLARA_TEST_LITTLE_HOTKEY: "1" },
    session: session({ windows: [{ id: "w1" }], tabs: [{ id: "a", url: url("main") }],
      settings: { openLinksInLittleSolara: true, warnBeforeClosingWindow: false, warnBeforeClosingLastTab: false } }),
  });
  await number("w1");
}
try {
  for (const mode of ["none", "fullscreen"]) {
    await start(mode);
    if (mode === "none") {
      await event("w1", "fakeAppActive:0");
      await command(app, "closeWindow", "w1");
      await closed("w1");
    } else {
      await event("w1", "fakeFullScreen:1");
      await until("simulated full screen", async () => JSON.parse(await event("w1", "fullScreen")).fullScreen);
    }
    await link(mode, false, mode !== "none");
    console.log("PASS GURL", mode, "(hidden, no physical Spaces)");
    await app.quit();
    app = null;
  }
  await start("ordinary");
  const w = await link("first");
  const id = w.id, tab = w.tabIds[0];
  const bar = () => info(id);
  assert.deepEqual((await bar()).disabled.sort(), ["back", "forward"]);
  assert.equal((await bar()).icons.pin, "pin");
  await click(id, "pin");
  assert.equal((await bar()).icons.pin, "pin.fill");
  await drive("littleMenuPin", id);
  assert.equal((await bar()).icons.pin, "pin");
  console.log("PASS ordinary GURL, pin and menu");
  await command(app, "navigate", tab, url("second"), { userInitiated: true });
  const at = name => until(name, async () => (await state()).tabs[tab]?.title === "Little Solara · " + name);
  await at("second");
  await until("back enabled", async () => !(await bar()).disabled.includes("back"));
  for (const appearance of ["light", "dark"]) {
    await set({ appearance });
    await sleep(500);
    const { artifact } = await app.probe("view.capture", { windowId: id }, { timeout: 15000 });
    copyFileSync(join(app.probeData ?? app.data, artifact), join(output, appearance + ".png"));
  }
  await event(id, "mouse:down:94,19");
  try { await until("history on hold", async () => (await bar()).history[tab]); }
  finally { await event(id, "mouse:up:94,19"); }
  await click(id, "back");
  await at("first");
  await until("forward enabled", async () => !(await bar()).disabled.includes("forward"));
  await click(id, "forward");
  await at("second");
  await sleep(400);
  await swipe(id);
  await at("first");
  console.log("PASS history hold, buttons and swipe with history");
  await set({ littleSolaraGestures: false });
  await sleep(400);
  await swipe(id);
  assert.deepEqual(await spread(id, 19, 0.4), [false, false, false]);
  await sleep(300);
  assert.ok((await state()).windows[id]);
  await set({ littleSolaraGestures: true });
  await sleep(400);
  assert.deepEqual(await spread(id, 200, 0.4), [false, false, false]);
  assert.deepEqual(await spread(id, 19, 0.25), [true, true, true]);
  assert.deepEqual(await spread(id, 19, 0.4, true), [true, true, true]);
  assert.ok((await state()).windows[id]);
  const page = await app.page(t => t.url === url("first"), { timeout: 5000 });
  try {
    await page.eval('window.receipt = 42; document.querySelector("input").value = "retained"; scrollTo(0, 400)');
    assert.deepEqual(await spread(id, 19, 0.35), [true, true, true]);
    await closed(id);
    assert.ok((await state()).windows.w1.tabIds.includes(tab));
    assert.deepEqual(await page.eval('[window.receipt, document.querySelector("input").value, scrollY]'), [42, "retained", 400]);
  } finally { page.close(); }
  assert.equal((await info("w1")).returns, 0);
  console.log("PASS gesture switch, page zoom routing, cancel and live promotion");
  const outside = await link("outside");
  const owner = await app.page(t => t.url === url("outside"), { timeout: 5000 });
  try {
    await owner.eval('document.documentElement.style.overscrollBehaviorX = "none"');
    await sleep(300);
    await track(outside.id);
    await sleep(350);
    assert.ok((await state()).windows[outside.id]);
    await owner.eval('document.documentElement.style.overscrollBehaviorX = "auto"');
    await sleep(300);
    await track(outside.id, "cancelled");
    await sleep(350);
    assert.ok((await state()).windows[outside.id]);
  } finally { owner.close(); }
  await track(outside.id);
  await closed(outside.id);
  assert.equal((await info("w1")).returns, 1);
  for (const mode of ["active", "app", "window"]) {
    const item = await link(mode, mode === "active");
    if (mode === "app") {
      await event(item.id, "fakeAppActive:0");
      await event(item.id, "fakeAppActive:1");
    } else if (mode === "window") {
      await app.probe("peek.fixture", { action: "click", windowId: "w1", x: 450, y: 300 });
      await app.probe("peek.fixture", { action: "click", windowId: item.id, x: 450, y: 300 });
    }
    assert.equal((await info(item.id)).returnArmed, false);
    await event(item.id, "close-button");
    await closed(item.id);
    assert.equal((await info("w1")).returns, 1);
  }
  const normal = await link("normal");
  await event(normal.id, "close-button");
  await closed(normal.id);
  assert.equal((await info("w1")).returns, 2);
  await drive("newLittleSolara");
  const menu = await until("menu window", small);
  assert.equal((await info(menu.id)).returnArmed, false);
  await event(menu.id, "close-button");
  await closed(menu.id);
  await set({ openLinksInLittleSolara: false });
  await event("w1", "fakeAppActive:0");
  execFileSync(gurl, [String(app.pid), url("regular")], { timeout: 15000 });
  await until("main-window delivery", async () => {
    const s = await state();
    return s.windows.w1.tabIds.some(t => s.tabs[t].url === url("regular"));
  });
  await event("w1", "fakeAppActive:1");
  assert.equal(await small(), undefined);
  assert.equal((await info("w1")).returns, 2);
  console.log("PASS swipe close, focus intent and exclusions");
  const keys = key => ({ newLittleSolara: [key, "control", "option", "command"] });
  await set({ shortcuts: keys("j") });
  assert.ok(free(38));
  await set({ littleSolaraGlobalShortcut: true });
  const registered = key => until("registered " + key, async () => (await info("w1")).hotKey[0] === key);
  await registered("j");
  assert.ok(!free(38));
  await drive("littleHotKey");
  const manual = await until("shortcut window", small);
  assert.equal((await info(manual.id)).returnArmed, false);
  assert.equal((await info(manual.id)).icons.pin, "pin");
  await set({ shortcuts: keys("k") });
  await registered("k");
  assert.ok(free(38) && !free(40));
  await set({ littleSolaraGlobalShortcut: false });
  await until("unregistered", async () => !(await info("w1")).hotKey.length);
  assert.ok(free(40));
  const other = spawn(reserve, ["40", "hold"], { timeout: 20000 });
  try {
    assert.equal(Number((await once(other.stdout, "data"))[0]), 0);
    await set({ littleSolaraGlobalShortcut: true });
    await until("conflict", async () => (await info("w1")).message.includes("unavailable"));
  } finally { other.stdin.end(); }
  await set({ shortcuts: keys("j") });
  await registered("j");
  await app.quit();
  app = null;
  assert.ok(free(38));
  console.log("PASS Carbon registration, command, rebind, off, conflict and quit");
} finally {
  server.close();
  await app?.quit();
}
