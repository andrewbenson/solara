import assert from "node:assert/strict";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { driverProbe } from "../../../scripts/lib/driver-b-probe.mjs";
import { assertNativeLaunch, launch, session, sleep } from "../../../scripts/lib/instance.mjs";
import { stripTools } from "../../../scripts/lib/workspace-probe.mjs";
import { validateWindowContract } from "./perf/native-work.mjs";

const appPath = process.argv[2];
if (!appPath) throw new Error("usage: node native-layout-test.mjs <Debug app> [--dock]");
const dockOnly = process.argv.includes("--dock");
const nativeLayout = process.env.SOLARA_NATIVE_WINDOW_LAYOUT !== "0";
const scratch = mkdtempSync(join(tmpdir(), "ac-native-layout-"));
const dockURL = "data:text/html," + encodeURIComponent("<title>DockLayout</title>" + "A line of wrapping text. ".repeat(200));
const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [{ id: "a", url: dockOnly ? dockURL : "about:blank", title: "A" }, { id: "b", url: "about:blank", title: "B" }],
  settings: { warnBeforeClosingWindow: false, warnBeforeClosingLastTab: false, sleepInactiveTabs: false,
    ...(dockOnly && { sidebarPosition: process.env.SOLARA_TEST_SIDEBAR_POSITION ?? "left" }) },
});
const app = await launch(resolve(appPath), { data: join(scratch, "data"), session: fixture, onboarded: true, probe: true,
  env: { SOLARA_NATIVE_WINDOW_LAYOUT: nativeLayout ? "1" : "0" } });
const samples = [];
const fixtureAction = (action, args = {}) => app.probe("layout.fixture", { action, ...args });
const layout = (action, args = {}) => fixtureAction(action, { windowId: "w1", ...args });
const pageRows = () => fixtureAction("registrations");
const registrations = async () => (await pageRows()).map(({ tabId, sessionGeneration, registrationGeneration }) =>
  ({ tabId, sessionGeneration, registrationGeneration })).sort((a, b) => a.tabId.localeCompare(b.tabId));
const browserIdentities = async () => (await pageRows()).filter(({ tabId }) => ["a", "b"].includes(tabId))
  .map(({ tabId, ready }) => ({ tabId, browserId: ready?.browserId ?? null })).sort((a, b) => a.tabId.localeCompare(b.tabId));
const read = () => layout("describe");
const splitTabs = () => app.probe("page.inspect", { action: "split", windowId: "w1", tabs: ["a", "b"] });
const separate = () => app.probe("page.inspect", { action: "separate", windowId: "w1" });
const activate = (tabId) => app.probe("window.fixture", { action: "activate", windowId: "w1", tabId });
async function settled(accept = () => true) {
  const end = Date.now() + 10000;
  let shell;
  while (Date.now() < end) {
    assert.ok(app.alive, "instance exited");
    shell = await read().catch((error) => {
      if (!["windowGone", "notReady"].includes(error.code)) throw error;
      return null;
    });
    if (shell?.nativeLayout === nativeLayout && (!nativeLayout || shell.nativeLayoutChrome) && shell.layout?.current && accept(shell.layout)) return shell;
    await sleep(100);
  }
  samples.push(shell);
  throw new Error("window layout did not settle");
}
function verify(shell, baseline) {
  assert.equal(shell.layoutControllerSubscriptions, 1);
  assert.equal(shell.nativeLayoutChrome.childStoreSubscriptions, 0);
  assert.equal(shell.nativeLayoutChrome.stopped, false);
  for (const key of ["sidebarRegistry", "stripRegistry", "peekRegistry"]) assert.equal(shell.nativeLayoutChrome[key], true, key);
  if (baseline) for (const key of ["owner", "column", "dockedStrip", "floatingStrip", "generation"]) assert.equal(shell.nativeLayoutChrome[key], baseline.nativeLayoutChrome[key], key);
  samples.push(shell);
}

async function resizeHandle() {
  const driver = driverProbe(app, "w1");
  const column = (await driver.call("sidebarColumn")).value;
  const [left, top, width, height] = column.chrome.resize;
  const x = column.frame[0] + left + width / 2;
  const y = column.frame[1] + top + height / 2;
  return { driver, x, y, width: column.frame[2] };
}

