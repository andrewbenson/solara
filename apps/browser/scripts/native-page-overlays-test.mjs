import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync } from "node:fs";
import { createServer } from "node:http";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const [appPath, output, mode = "off"] = process.argv.slice(2);
assert.ok(appPath && output && ["on", "off"].includes(mode), "usage: node native-page-overlays-test.mjs <Debug app> <output directory> [on|off]");
const bundleId = execFileSync("/usr/libexec/PlistBuddy", ["-c", "Print CFBundleIdentifier", join(appPath, "Contents/Info.plist")], { encoding: "utf8" }).trim();
assert.equal(bundleId, "network.benson.solara.dev");
mkdirSync(output, { recursive: true });
const report = reporter(join(output, "checks.log"), { name: `page overlays with React Native ${mode}` });
const server = createServer((req, res) => {
  res.writeHead(200, { "content-type": "text/html" });
  res.end(req.url.startsWith("/search") ? "<title>SEARCH RESULTS</title>" :
    '<title>OVERLAY FIXTURE</title><body style="padding:180px 32px"><p><span id="word" tabindex="0">needle</span></p><p>needle needle</p>');
});
let app;
let page;
try {
  await new Promise((done, reject) => { server.once("error", reject); server.listen(0, "127.0.0.1", done); });
  const origin = `http://127.0.0.1:${server.address().port}`;
  app = await launch(resolve(appPath), {
    data: join(output, "data"), probe: true, onboarded: true, ready: false, keepData: true,
    env: { SOLARA_REACT_NATIVE: mode === "off" ? null : "1" },
    session: session({
      windows: [{ id: "w1", frame: [80, 80, 1100, 800], activeTabIds: { default: "a" } }],
      tabs: [{ id: "a", url: `${origin}/words`, windowId: "w1" }],
      settings: { showSelectionSearch: true, sleepInactiveTabs: false, searchEngine: "custom",
        customSearchUrl: `${origin}/search?q=%s` },
    }),
  });
  const windowId = "w1";
  const probe = (command, args = {}) => app.probe(command, { windowId, ...args }, { timeout: 2000 });
  const read = () => app.snapshot({ windowId, fields: ["windows.firstResponder", "windows.overlays", "windows.toolbarHosts", "windows.shell", "tabs.find", "tabs.zoom", "tabs.url", "tabs.title"] }, { timeout: 2000 });
  const win = (state) => state.windows.find((w) => w.id === windowId);
  const tab = (state) => state.tabs.find((t) => t.id === "a");
  const overlay = (state, kind) => win(state)?.overlays.find((o) => o.tabId === "a" && o.kind === kind && o.visible);
  const press = (key, keyCode, modifiers = [], focus) => probe("input.key", { key, keyCode, modifiers, send: true, ...(focus ? { focus } : {}) });
  const escape = () => press("\u001b", 53);
  const open = (kind) => probe("pane.controls", { kind });
  const click = ({ x, y, width, height }) => probe("input.click", { x: x + width / 2, y: y + height / 2, ...(mode === "off" ? { asKey: true } : {}) });
  const near = (actual, expected) => assert.ok(Math.abs(actual - expected) < 0.51, `${actual} differs from ${expected}`);
  const until = async (label, read, accept, timeout = 6000) => {
    const end = Date.now() + timeout;
    let last;
    while (Date.now() < end) {
      last = await read();
      if (accept(last)) return last;
      await sleep(75);
    }
    if (last && typeof last === "object" && Array.isArray(last.windows)) {
      last = { windows: last.windows.map(({ id, overlays, firstResponder }) => ({ id, overlays, firstResponder })), tabs: last.tabs };
    }
    assert.fail(`${label}: ${JSON.stringify(last)}`);
  };
  const state = () => app.probe("storeUnavailable.state", {}, { timeout: 2000 });
  await until("React Native launch state", state, (s) => s.reactNativeStarted === (mode === "on"), 15000);
  const pageReady = () => until("fixture page", read, (s) => tab(s)?.title === "OVERLAY FIXTURE" &&
    (mode === "off" || win(s)?.toolbarHosts?.some((toolbar) => toolbar.tabId === "a")), 18000);
  if (mode === "off") {
    await pageReady();
    await probe("input.key", { key: ",", keyCode: 43, modifiers: ["command"] });
    await until("Settings opens", () => app.snapshot({}, { timeout: 2000 }),
      (s) => s.windows.some((window) => window.id === "settings" && window.visible));
  }
  const attachedPage = async () => {
    await pageReady();
    page ??= await app.page("/words");
    return page;
  };

  await report.check("find frame, matches, active highlight, Escape and focus return", async () => {
    const ready = await pageReady();
    const nativeLayout = win(ready).shell?.contract?.nativeLayout === true;
    console.log(`OBSERVED window layout ${nativeLayout ? "native" : "legacy"}`);
    if (mode === "on" && ["0", "1"].includes(process.env.SOLARA_NATIVE_WINDOW_LAYOUT)) {
      assert.equal(nativeLayout, process.env.SOLARA_NATIVE_WINDOW_LAYOUT === "1");
    }
    await sleep(350);
    await press("f", 3, ["command"], "page");
    const opened = await until("Find bar", read, (s) => overlay(s, "find")?.opacity === 1);
    const { frame: found, area } = overlay(opened, "find");
    console.log(`OBSERVED find geometry ${JSON.stringify({ frame: found, area })}`);
    near(found.width, 339);
    near(found.height, 40);
    near(found.x + found.width, area.x + area.width - 12.5);
    near(found.y, area.y + 10.5);
    assert.match(win(opened).firstResponder, /TextView|TextField/);
    for (const [key, code] of [["n", 45], ["e", 14], ["e", 14], ["d", 2], ["l", 37], ["e", 14]]) await press(key, code);
    const matched = await until("three matches", read, (s) => tab(s)?.find?.count === 3 && tab(s).find.active > 0);
    await press("g", 5, ["command"]);
    await until("highlight advances", read, (s) => tab(s)?.find?.active > 0 && tab(s).find.active !== tab(matched).find.active);
    await escape();
    await until("bar closed and page focused", read, (s) => !tab(s)?.find?.open && !overlay(s, "find") && /RenderWidgetHostViewCocoa/.test(win(s)?.firstResponder));
    await press("f", 3, ["command"], "page");
    const reopened = await until("remembered query", read, (s) => overlay(s, "find") && tab(s)?.find?.query === "needle");
    assert.match(win(reopened).firstResponder, /TextView|TextField/);
    await escape();
    await until("reopened Find closed", read, (s) => !overlay(s, "find"));
    return { frame: found, matches: tab(matched).find.count };
  });

  await report.check("zoom shortcut, popover frame, plus button and dismissal", async () => {
    const page = await attachedPage();
    const ratio = await page.eval("devicePixelRatio");
    const initial = tab(await read()).zoom;
    await press("=", 24, ["command"], "page");
    const zoomed = await until("zoom step", read, (s) => tab(s)?.zoom > initial);
    await until("renderer zoom", () => page.eval("devicePixelRatio"), (value) => value > ratio);
    await open("zoom");
    const shown = await until("zoom popover", read, (s) => overlay(s, "zoom")?.opacity === 1);
    const { frame, area, controls } = overlay(shown, "zoom");
    near(frame.width, 236);
    near(frame.height, 49);
    near(frame.x + frame.width, area.x + area.width - 8);
    near(frame.y, area.y + 8);
    await click(controls.find((c) => c.id === "Zoom In (⌘+)").frame);
    await until("button zooms while open", read, (s) => tab(s)?.zoom > tab(zoomed).zoom && overlay(s, "zoom"));
    await click({ x: area.x + 12, y: area.y + area.height - 16, width: 0, height: 0 });
    await until("zoom dismissed", read, (s) => !overlay(s, "zoom"));
    await press("0", 29, ["command"], "page");
    await until("zoom reset", read, (s) => tab(s)?.zoom === initial);
    return { frame, zoom: tab(zoomed).zoom };
  });

  await report.check("site information frame, permissions and dismissal", async () => {
    await pageReady();
    await open("siteControls");
    const shown = await until("site information", read, (s) => overlay(s, "siteControls")?.opacity === 1);
    const { frame, area, controls } = overlay(shown, "siteControls");
    near(frame.width, 288);
    near(frame.x + frame.width, area.x + area.width - 8);
    near(frame.y, area.y + 8);
    await click(controls.find((c) => c.id === "More Site Controls").frame);
    const expanded = await until("permission rows", read, (s) => {
      const site = overlay(s, "siteControls");
      return site?.permissions.includes("camera") && site.visiblePermissions.includes("camera") &&
        site.permissions.includes("microphone") && site.visiblePermissions.includes("microphone");
    });
    await click({ x: area.x + 12, y: area.y + area.height - 16, width: 0, height: 0 });
    await until("site information dismissed", read, (s) => !overlay(s, "siteControls"));
    return { frame, permissions: overlay(expanded, "siteControls").visiblePermissions };
  });

  await report.check("selection frame, preserved page focus, search and bar dismissal", async () => {
    const page = await attachedPage();
    await page.eval('document.getElementById("word").focus({ preventScroll: true }); true');
    const responder = win(await read()).firstResponder;
    assert.match(responder, /RenderWidgetHostViewCocoa/);
    const word = await page.eval(`(() => {
      const opts = { bubbles: true, button: 0 };
      document.dispatchEvent(new MouseEvent("mousedown", opts));
      const range = document.createRange();
      range.selectNodeContents(document.querySelector("#word"));
      getSelection().removeAllRanges();
      getSelection().addRange(range);
      document.dispatchEvent(new MouseEvent("mouseup", opts));
      const rect = range.getBoundingClientRect();
      return [rect.x, rect.y, rect.width, rect.height];
    })()`);
    assert.equal(await page.eval("String(getSelection())"), "needle");
    const shown = await until("selection bar", read, (s) => overlay(s, "selection")?.opacity === 1);
    const { frame, area, above, controls } = overlay(shown, "selection");
    near(frame.height, 32);
    near(frame.x, area.x + Math.max(8, Math.min(word[0] + word[2] / 2 - frame.width / 2, area.width - frame.width - 8)));
    near(frame.y, area.y + word[1] + (above ? -38 : word[3] + 6));
    assert.equal(win(shown).firstResponder, responder);
    await click(controls.find((c) => c.id === "search").frame);
    await until("search loaded and bar closed", read, (s) => !overlay(s, "selection") &&
      s.tabs.some((t) => t.url === `${origin}/search?q=needle` && t.title === "SEARCH RESULTS"));
    return { frame, responder };
  });
} finally {
  page?.close();
  if (app?.alive) execFileSync("scripts/agent/ac", ["quit", app.data], { stdio: "inherit", timeout: 25000 });
  server.close();
}
const passed = report.results.filter((item) => item.ok).length;
console.log(`${passed}/${report.results.length} passed`);
process.exitCode = passed === report.results.length ? 0 : 1;
