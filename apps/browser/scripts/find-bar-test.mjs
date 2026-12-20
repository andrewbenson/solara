import assert from "node:assert/strict";
import { pageProbe } from "../../../scripts/lib/page-probe.mjs";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, readFileSync, copyFileSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { join, resolve } from "node:path";
import { frontApp, launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const [appArg, outArg] = args.filter((arg) => !arg.startsWith("--"));

const onlyLeg = args.find((arg) => arg.startsWith("--leg="))?.slice("--leg=".length);

if (!appArg || !outArg || (onlyLeg !== undefined && !["pooled"].includes(onlyLeg))
  || args.some((arg) => arg.startsWith("--") && !arg.startsWith("--leg="))) {
  console.error("usage: node find-bar-test.mjs <Debug Solara.app> <new output directory> [--leg=pooled]");
  process.exit(2);
}
const out = resolve(outArg);
assert.equal(existsSync(out), false, `output directory already exists: ${out}`);
mkdirSync(out, { recursive: true });
const rep = reporter(join(out, "find-bar-test.log"), { name: "find-bar-test" });
const server = createServer((req, res) => {


  res.writeHead(200, { "content-type": "text/html" });
  res.end("<!doctype html><title>FIND FIXTURE</title><body style='margin:32px;background:white;color:black;font:16px sans-serif'><p>needle needle needle</p><input aria-label='Editable fixture'></body>");
});
server.on("upgrade", (req, socket) => socket.destroy());
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const url = (name) => `http://127.0.0.1:${server.address().port}/${name}`;
const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [{ id: "a", url: url("a") }, { id: "b", url: url("b") }],
  settings: { appearance: "light", searchSuggestions: false, warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false, shortcutPrecedence: { findInPage: "solara", findNext: "solara", findPrevious: "solara" } },
});
const drive = (action, args = {}) => instance.probe("driver.b", { action, windowId: "w1", ...args });
const workspace = () => instance.probe("settings.workspace", { action: "state" });
const getBar = async (tabId) => (await drive("findBar", { windowId: (await workspace()).tabs[tabId].windowId, tabId })).bar;
const rendering = (id) => getBar(id).then((state) => state ? [{ state }] : []);
const inspect = async (windowId) => drive("keyPress", { windowId, press: { key: "\u0000", keyCode: 0, modifiers: [], dry: true, wait: 10 } });
const fixturePage = async (tabId, method, args = []) => drive("fixturePage", {
  windowId: (await workspace()).tabs[tabId].windowId, tabId, method, arguments: args,
});
const titled = (id) => (s) => s.tabs[id]?.title === "FIND FIXTURE";

const evidence = { app: resolve(appArg), viewport: [1280, 800], findCrop: [340, 40], littleViewport: [900, 640], input: "AppKit devKeyEquivalent send:true and devClick; no simulated native find events", foregroundBefore: frontApp(), legs: [] };
let instance = null;

