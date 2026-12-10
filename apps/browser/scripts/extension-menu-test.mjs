import assert from "node:assert/strict";
import { mkdirSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { extensionsProbe } from "../../../scripts/lib/extensions-probe.mjs";
import { pageProbe } from "../../../scripts/lib/page-probe.mjs";

const [appArg, scratchArg] = process.argv.slice(2);
if (!appArg || !scratchArg || resolve(appArg).startsWith("/Applications/")) throw new Error("usage: node extension-menu-test.mjs <Debug app> <scratch>");
const scratch = resolve(scratchArg);
mkdirSync(scratch, { recursive: true });
const rep = reporter(join(scratch, "extension-menu-test.log"), { name: "extension-menu-test" });
const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1200, 800], activeTabIds: { default: "a" } }],
  tabs: [{ id: "a", url: "about:blank", title: "Blank" }],
  settings: { tabLayout: "top", addressBar: "toolbar", searchSuggestions: false, warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
});
let app;
let extensions;
const installed = [];
const until = async (name, read, accept = Boolean, timeout = 8000) => {
  const deadline = Date.now() + timeout;
  let last;
  while (Date.now() < deadline) {
    if (!app.alive) throw new Error(`${name}: app exited`);
    try { last = await read(); }
    catch (error) {
      if (error.code !== "notReady") throw error;
      last = null;
    }
    if (accept(last)) return last;
    await sleep(80);
  }
  throw new Error(`${name}: timed out ${JSON.stringify(last)}`);
};
const rows = (value) => value.items.map((row) => row.separator ? "separator" : `${row.id}:${row.title}:${row.enabled}`);
const item = async (id) => (await extensions.catalog()).items.find((extension) => extension.id === id);
const point = (button) => {
  const [x, y, w, h] = button.frame;
  return { x: Math.round(x + w / 2), y: Math.round(y + h / 2) };
};
const context = async (id, choice = null) => {
  const at = await until(`native extension hit target ext:${id}`, async () => {
    const button = (await extensions.toolbar("a")).extensions.find((item) => item.id === `ext:${id}`);
    if (!button) return null;
    const position = point(button);
    return /ToolbarButtonView/.test(await extensions.hit("w1", position.x, position.y)) ? position : null;
  });
  const model = await extensions.menu("right", choice, at);
  assert.equal(model.accepted, choice !== "name", `native menu accepts ${choice}`);
  return model;
};
try {
  app = await launch(resolve(appArg), { data: join(scratch, "data"), fresh: true, session: fixture, onboarded: true,
    env: process.env.SOLARA_EXTENSION_ACTION_POLL ? { SOLARA_EXTENSION_ACTION_POLL: process.env.SOLARA_EXTENSION_ACTION_POLL } : {},
  });
  const pages = pageProbe(app);
  await pages.waitForWindows("w1");
  extensions = extensionsProbe(app, "w1");
  await extensions.run("fakeActiveClicks");
  for (let index = 0; index < 4; index++) {
    const directory = join(app.data, `fixture-${index}`);
    mkdirSync(directory, { recursive: true });
    writeFileSync(join(directory, "manifest.json"), JSON.stringify({ manifest_version: 3, name: `Menu Fixture ${index}`, version: "1.0", action: { default_popup: "popup.html" }, options_page: "options.html", side_panel: { default_path: "panel.html" }, permissions: ["sidePanel"] }));
    for (const name of ["popup", "options", "panel"]) writeFileSync(join(directory, `${name}.html`), `<title>${name}</title><body style="margin:0;width:180px;height:80px">${name}</body>`);
    const result = await extensions.install(directory);
    assert.ok(result?.id && !result.error, JSON.stringify(result));
    installed.push(result.id);
  }
  await extensions.refresh();
  for (const id of installed) await extensions.pin(id);
  const catalog = await extensions.catalog();
  assert.equal(catalog.native, true, "native catalog owns the workspace");
  if (process.env.SOLARA_EXTENSION_ACTION_POLL === "on") assert.equal(catalog.polling, true, "polling override is native");
  const id = installed[0];
  await rep.check("popup-without-js-lifetime", async () => {
    await extensions.open("w1", "a", id);
    const opened = await until("native popup", () => extensions.popup("w1"), (value) => value?.extensionId === id && value?.frame?.[2] > 100);
    await extensions.run("dismissPopupNavigation");
    await until("native navigation dismissal", () => extensions.popup("w1"), (value) => !value?.frame && value?.liveViews === 0);
    return { tabId: opened.tabId, extensionId: opened.extensionId };
  });
  await rep.check("native-context-model", async () => {
    const model = await context(id);
    assert.deepEqual(model.items.map((item) => item.separator ? "separator" : item.id), ["name", "separator", "options", "sidePanel", "pin", "enable", "separator", "remove", "manage"]);
    assert.equal(model.items[0].enabled, false);
    assert.equal(model.items.find((item) => item.id === "pin").title, "Unpin from Toolbar");
    assert.equal(model.items.find((item) => item.id === "pin").image, true);
    const shot = join(scratch, "native-extension-toolbar.png");
    await extensions.capture("w1", shot);
    return { rows: rows(model), capture: shot };
  });
  await rep.check("disabled-native-choice-refused", async () => {
    const model = await context(id, "name");
    assert.equal(model.accepted, false);
    return { accepted: model.accepted };
  });
  await rep.check("context-unpin-and-repin", async () => {
    await context(id, "pin");
    await until("unpinned", async () => (await item(id))?.pinned === false);
    assert.equal((await extensions.menu("command", "pin", { id })).accepted, true);
    await until("repinned", async () => (await item(id))?.pinned === true);
    return { pinned: true };
  });
  await rep.check("context-side-panel-toggle", async () => {
    await context(id, "sidePanel");
    await until("side panel", async () => (await extensions.run("extensionSidePanel")).extensionId === id);
    await app.waitForSnapshot({ windowId: "w1", fields: ["windows.sidePanel"] }, ({ windows }) => {
      const panel = windows[0]?.sidePanel;
      return panel?.moving === false && panel.card?.visible === true
        && panel.pages.some((page) => page.extensionId === id && page.visible);
    });
    const model = await context(id, "sidePanel");
    assert.equal(model.items.find((item) => item.id === "sidePanel").title, "Close Side Panel");
    await until("side panel closed", async () => !(await extensions.run("extensionSidePanel")).extensionId);
    return { toggled: true };
  });
  await rep.check("context-options", async () => {
    await context(id, "options");
    const opened = await until("options tab", async () => {
      const workspace = await app.probe("settings.workspace", { action: "state" });
      return Object.values(workspace.tabs).find((tab) =>
        tab.windowId === "w1" && tab.url === `chrome-extension://${id}/options.html`)?.id;
    });
    await pages.closeTab("w1", opened);
    await pages.activate("w1", "a");
    return { opened };
  });
  await rep.check("context-enable-toggle", async () => {
    await context(id, "enable");
    await until("disabled extension", async () => (await item(id))?.enabled === false);
    const model = await extensions.menu("command", "enable", { id });
    assert.equal(model.items.find((item) => item.id === "enable").title, "Turn On");
    await until("enabled extension", async () => (await item(id))?.enabled === true);
    return { enabled: true };
  });
  await rep.check("native-overflow-menu-and-pin-sheet", async () => {
    await extensions.run("extensionSidebarLayout");
    const overflowButton = async () => {
      const sidebar = await extensions.run("extensionSidebar");
      const overflow = sidebar?.["field.sample"]?.buttons?.find((item) => item.id === "ext-overflow");
      if (!overflow) return null;
      const [fx, fy] = sidebar.field;
      const [bx, by, bw, bh] = overflow.frame;
      const frame = [sidebar.frame[0] + fx + bx, sidebar.frame[1] + fy + by, bw, bh];
      const hit = await extensions.hit("w1", Math.round(frame[0] + bw / 2), Math.round(frame[1] + bh / 2));
      return /ToolbarButtonView/.test(hit) ? { frame } : null;
    };
    const settleDeadline = Date.now() + 8000;
    let button = await overflowButton();
    while (!button && Date.now() < settleDeadline) {
      await new Promise((done) => setTimeout(done, 100));
      button = await overflowButton();
    }
    assert.ok(button, "sidebar overflow button settles under its sampled frame");
    const capture = join(scratch, "sidebar-address-overflow.png");
    await extensions.capture("w1", capture, "sidebarAddress");
    const at = point(button);
    const model = await extensions.menu("left", null, at);
    assert.deepEqual(model.items.filter((item) => item.id?.startsWith("open:")).map((item) => item.id).sort(), installed.map((value) => `open:${value}`).sort());
    assert.deepEqual(model.items.slice(-3).map((item) => item.id), ["pin", "manage", "add"]);
    assert.equal((await extensions.menu("left", "pin", at)).accepted, true);
    const deadline = Date.now() + 8000;
    let sheet;
    while (Date.now() < deadline) {
      const state = await app.snapshot({ fields: ["windows.sheet"] });
      sheet = state.windows.find((window) => window.id === "w1")?.sheet;
      if (sheet?.kind === "pins") break;
      await sleep(80);
    }
    assert.equal(sheet?.kind, "pins");
    await extensions.run("extensionDismiss");
    return { rows: rows(model), point: button.frame, capture };
  });
  await rep.check("native-snapshot-consistent", async () => {
    const state = await app.snapshot();
    assert.equal(state.consistent, true);
    writeFileSync(join(scratch, "native-snapshot.json"), JSON.stringify(state, null, 2));
    return { consistent: true, windows: state.windows.length };
  });
} finally {
  if (app) {
    await extensions?.run("extensionDismiss").catch(() => null);
    await extensions?.run("extensionClose").catch(() => null);
    for (const id of installed) await extensions.uninstall(id).catch(() => null);
    await app.quit();
  }
}
process.exitCode = rep.summary() ? 0 : 1;
