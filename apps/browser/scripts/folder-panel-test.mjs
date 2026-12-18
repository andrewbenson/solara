#!/usr/bin/env node
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { assertSidebarPosition, sidebarPositionSpecified, sidebarSession } from "./sidebar-position-test.mjs";

const args = process.argv.slice(2);
const appArg = args.find((arg) => !arg.startsWith("--"));
if (!appArg) {
  console.error("usage: node folder-panel-test.mjs <Debug Solara.app> [--keep-data] [--safe-mode]");
  process.exit(2);
}
const keep = args.includes("--keep-data");
const safeMode = args.includes("--safe-mode");
const suite = `solara-folder-panel-test-${process.pid}-${Date.now()}`;
const scratch = mkdtempSync(join(tmpdir(), "ac-folder-panel-"));
const data = join(scratch, "data");
const rep = reporter(join(scratch, "folder-panel-test.log"), { name: "folder-panel-test" });
const rowNames = ["FolderPanelRow#0", "FolderPanelRow#1", "FolderPanelRow#2"];
const near = (actual, expected, label) => assert.ok(Math.abs(actual - expected) <= 0.5,
  `${label}: expected ${expected}, got ${actual}`);

let app;
try {
  app = await launch(resolve(appArg), {
    data, probe: true, onboarded: true,
    ...(sidebarPositionSpecified ? { session: session(sidebarSession({})) } : {}),
    env: {
      SOLARA_REACT_NATIVE: "0",
      ...(safeMode ? { SOLARA_LAUNCH_SWITCHES_DEFAULTS: suite, SOLARA_LAUNCH_SWITCHES_OPTION: "1" } : {}),
    },
  });
  const ready = await app.waitForSnapshot({}, ({ windows }) => windows.some(({ kind, visible }) => kind === "browser" && visible));
  const windowId = ready.windows.find(({ kind, visible }) => kind === "browser" && visible).id;
  const driver = (action, args = {}) => app.probe("sidebar.driver", { action, windowId, ...args });
  const refusal = () => app.probe("workspace.refusalSnapshot", { windowId });
  const click = async (x, y) => {
    const { result } = await driver("mouse", { event: "down", count: 1, x, y });
    await sleep(60);
    await driver("mouse", { event: "up", count: 1, x, y });
    assert.ok(result, `the window receives the click at ${x},${y}`);
    return result;
  };
  const point = (frame, offset = 0) => ({ x: frame.x + frame.width / 2, y: frame.y + frame.height / 2 + offset });
  const clickAt = ({ x, y }) => click(x, y);
  const view = (state) => state.windows.find(({ id }) => id === windowId);
  const awaitPanel = (accept, options = {}) => app.waitForSnapshot({ windowId, ...options }, (state) => {
    const window = view(state);
    return window && accept(window);
  });
  if (safeMode) {
    const launchState = await app.probe("storeUnavailable.state");
    assert.equal(launchState.safeMode, true);
    assert.equal(launchState.safeModeReason, "option");
  }
  await assertSidebarPosition(app, windowId);
  await driver("simulateActiveClicks");
  const make = async (batch) => {
    const fixture = await driver("folderFixture", { batch });
    const { folderId } = fixture;
    assert.ok(folderId, `the ${batch} folder was created`);
    assert.equal(fixture.ids.length, 3);
    await app.waitForSnapshot({ windowId }, ({ tabs }) => fixture.ids.every((id) =>
      tabs.some((tab) => tab.id === id && tab.pinned && tab.tileFolderId === folderId)));
    return fixture;
  };
  const clickTile = async (id) => {
    const deadline = Date.now() + 5000;
    let frame;
    do {
      ({ frame } = await app.probe("sidebar.row", { windowId, id }, { timeout: 1000 }));
      if (frame?.width > 0 && frame.height > 0) break;
      await sleep(100);
    } while (Date.now() < deadline);
    assert.ok(frame?.width > 0 && frame.height > 0, `folder ${id} has a visible tile`);
    const window = view(await app.snapshot({ windowId }));
    await clickAt(point(frame, window.frame.height - window.contentFrame.height));
    return frame;
  };

  await rep.check("the native folder tile opens and closes, and frozen workspace clicks are refused", async () => {
    const first = await make("first");
    const open = async () => {
      const tile = await clickTile(first.folderId);
      const state = await awaitPanel((window) => window.folderPanel?.folderId === first.folderId &&
        window.folderPanel.visible && window.folderPanel.rows.length === 3 && window.sidebarDrag?.folderPanel &&
        ["SidebarFolderPanelView", ...rowNames].every((name) => window.viewFrames[name]?.found),
      { tabDrag: true, viewFrames: ["SidebarFolderPanelView", ...rowNames] });
      return { ...view(state), tile };
    };
    const close = (selected) => awaitPanel((window) => !window.folderPanel?.visible &&
      (selected === undefined || window.selectedTabId === selected));

    const opened = await open();
    const { folderPanel, tile } = opened;
    const card = opened.sidebarDrag.folderPanel;
    const sidebar = opened.viewFrames.SidebarFolderPanelView;
    const titlebar = opened.frame.height - opened.contentFrame.height;
    assert.ok(Number.isFinite(titlebar));
    assert.ok(sidebar.width > 12 && card.w > 0 && card.h > 0, "native sidebar and card are visible");
    near(card.x, sidebar.x + 6, "card is inset 6 pt from the sidebar");
    near(card.y, tile.y + tile.height + 6, "card is 6 pt below the folder tile");
    near(card.w, sidebar.width - 12, "card is inset 6 pt on each side");
    for (const [index, [x, y, width, height]] of folderPanel.rows.entries()) {
      const measured = opened.viewFrames[rowNames[index]];
      for (const [actual, expected, label] of [
        [x, measured.x, "x"], [y, measured.y - titlebar, "y"], [width, measured.width, "width"], [height, measured.height, "height"],
      ]) near(actual, expected, `row ${index} measured ${label}`);
      near(x, card.x + 6.5, `row ${index} leading inset`);
      near(width, card.w - 13, `row ${index} width`);
      near(height, 34, `row ${index} height`);
      assert.ok(x >= card.x - 0.5 && y >= card.y - 0.5 && x + width <= card.x + card.w + 0.5 &&
        y + height <= card.y + card.h + 0.5, `row ${index} stays inside the card`);
      if (index > 0) near(y - folderPanel.rows[index - 1][1], 37, `row ${index} pitch`);
      if (index === 2) near(card.y + card.h - y - height, 9.5, "last row bottom inset");
    }
    const target = point(opened.viewFrames[rowNames[1]]);
    const firstMouse = await driver("firstMouse", target);
    assert.match(firstMouse.result, /^1 (SolaraUI\.)?FolderPanelRow\b/, "a row takes the first click in a background window");
    await clickAt(target);
    await close(first.ids[1]);

    await open();
    assert.match(await click(800, 500), /RenderWidgetHostViewCocoa/, "the outside click reaches the page");
    await close();
    await open();
    await clickTile(first.folderId);
    await close();
    await open();
    await app.probe("input.key", { windowId, key: "\u001b", keyCode: 53, modifiers: [], send: true });
    await close();

    const second = await make("second");
    assert.notEqual(second.folderId, first.folderId);
    await open();
    assert.equal((await refusal()).frozen, false);
    assert.equal((await app.probe("workspace.freeze", { windowId })).frozen, true);
    await close();
    const frozen = await refusal();
    await clickTile(second.folderId);
    await sleep(700);
    await close();
    assert.deepEqual(await refusal(), frozen, "the refused click leaves the frozen workspace unchanged");
    assert.match(app.output(), /\[sidebar\] folder refused:/, "the frozen folder click logs a refusal");
  });
} finally {
  await app?.quit();
  if (safeMode) try { execFileSync("defaults", ["delete", suite], { stdio: "ignore" }); } catch {}
  if (!keep) rmSync(data, { recursive: true, force: true });
}
process.exitCode = rep.summary() ? 0 : 1;