const until = async (label, body, timeout = 10000) => {
  const end = Date.now() + timeout;
  let last;
  while (Date.now() < end) {
    last = await body(await workspace());
    if (last) return last;
    await sleep(100);
  }
  throw new Error(`${label}: timed out (${JSON.stringify(last)})`);
};
const press = async (windowId, key, keyCode, modifiers = [], extra = {}) => {
  if (modifiers.includes("shift") && /^[a-z]$/.test(key)) key = key.toUpperCase();
  const result = await drive("keyPress", { windowId, press: { key, keyCode, modifiers, asKey: true, send: true, wait: 150, ...extra } });
  assert.equal(result.error, undefined, JSON.stringify(result));
  return result;
};
const state = async (tabId) => (await workspace()).find[tabId] ?? null;
const findStep = async (windowId, tabId, key, code, modifiers, step) => {
  const before = await state(tabId);
  assert.equal(before.count, 3);
  await press(windowId, key, code, modifiers);
  const expected = ((before.active - 1 + step + 3) % 3) + 1;
  return until("match step", ({ find }) => find[tabId]?.active === expected && find[tabId].count === 3 && find[tabId]);
};
const capture = async (leg, label, windowId, tabId, height = 40) => {
  await sleep(250);
  const path = join(out, `${leg}-${label}.png`);
  const frame = (await getBar(tabId))?.surface;
  assert.ok(frame && Math.abs(frame[2] - 340) <= 0.5 && frame[3] >= height - 0.5 && frame[3] <= height + 1.5, JSON.stringify(frame));
  const { artifact } = await instance.probe("view.capture", { windowId }, { timeout: 15000 });
  copyFileSync(join(instance.data, artifact), path);
  const png = readFileSync(path);
  assert.equal(png.subarray(0, 8).toString("hex"), "89504e470d0a1a0a");
  const size = [png.readUInt32BE(16), png.readUInt32BE(20)];
  const width = (await workspace()).windows[windowId].frame[2];
  const scale = size[0] / width;
  assert.ok(scale === 1 || scale === 2, JSON.stringify({ size, scale }));
  const crop = [Math.round(frame[0] * scale), Math.round(frame[1] * scale), 340 * scale, height * scale];
  assert.ok(crop[0] >= 0 && crop[1] >= 0 && crop[0] + crop[2] <= size[0] && crop[1] + crop[3] <= size[1], JSON.stringify({ crop, size }));
  const cropped = join(out, `${leg}-${label}-find.png`);
  execFileSync("/usr/bin/sips", ["--cropToHeightWidth", String(crop[3]), String(crop[2]), "--cropOffset", String(crop[1]), String(crop[0]), path, "--out", cropped], { timeout: 20000, stdio: "pipe" });
  const croppedPng = readFileSync(cropped);
  assert.deepEqual([croppedPng.readUInt32BE(16), croppedPng.readUInt32BE(20)], crop.slice(2));
  return { path, cropped, findFrame: frame, crop, scale };
};
const type = async (windowId, text) => {
  const codes = { a: 0, e: 14, i: 34, l: 37, n: 45, d: 2, x: 7, z: 6 };
  for (const key of text) await press(windowId, key, codes[key] ?? 0);
};
const query = async (windowId, tabId, text, count) => {
  await press(windowId, "a", 0, ["command"]);
  if (text) await type(windowId, text);
  else await press(windowId, "\u007f", 51);
  return until("query result", ({ find }) => find[tabId]?.query === text && find[tabId].count === count && find[tabId]);
};
const clickInFind = async (windowId, tabId, x, y) => {
  const frame = (await getBar(tabId))?.surface;
  assert.ok(frame, "find frame");
  const clicked = await drive("testClick", { windowId, x: frame[0] + x, y: frame[1] + y });
  assert.equal(clicked.error, undefined, JSON.stringify(clicked));
  return clicked;
};
const pageEval = async (tabId, expression) => {
  const { value } = await fixturePage(tabId, "evaluate", [`post("result", JSON.stringify(${expression}))`]);
  return typeof value === "string" ? JSON.parse(value) : value;
};
const clickEditable = async () => {
  const bounds = await pageEval("a", '(() => { const r = document.querySelector("input").getBoundingClientRect(); return [r.x + 3, r.y + r.height / 2]; })()');
  const clicked = await drive("testClick", { page: true, x: bounds[0], y: bounds[1] });
  assert.equal(clicked.error, undefined, JSON.stringify(clicked));
  assert.equal(await pageEval("a", 'document.activeElement.tagName'), "INPUT");
  return clicked;
};
const pageValue = async (tabId, expected) => {
  const end = Date.now() + 5000;
  let value;
  while (Date.now() < end) {
    value = await pageEval(tabId, 'document.querySelector("input").value');
    if (value === expected) return value;
    await sleep(100);
  }
  assert.equal(value, expected);
};
const exerciseReplacement = async (leg) => {
  await rep.check(`${leg}/replace-noneditable-note`, async () => {
    await pageEval("a", '(document.activeElement.blur(), true)');
    await press("w1", "f", 3, ["command", "option"]);
    await until("replace mounted", ({ find }) => find.a?.replace && getBar("a"));
    await query("w1", "a", "needle", 3);
    await clickInFind("w1", "a", 70, 60);
    await type("w1", "x");
    await clickInFind("w1", "a", 270, 60);
    const shown = await until("noneditable replacement note", async () => {
      const [r] = await rendering("a");
      return r?.state.note === "Not in a text field" && { r, text: [] };
    });
    return { shown, capture: await capture(leg, "main-replace-noneditable", "w1", "a", 79) };
  });
  await press("w1", "\u001b", 53);
  await rep.check(`${leg}/replace-one-all-and-undo`, async () => {
    const boundary = [];
    const sample = async (phase) => {
      const value = { phase, page: await pageEval("a", '({ tag: document.activeElement.tagName, value: document.querySelector("input").value, start: document.querySelector("input").selectionStart, end: document.querySelector("input").selectionEnd })'), find: await state("a") };
      boundary.push(value);
      rep.log("replacement boundary", value);
    };
    await pageEval("a", '(() => { document.querySelector("p").textContent = "Editable fixture"; const input = document.querySelector("input"); input.value = "needle needle"; input.focus(); input.setSelectionRange(0,0); return input.value; })()');
    await sample("input-focused");
    await press("w1", "f", 3, ["command", "option"]);
    await until("replace mounted", ({ find }) => find.a?.replace && getBar("a"));
    await sample("find-replace-focused");
    await press("w1", "a", 0, ["command"]);
    await type("w1", "needle");
    await until("replace query", ({ find }) => find.a?.query === "needle");
    await sample("query-typed");
    await clickInFind("w1", "a", 70, 60);
    await sample("replacement-field-focused");
    await press("w1", "a", 0, ["command"]);
    await type("w1", "x");
    await sample("replacement-typed");
    await clickEditable();
    await sample("page-input-clicked");
    rep.log("editable replacement target", await pageEval("a", '({ tag: document.activeElement.tagName, value: document.querySelector("input").value, start: document.querySelector("input").selectionStart, end: document.querySelector("input").selectionEnd })'));
    await clickInFind("w1", "a", 270, 60);
    const one = await pageValue("a", "x needle");
    assert.equal(one, "x needle");
    const oneCapture = await capture(leg, "main-replace-one", "w1", "a", 79);
    await clickEditable();
    await clickInFind("w1", "a", 319, 60);
    const all = await pageValue("a", "x x");
    assert.equal(all, "x x");
    const allCapture = await capture(leg, "main-replace-all", "w1", "a", 79);
    await clickInFind("w1", "a", 320, 20);
    await clickEditable();
    await press("w1", "z", 6, ["command"]);
    const undo = await pageValue("a", "x needle");
    assert.equal(undo, "x needle");
    await press("w1", "z", 6, ["command"]);
    const undoOne = await pageValue("a", "needle needle");
    assert.equal(undoOne, "needle needle");
    return { one, all, undo, undoOne, oneCapture, allCapture, boundary };
  });
  await press("w1", "\u001b", 53);
  await pageEval("a", '(document.querySelector("p").textContent = "needle needle needle", document.querySelector("input").value = "", document.querySelector("input").blur(), true)');
};
const exercise = async (leg, label, windowId, tabId) => {
  await rep.check(`${leg}/${label}/command-f-and-native-only`, async () => {
    await fixturePage(tabId, "focus");
    const result = await press(windowId, "f", 3, ["command"]);
    await until("find opened", ({ find }) => find[tabId]?.open);
    const rows = await until("find mounted", async () => (await getBar(tabId)) && rendering(tabId));
    assert.equal(rows.length, 1, JSON.stringify(rows));
    assert.equal((await instance.probe("storeUnavailable.state")).reactNativeStarted, false);

    const focused = await until("find field focus", () => inspect(windowId).then((r) => /TextView|TextField/.test(r.firstResponder) && r));
    return { result, focused, rows };
  });
  await rep.check(`${leg}/${label}/typing-and-match-count`, async () => {
    await query(windowId, tabId, "needle", 3);
    const found = await until("three matches", ({ find }) => {
      const f = find[tabId];
      return f?.query === "needle" && f.count === 3 && f.active >= 1 && f;
    });
    const rows = await rendering(tabId);
    {
      assert.equal(rows[0]?.state.count, 3);
      assert.equal(rows[0]?.state.active, found.active);
    }
    return found;
  });
  for (const [name, key, code, modifiers, step] of [
    ["command-g", "g", 5, ["command"], 1],
    ["shift-command-g", "g", 5, ["command", "shift"], -1],
    ["return", "\r", 36, [], 1],
    ["shift-return", "\r", 36, ["shift"], -1],
  ]) await rep.check(`${leg}/${label}/${name}`, () => findStep(windowId, tabId, key, code, modifiers, step));
  await rep.check(`${leg}/${label}/capture`, () => capture(leg, label, windowId, tabId));
  if (label === "main") {
    await rep.check(`${leg}/repeated-command-f-selects-query`, async () => {
      await press(windowId, "f", 3, ["command"]);
      await type(windowId, "x");
      const selected = await until("repeated find selected query", ({ find }) => find[tabId]?.query === "x" && find[tabId]);
      await query(windowId, tabId, "needle", 3);
      return selected;
    });
    for (const appearance of ["light", "dark"]) {
      await pageProbe(instance).setting("appearance", appearance);
      await rep.check(`${leg}/${appearance}/count`, async () => {
        await query(windowId, tabId, "needle", 3);
        await until("appearance", async () => (await getBar(tabId))?.dark === (appearance === "dark"));
        return capture(leg, `main-${appearance}-count`, windowId, tabId);
      });
      await rep.check(`${leg}/${appearance}/no-results`, async () => {
        await query(windowId, tabId, "zzzz", 0);
        return capture(leg, `main-${appearance}-none`, windowId, tabId);
      });
    }
    await pageProbe(instance).setting("appearance", "light");
    await query(windowId, tabId, "needle", 3);
  }
  await rep.check(`${leg}/${label}/escape-returns-page-focus`, async () => {
    const result = await press(windowId, "\u001b", 53);
    await until("find closed", async ({ find }) => find[tabId]?.open === false && !await getBar(tabId));
    const focused = await until("page focus after close", () => inspect(windowId).then((r) => /RenderWidgetHostViewCocoa/.test(r.firstResponder) && r));
    return { result, focused };
  });
};
try {
  for (const [leg, env] of [
    ["pooled", { SOLARA_NATIVE_SHELL: "1", SOLARA_NATIVE_PAGES_POOL: "1", SOLARA_SHELL_PANES: "1", SOLARA_TAB_POOL: "1" }],
  ]) {
    if (onlyLeg && leg !== onlyLeg) continue;
    try {
      instance = await launch(resolve(appArg), { data: join(out, leg, "data"), fresh: true, session: fixture, onboarded: true, probe: true, env });
      const pages = pageProbe(instance);
      await pages.waitForWindows("w1");
      await until("fixture page", titled("a"), 15000);
      evidence.legs.push({ leg, pid: instance.pid });
      {
        const { id: peek } = await drive("openPeek", { tabId: "a", url: url("peek") });
        await until("peek fixture", titled(peek), 15000);
        await exercise(leg, "peek", "w1", peek);
        await drive("peekAction", { tabId: peek, operation: "dismiss" });
        await until("peek closed", (s) => !s.peeks.w1);
      }
      await exercise(leg, "main", "w1", "a");
      await exerciseReplacement(leg);
      for (const modifiers of [["command"], ["command", "shift"]]) {
        const target = await pages.openTab("w1", url("empty-find"));
        await drive("closeCommandPanel");
        await until("empty-query fixture", titled(target), 15000);
        await rep.check(`${leg}/empty-query-${modifiers.join("-")}-g-focuses`, async () => {
          await fixturePage(target, "focus");
          assert.equal(await state(target), null);
          await press("w1", "g", 5, modifiers);
          await until("empty find opened", ({ find }) => find[target]?.open);
          await type("w1", "x");
          return until("empty find accepts typing", ({ find }) => find[target]?.query === "x" && find[target]);
        });
        await pages.closeTab("w1", target);
        await pages.activate("w1", "a");
      }
      await rep.check(`${leg}/immediate-find-close`, async () => {
        await press("w1", "f", 3, ["command"], { wait: 0 });
        const result = await press("w1", "\u001b", 53, [], { wait: 0 });
        await sleep(400);
        assert.equal((await state("a")).open, false);
        const focused = await inspect("w1");
        assert.match(focused.firstResponder, /RenderWidgetHostViewCocoa/);
        return { result, focused };
      });
      await drive("splitTabs", { ids: ["a", "b"] });
      await pages.activate("w1", "b");
      await until("split fixture", titled("b"), 15000);
      await exercise(leg, "split-b", "w1", "b");
      await pages.activate("w1", "a");
      await exercise(leg, "split-a", "w1", "a");
      for (const id of Object.keys((await workspace()).splits)) await drive("separateSplit", { id });
      await pages.activate("w1", "a");
      const before = await inspect("w1");
      await drive("newLittleSolara");
      const little = await until("Little Solara", (s) => {
        const w = Object.values(s.windows).find((w) => w.kind === "small");
        return w?.tabIds.length && { window: w.id, tab: w.tabIds[0] };
      });
      await pages.waitForWindows(little.window);
      await drive("closeCommandPanel", { windowId: little.window });
      await drive("littleFrame", { windowId: little.window });
      await pages.navigate(little.tab, url("little"));
      await until("Little fixture", titled(little.tab), 15000);
      await exercise(leg, "little", little.window, little.tab);
      await rep.check(`${leg}/little-keeps-main-responder-class`, async () => {
        const after = await inspect("w1");
        assert.equal(after.firstResponder, before.firstResponder);
        return { before, after };
      });
    } catch (error) {
      rep.record(`${leg}/driver`, { error });
    } finally {
      if (instance) await instance.quit();
      instance = null;
    }
  }
} catch (error) {
  rep.record("driver", { error });
} finally {
  if (instance) await instance.quit();
  await new Promise((done) => server.close(done));
  evidence.foregroundAfter = frontApp();
  rep.record("foreground-app-preserved", { evidence: { before: evidence.foregroundBefore, after: evidence.foregroundAfter }, error: evidence.legs.some((entry) => entry.pid === evidence.foregroundAfter?.pid) ? new Error("test instance became foreground") : null });
  writeFileSync(join(out, "result.json"), JSON.stringify({ ...evidence, checks: rep.results }, null, 2) + "\n");
}
process.exitCode = rep.summary() ? 0 : 1;
