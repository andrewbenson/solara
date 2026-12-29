import { escapeHtml } from "../../../scripts/lib/fixture-html.mjs";
import assert from "node:assert/strict";
import { extensionsProbe } from "../../../scripts/lib/extensions-probe.mjs";
import { windowFixture } from "../../../scripts/lib/window-fixture.mjs";
import { cpSync, mkdirSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const [appPath, scratchPath] = process.argv.slice(2);
if (!appPath || !scratchPath) {
  console.error("usage: node little-extension-popup-test.mjs <Debug app> <scratch directory>");
  process.exit(2);
}
const scratch = resolve(scratchPath);
mkdirSync(scratch, { recursive: true });
const fixturePath = join(scratch, "extension");
mkdirSync(fixturePath, { recursive: true });
writeFileSync(join(fixturePath, "manifest.json"), JSON.stringify({ manifest_version: 3, name: "Little popup fixture", version: "1.0", optional_permissions: ["bookmarks"], action: { default_popup: "popup.html" }, background: { service_worker: "worker.js" } }));
writeFileSync(join(fixturePath, "worker.js"), "chrome.runtime.onInstalled.addListener(() => {});");
writeFileSync(join(fixturePath, "popup.html"), '<!doctype html><title>Little popup fixture</title><body style="margin:0;width:200px;height:80px;background:white"><button id="press">Press</button><button id="ask">Ask</button><output></output><script src="popup.js"></script></body>');
writeFileSync(join(fixturePath, "popup.js"), `
  document.getElementById("press").onclick = () => { document.body.dataset.pressed = "yes"; };
  document.getElementById("ask").onclick = () => {
    document.querySelector("output").value = String(confirm("Keep this popup?"));
  };
`);
const server = createServer((req, res) => {
  res.writeHead(200, { "content-type": "text/html" });
  res.end(`<title>Little popup page</title><body style="background:white">${escapeHtml(req.url)}</body>`);
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const url = `http://127.0.0.1:${server.address().port}`;
const rep = reporter(join(scratch, "results.log"), { name: "little-extension-popup" });
let app;
let little;
let extensionId;
let ext;
const state = () => app.probe("workspace.commands", { action: "state" });
const until = async (name, test, timeout = 10000) => {
  const deadline = Date.now() + timeout;
  let last;
  while (Date.now() < deadline) {
    assert.ok(app.alive, `${name}: app exited`);
    last = await test();
    if (last) return last;
    await sleep(100);
  }
  throw new Error(`${name}: deadline; ${JSON.stringify(last)}`);
};
const popup = (windowId) => ext.popup(windowId);
const click = async (windowId, x, y) => {
  for (const kind of ["moved", "down", "up"]) {
    await ext.mouse(windowId, kind, Math.round(x), Math.round(y));
    await sleep(40);
  }
};
const closed = (id) => until("popup fully released", async () => {
  const info = await popup(id);
  return !info.frame && info.liveViews === 0 && !(await app.targets()).some((target) => target.url.includes(`${extensionId}/popup.html`));
});
const open = async (windowId, tabId) => {
  await ext.open(windowId, tabId, extensionId);
  const info = await until("native popup appeared", async () => {
    const value = await popup(windowId);
    return value.frame?.[2] > 100 && value.appeared ? value : null;
  });
  assert.equal(info.extensionId, extensionId);
  assert.equal(info.tabId, tabId);
  assert.ok(Math.abs(info.frame[2] - 201) <= 0.5);
  assert.ok(Math.abs(info.frame[3] - 81) <= 0.5);
  return info;
};
const capture = async (id, label, info) => {
  await sleep(200);
  const path = join(scratch, `${label}.png`);
  await ext.capture(id, path);
  writeFileSync(join(scratch, `${label}.json`), JSON.stringify(info, null, 2));
  const page = await app.page(`${extensionId}/popup.html`);
  try {
    const picture = await page.send("Page.captureScreenshot", { format: "png", captureBeyondViewport: false });
    writeFileSync(join(scratch, `${label}-page.png`), Buffer.from(picture.data, "base64"));
  } finally { page.close(); }
};
const createLittle = async () => {
  const before = (await app.snapshot()).chromeWindows.map((w) => w.window);
  const { id } = await app.probe("page.driver", { action: "openLittle", url: `${url}/little` });
  const tabId = await windowFixture(app, id).until("Little page loaded", (s) => {
    const tab = s.tabIds[0];
    return s.tabs[tab]?.title === "Little popup page" && !s.live[tab]?.isLoading && tab;
  });
  const number = await until("Little native window", async () =>
    (await app.snapshot()).chromeWindows.find((w) => !before.includes(w.window) && w.visible)?.window);
  await ext.run("fakeActiveClicks", {}, id);
  return { id, tabId, number };
};
try {
  app = await launch(resolve(appPath), {
    data: join(scratch, "data"), fresh: true, onboarded: true, probe: true,
    session: session({ windows: [{ id: "main", frame: [80, 80, 900, 640], activeTabIds: { default: "main-tab" } }], tabs: [{ id: "main-tab", url: `${url}/main`, title: "Little popup page" }], settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false, searchSuggestions: false, tabLayout: "top" } }),
  });
  await app.waitForSnapshot({ windowId: "main" }, (s) => s.windows.some((w) => w.id === "main"));
  ext = extensionsProbe(app, "main");
  await rep.check("fixture", async () => {
    const directory = join(app.probeData ?? app.data, "extension");
    cpSync(fixturePath, directory, { recursive: true });
    const installed = await ext.install(directory);
    extensionId = installed.id;
    assert.ok(extensionId, JSON.stringify(installed));
    await ext.refresh();
    little = await createLittle();
    return little;
  });
  await rep.check("matched-native-frames-and-hit", async () => {
    const main = await open("main", "main-tab");
    await capture("main", "main-popup", main);
    await ext.run("extensionClose");
    await closed("main");
    const info = await open(little.id, little.tabId);
    assert.ok(Math.abs(info.anchor[0] - (info.window[0] - 34)) <= 0.5);
    assert.deepEqual(info.anchor.slice(1), [5, 28, 28]);
    const [x, y, width, height] = info.frame;
    assert.ok(x >= 8 && y >= 8 && x + width <= info.window[0] - 7.5 && y + height <= info.window[1] - 7.5);
    const hit = String(await ext.hit(little.id, x + 20, y + 12));
    assert.ok(hit.includes("RenderWidgetHostViewCocoa"), hit);
    await capture(little.id, "little-popup", info);
    const page = await app.page(`${extensionId}/popup.html`);
    try {
      await click(little.id, x + 20, y + 12);
      assert.equal(await page.eval("document.body.dataset.pressed"), "yes");
    } finally { page.close(); }
    return { main: main.frame, little: info.frame, hit };
  });
  await rep.check("live-window-resize-keeps-the-anchor", async () => {
    const samples = [];
    const resize = (x, y) => app.probe("strip.fixture", { windowId: little.id, action: "resize", item: "", x, y });
    const original = await popup(little.id);
    let before;
    try {
      await resize(original.window[0] - 100, original.window[1] - 60);
      before = await until("smaller Little window", async () => {
        const info = await popup(little.id);
        return info.frame && info.window[0] === original.window[0] - 100 && info.window[1] === original.window[1] - 60 && info;
      });
      await resize(...original.window);
      const resized = await until("native popup follows resized Little window", async () => {
        const info = await popup(little.id);
        samples.push(info);
        if (!info.frame || Math.abs(info.window[0] - before.window[0] - 100) > 0.5 || Math.abs(info.window[1] - before.window[1] - 60) > 0.5) return null;
        const [x, y, width, height] = info.frame;
        const [ax, ay, aw, ah] = info.anchor;
        const expectedX = Math.max(8, Math.min(ax + aw - width, info.window[0] - 8 - width));
        const expectedY = Math.max(8, Math.min(ay + ah + 6, info.window[1] - 8 - height));
        if (Math.abs(ax - info.window[0] + 34) > 0.5 || Math.abs(x - expectedX) > 0.5 || Math.abs(y - expectedY) > 0.5) return null;
        assert.deepEqual(info.frame.slice(2), before.frame.slice(2));
        assert.deepEqual(info.anchor.slice(1), [5, 28, 28]);
        return info;
      });
      await capture(little.id, "little-popup-resized", resized);
      return { before: before.window, resized: resized.window, rightInset: resized.window[0] - resized.frame[0] - resized.frame[2] };
    } finally {
      writeFileSync(join(scratch, "little-popup-resize-samples.json"), JSON.stringify({ original, before, samples }, null, 2));
      await resize(...original.window);
      await until("Little window restored", async () => Math.abs((await popup(little.id)).window[0] - original.window[0]) <= 0.5);
    }
  });
  await rep.check("size-and-page-dismissal", async () => {
    const page = await app.page(`${extensionId}/popup.html`);
    try {
      const initial = await popup(little.id);
      assert.ok(initial.window[0] >= 437 && initial.window[1] >= 247, JSON.stringify(initial));
      const resize = async (fixture, width, height) => {
        const extent = await page.call((w, h) => {
          const body = document.body;
          body.style.width = w + "px";
          body.style.height = h + "px";
          return [body.scrollWidth, body.scrollHeight];
        }, [width, height]);
        if (fixture === "empty" || width === 420) assert.deepEqual(extent, [width, height]);
        const [expectedWidth, expectedHeight] = extent;
        let last;
        try {
          await until(`${fixture} popup follows preferred size ${width}x${height}`, async () => {
            last = await popup(little.id);
            return last.frame && Math.abs(last.frame[2] - expectedWidth - 1) <= 0.5 && Math.abs(last.frame[3] - expectedHeight - 1) <= 0.5;
          });
        } finally {
          rep.log("popup size", { fixture, width, height, extent, last });
        }
        assert.equal(last.browserId, initial.browserId);
      };
      for (const fixture of ["current", "press-only", "empty"]) {
        if (fixture === "press-only") await page.eval("document.getElementById('ask').remove(); document.querySelector('output').remove()");
        if (fixture === "empty") await page.eval("document.body.replaceChildren()");
        await resize(fixture, 420, 230);
        await resize(fixture, 60, 30);
      }
    } finally { page.close(); }
    await click(little.id, 150, 300);
    await closed(little.id);
    assert.equal((await popup(little.id)).focusedTabId, little.tabId);
    return true;
  }, { onFail: async () => {
    const remaining = await popup(little.id);
    rep.log("after size failure", remaining);
    if (remaining.frame) await ext.run("extensionClose", {}, little.id);
  } });
  await rep.check("toggle-and-navigation", async () => {
    await closed(little.id);
    await open(little.id, little.tabId);
    await ext.open(little.id, little.tabId, extensionId);
    await closed(little.id);
    await open(little.id, little.tabId);
    const host = windowFixture(app, little.id);
    await host.navigate(little.tabId, `${url}/navigated`);
    await closed(little.id);
    await host.until("navigated Little page", (view) => !view.live[little.tabId]?.isLoading);
    return true;
  });
  await rep.check("escape-keeps-little-open", async () => {
    await open(little.id, little.tabId);
    const page = await app.page(`${extensionId}/popup.html`);
    try {
      for (const type of ["rawKeyDown", "keyUp"]) await page.send("Input.dispatchKeyEvent", { type, key: "Escape", code: "Escape", windowsVirtualKeyCode: 27, nativeVirtualKeyCode: 53 }).catch(() => null);
    } finally { page.close(); }
    await closed(little.id);
    assert.ok((await state()).windows[little.id]);
    return true;
  });
  await rep.check("another-window-dismisses-popup", async () => {
    await open("main", "main-tab");
    await click(little.id, 150, 300);
    await closed("main");
    return true;
  });
  await rep.check("popup-permission-scrim", async () => {
    const initial = await open(little.id, little.tabId);
    const page = await app.page(`${extensionId}/popup.html`);
    try {
      await page.eval("chrome.permissions.request({permissions:['bookmarks']}).then(answer => document.querySelector('output').value = String(answer)); true", { userGesture: true });
      const sheet = await until("popup permission sheet", async () => {
        const snapshot = await app.snapshot({ fields: ["windows.sheet"] });
        const value = snapshot.windows.find((w) => w.id === little.id)?.sheet;
        return value?.kind === "install" && value.focusInSheet && value;
      });
      const [x, y, , height] = sheet.scrim;
      assert.ok(x + 12 < sheet.card[0] || y + height - 12 > sheet.card[1] + sheet.card[3]);
      await sleep(650);
      await click(little.id, x + 12, y + height - 12);
      await until("permission declined in focused popup", () => page.eval("document.hasFocus() && document.querySelector('output').value === 'false'"));
      assert.equal((await popup(little.id)).browserId, initial.browserId);
      return true;
    } finally {
      page.close();
      if ((await popup(little.id)).frame) await ext.run("extensionClose", {}, little.id);
      await closed(little.id);
    }
  });
  await rep.check("popup-confirm-and-focus", async () => {
    const initial = await open(little.id, little.tabId);
    const page = await app.page(`${extensionId}/popup.html`);
    const alertSheets = (mode) => ext.run("engineFixture", { method: "devWindow", arguments: [little.number, `alertSheets:${mode}`] });
    try {
      assert.equal((await alertSheets(1)).value, "1");
      await page.send("Page.enable");
      await until("popup starts focused", async () => (await popup(little.id)).windowKey && await page.eval("document.hasFocus()"));
      for (const accept of [true, false]) {
        let dialog;
        const stop = page.on("Page.javascriptDialogOpening", (event) => { dialog = event; });
        try {
          await page.eval("setTimeout(() => document.getElementById('ask').click(), 0); true", { userGesture: true });
          await until("popup confirm opens", () => dialog);
          assert.equal(dialog.type, "confirm");
          assert.equal(dialog.message, "Keep this popup?");
          assert.equal(dialog.hasBrowserHandler, true);
          await until("confirm takes key status", async () => {
            const info = await popup(little.id);
            assert.equal(info.browserId, initial.browserId, "popup closed while awaiting the answer");
            return info.windowKey === false;
          });
          assert.equal((await popup(little.id)).browserId, initial.browserId);
          await page.send("Page.handleJavaScriptDialog", { accept });
          dialog = null;
          await until("answer and focus in the original popup", async () =>
            (await popup(little.id)).windowKey && await page.eval("document.hasFocus()") &&
            await page.eval("document.querySelector('output').value") === String(accept));
          assert.equal((await popup(little.id)).browserId, initial.browserId);
        } finally {
          stop();
          if (dialog) await page.send("Page.handleJavaScriptDialog", { accept: false }).catch(() => {});
        }
      }
      return true;
    } finally {
      page.close();
      await alertSheets(0);
      if ((await popup(little.id)).frame) await ext.run("extensionClose", {}, little.id);
      await closed(little.id);
    }
  });
  await rep.check("inactive-api-refused", async () => {
    await app.probe("window.closeDriver", { action: "event", number: little.number, event: "fakeAppActive:0" });
    try {
      await ext.open(little.id, little.tabId, extensionId, true);
      assert.equal((await popup(little.id)).extensionId, null);
      await closed(little.id);
      await open(little.id, little.tabId);
      await ext.run("extensionClose", {}, little.id);
      await closed(little.id);
    } finally { await app.probe("window.closeDriver", { action: "event", number: little.number, event: "fakeAppActive:1" }); }
    return true;
  });
  await rep.check("bar-first-click-dismisses-then-expands-the-source", async () => {
    const info = await open(little.id, little.tabId);
    await click(little.id, info.window[0] - 20, 19);
    await closed(little.id);
    assert.ok((await state()).windows[little.id], "the first chrome click should only dismiss the popup");
    await click(little.id, info.window[0] - 20, 19);
    await until("Open in Solara moves the source", async () => {
      const s = await state();
      return !s.windows[little.id] && s.tabs[little.tabId]?.windowId === "main";
    });
    return true;
  });
  await rep.check("closing-source-tab-releases-popup", async () => {
    const main = windowFixture(app, "main");
    const tabId = await main.open({ url: `${url}/temporary` });
    await main.until("source tab loaded", (s) => s.active === tabId && s.tabs[tabId]?.title === "Little popup page" && !s.live[tabId]?.isLoading);
    await open("main", tabId);
    await app.probe("page.driver", { action: "closeTab", windowId: "main", tabId });
    await main.until("source tab closed", (s) => !s.tabs[tabId]);
    await closed("main");
    return true;
  });
  await rep.check("closing-little-releases-popup", async () => {
    little = await createLittle();
    await open(little.id, little.tabId);
    await windowFixture(app, little.id).command("closeWindow");
    await closed(little.id);
    return true;
  });
} finally {
  if (app) await app.quit();
  await new Promise((done) => server.close(done));
}
process.exitCode = rep.summary() ? 0 : 1;