async function checkResize() {
  const { driver, x, y, width } = await resizeHandle();
  let previous = width;
  let backwards = 0, disagreements = 0;
  for (const [direction, offsets] of [[1, [0, 1, 2, 10, 28, 29]], [-1, [29, 28, 20, 10, 0, 0]]]) {
    for (const [index, offset] of offsets.entries()) {
      const phase = index === 0 ? "down" : index === offsets.length - 1 ? "up" : "dragged";
      await driver.mouse(phase, x + offset, y);
      const { layout, split } = await read();
      const { card, sidebar } = layout.actual;
      const page = split.leaves.a.viewportWindow;
      const toolbar = layout.toolbars.a;
      if ((sidebar[2] - previous) * direction < 0) backwards++;
      if (sidebar[2] !== width + offset || sidebar[2] !== card[0] ||
          [page, toolbar].some(rect => rect[0] !== card[0] || rect[2] !== card[2])) disagreements++;
      previous = sidebar[2];
    }
  }
  assert.deepEqual({ backwards, disagreements }, { backwards: 0, disagreements: 0 });
}

async function checkDock() {
  await settled();
  const page = await app.page("DockLayout");
  try {
    await page.send("Performance.enable");
    await measureDock(page, false);
    await splitTabs();
    await settled(layout => layout.panes.a && layout.panes.b);
    await measureDock(page, true);
  } finally {
    page.close();
  }
}

async function measureDock(page, split) {
  const { strip } = stripTools(app);
  const metrics = async () => Object.fromEntries((await page.send("Performance.getMetrics")).metrics.map(m => [m.name, m.value]));
  for (const addressBar of ["toolbar", "sidebar"]) {
    await layout("settings", { settings: { tabLayout: "sidebar", addressBar } });
    await sleep(700);
    const { sidebarPosition } = (await settled(value => !value.topTabs && value.addressBarInSidebar === (addressBar === "sidebar"))).layout;
    assert.equal(sidebarPosition, fixture.settings.sidebarPosition);
    for (const target of [0, 1]) {
      const before = await fixtureAction("nativeWork");
      const initial = await metrics();
      await strip("traceDock");
      await layout("toggleSidebar");
      await sleep(1000);
      const [, start, ...ticks] = await strip("dock");
      assert.ok(start?.[9] && ticks.length, "expected animated dock samples");
      const gaps = ticks.map(([time], i) => time - (ticks[i - 1] ?? start)[0]);
      const period = gaps.toSorted((a, b) => a - b)[Math.floor(gaps.length / 2)];
      const frames = ticks.map(([time, position], i) => ({
        ms: time - start[0], position, gap: gaps[i], late: gaps[i] > 1.5 * period,
      }));
      const after = await fixtureAction("nativeWork");
      const final = await metrics();
      const report = { addressBar, sidebarPosition, split, target, start: start[1], frames,
        pageLayouts: final.LayoutCount - initial.LayoutCount, pageLayoutMs: 1000 * (final.LayoutDuration - initial.LayoutDuration),
        late: frames.filter(frame => frame.late).length, worstGapMs: Math.max(...gaps),
        layouts: after.layoutApplications - before.layoutApplications, publishes: after.slotPublishes - before.slotPublishes };
      samples.push(report);
      console.log(JSON.stringify(report));
      assert.ok(Number.isFinite(report.pageLayoutMs) && Number.isFinite(report.pageLayouts));
      assert.equal(start[1], 1 - target);
      assert.equal(ticks.at(-1)[9], 0);
      assert.equal(ticks.at(-1)[1], target);
    }
  }
}

async function nativeChecks() {
  const before = await settled();
  verify(before);
  assert.equal(before.nativeLayoutChrome.sidebarRealized, true);
  assert.equal(before.nativeLayoutChrome.dockedStripRealized, false);
  assert.equal(before.nativeLayoutChrome.floatingStripRealized, false);
  const work = await fixtureAction("nativeWork");
  assert.ok(work.groups.filter(group => group.kind.startsWith("strip.")).every(group => group.created === 0 && group.live === 0), "hidden strips create no row trees");
  const snapshot = await app.snapshot({ windowId: "w1", fields: ["windows.shell", "windows.tabIds"] });
  let pages = validateWindowContract(snapshot.windows.find((window) => window.id === "w1").shell.contract).pageIdentities;
  assert.ok(pages.some((page) => page.tabId === "a"));
  await checkResize();
  let pageRegistrations = await registrations();
  assert.ok(pageRegistrations.some((page) => page.tabId === "a" && page.registrationGeneration > 0));
  const { id: splitId } = await splitTabs();
  const splitDeadline = Date.now() + 10000;
  let splitReady = false;
  while (Date.now() < splitDeadline) {
    assert.ok(app.alive, "split creation exited");
    const split = (await read())?.split;
    splitReady = ["a", "b"].every(id => split?.leaves?.[id] && split?.overlays?.[id] && !split.overlays[id].hidden);
    if (splitReady) break;
    await sleep(100);
  }
  assert.equal(splitReady, true, "both split pane slots install");
  const browserDeadline = Date.now() + 10000;
  let splitBrowsers;
  while (Date.now() < browserDeadline) {
    assert.ok(app.alive, "waiting for split browser identities exited");
    splitBrowsers = await browserIdentities();
    if (splitBrowsers.length === 2 && splitBrowsers.every(page => page.browserId !== null)) break;
    await sleep(100);
  }
  assert.ok(splitBrowsers?.length === 2 && splitBrowsers.every(page => page.browserId !== null), "both WebContents are registered");
  const splitRegistrations = await registrations();
  const splitIdentity = await app.snapshot({ windowId: "w1", fields: ["windows.shell"] });
  const splitPages = splitIdentity.windows.find(window => window.id === "w1").shell.contract.pageIdentities;
  assert.deepEqual(splitPages.map(page => page.tabId).sort(), ["a", "b"]);
  assert.deepEqual(splitRegistrations.map(page => page.tabId).sort(), ["a", "b"]);
  assert.deepEqual(splitPages.filter(page => pages.some(initial => initial.tabId === page.tabId)), pages);
  assert.deepEqual(splitRegistrations.filter(page => pageRegistrations.some(initial => initial.tabId === page.tabId)), pageRegistrations);
  for (const sizes of [[0.35, 0.65], [0.6, 0.4], [0.5, 0.5]]) {
    await layout("splitGeometry", { splitId, sizes });
    await sleep(700);
    const shell = await settled();
    verify(shell, before);
    for (const id of ["a", "b"]) {
      assert.equal(shell.split.overlays[id].hidden, false);
      const page = shell.split.leaves[id].window;
      const overlay = shell.split.overlays[id].window;
      assert.ok(page.every((value, index) => Math.abs(value - overlay[index]) <= 0.5), `${id} page and overlay endpoints`);
    }
    assert.deepEqual(await registrations(), splitRegistrations);
    assert.deepEqual(await browserIdentities(), splitBrowsers);
    const sample = await app.snapshot({ windowId: "w1", fields: ["windows.shell"] });
    assert.deepEqual(sample.windows.find(window => window.id === "w1").shell.contract.pageIdentities, splitPages);
  }
  await separate();
  await activate("a");
  await sleep(700);
  assert.deepEqual(await registrations(), splitRegistrations);
  assert.deepEqual(await browserIdentities(), splitBrowsers);
  pages = splitPages;
  pageRegistrations = splitRegistrations;
  assertNativeLaunch(await app.probe("storeUnavailable.state"));
  for (const changes of [{ sidebarIconsOnly: true }, { tabLayout: "top" }, { tabLayout: "sidebar", sidebarIconsOnly: false, addressBar: "sidebar" }, { addressBar: "toolbar" }]) {
    await layout("settings", { settings: changes });
    await sleep(700);
    verify(await settled(), before);
    const next = await app.snapshot({ windowId: "w1", fields: ["windows.shell"] });
    assert.deepEqual(next.windows.find((window) => window.id === "w1").shell.contract.pageIdentities, pages);
  }
  await layout("settings", { settings: { tabLayout: "top" } });
  await layout("toggleSidebar");
  await sleep(700);
  await layout("stripPeek", { visible: true });
  await sleep(400);
  const floating = await settled();
  verify(floating, before);
  assert.equal(floating.nativeLayoutChrome.floatingStripRealized, true);
  await layout("stripPeek", { visible: false });
  await sleep(600);
  await layout("toggleSidebar");
  await layout("settings", { settings: { tabLayout: "sidebar" } });
  await sleep(700);
  verify(await settled(), before);
  assert.deepEqual(await registrations(), pageRegistrations);
  const handle = await resizeHandle();
  await handle.driver.mouse("down", handle.x, handle.y);
  await handle.driver.mouse("dragged", handle.x + 25, handle.y);
  assert.equal((await read()).layout.actual.sidebar[2], handle.width + 25);
  await layout("closeButton");
  await sleep(500);
  assert.equal((await app.probe("workspace.commands", { action: "state" })).windows.w1.keptOnClose, true);
  verify(await settled(), before);
  await layout("reopen");
  await sleep(500);
  verify(await settled(), before);
  await handle.driver.mouse("up", handle.x + 25, handle.y);
  assert.equal((await read()).layout.actual.sidebar[2], handle.width, "closing cancels an unfinished resize");
  const reopened = await fixtureAction("inventory");
  assert.equal(reopened.windows.find((window) => window.id === "w1").visible, true);
  const after = await app.snapshot({ windowId: "w1", fields: ["windows.shell"] });
  assert.deepEqual(after.windows.find((window) => window.id === "w1").shell.contract.pageIdentities, pages);
  assert.deepEqual(await registrations(), pageRegistrations);
  const { id: second } = await layout("create");
  const openedDeadline = Date.now() + 10000;
  let secondWindow;
  while (Date.now() < openedDeadline) {
    assert.ok(app.alive, "opening second window exited");
    const inventory = await fixtureAction("inventory");
    secondWindow = inventory.windows.find(window => window.id === second);
    if (secondWindow) break;
    await sleep(100);
  }
  assert.ok(secondWindow, "second window opens");
  const { generation: secondGeneration } = await layout("generation", { windowId: second });
  assert.ok(secondGeneration > 0);
  await layout("closeButton", { windowId: second });
  const closedDeadline = Date.now() + 10000;
  let ended = false;
  while (Date.now() < closedDeadline) {
    assert.ok(app.alive, "closing second window exited");
    const { present, generation } = await layout("generation", { windowId: second });
    ended = !present && generation === 0;
    if (ended) break;
    await sleep(100);
  }
  assert.equal(ended, true, "actual close retires its owner");
  const closedWork = await fixtureAction("nativeWork");
  assert.equal(closedWork.hosts.some(host => host.windowId === second), false, "closed owner releases its hosts");
  verify(await settled(), before);
  assert.deepEqual(await registrations(), pageRegistrations);
  console.log("PASS native owner/subscriptions, stable chrome and page identities, retained last window");
}

async function legacyChecks() {
  const before = await settled();
  assert.equal(before.layoutControllerSubscriptions, 0);
  assert.match(before.legacyLayoutReason, /disabled|unavailable/);
  assert.equal(before.layout.selectedTabId, "a");
  assert.equal(before.layout.toolbarModes.a, "shown");
  await splitTabs();
  const paired = await settled(layout => layout.panes.a && layout.panes.b);
  assert.deepEqual(Object.keys(paired.layout.panes).sort(), ["a", "b"]);
  await separate();
  await activate("b");
  const after = await settled(layout => layout.selectedTabId === "b" && !layout.panes.a);
  assert.deepEqual(Object.keys(after.layout.panes), ["b"]);
  assert.equal(after.layout.toolbarModes.b, "shown");
  samples.push(before, paired, after);
  console.log("PASS legacy layout override, split and selected toolbar");
}

try {
  if (dockOnly) await checkDock();
  else if (nativeLayout) await nativeChecks();
  else await legacyChecks();
} finally {
  writeFileSync(join(scratch, "samples.json"), JSON.stringify(samples, null, 2));
  await app.quit();
  console.log(`evidence: ${scratch}`);
}
