import assert from "node:assert/strict";
import { sidebarSession, assertSidebarPosition } from "./sidebar-position-test.mjs";
import { validateSidebarRealization, validateWindowContract } from "./perf/native-work.mjs";
import { isDeepStrictEqual } from "node:util";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, screenLocked, screenLockedPending, session, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error("usage: node sidebar-bulk-test.mjs <Debug Solara.app> [--port=<DevTools port>] [--keep-data]\n\nMany tabs duplicated, opened or closed at once leave the sidebar's rows at an even pitch, in store order, with no slide left part way and the row under the pointer the one hovered (pending while the screen is locked, when the window shell's display link doesn't resolve the pointer).");
  process.exit(2);
}
const appPath = resolve(appArg);
const port = args.find((a) => a.startsWith("--port="))?.slice(7);
const keep = args.includes("--keep-data");
if (keep) process.env.AC_KEEP_DATA = "1";
const scratch = mkdtempSync(join(tmpdir(), "ac-sidebar-bulk-"));
const data = join(scratch, "data");
const rep = reporter(join(scratch, "sidebar-bulk-test.log"), { name: "sidebar-bulk-test" });
const ids = Array.from({ length: 15 }, (_, i) => `t${i}`);
const fixture = session(sidebarSession({
  windows: [{ id: "w1", frame: [80, 80, 1200, 800], tabIds: ids, activeTabIds: { default: "t0" } }],
  tabs: ids.map((id) => ({ id, url: `https://example.com/?${id}`, title: `Tab ${id}` })),
}));

let app = null;
try {
  app = await launch(appPath, { data, port, session: fixture, onboarded: true, probe: true, ready: false });
  rep.log(`instance: pid ${app.pid}, DevTools port ${app.port}, data ${data}`);
  await assertSidebarPosition(app);
  const windowId = "w1";
  const probe = (action, args = {}) => app.probe("sidebar.driver", { action, windowId, ...args });
  const pointer = (x, y) => probe("pointer", { x, y });
  const locked = screenLocked();
  let startupLayout;
  let stableSince;
  const first = await app.waitForSnapshot({ windowId, fields: ["windows.shell"] }, ({ windows }) => {
    const contract = windows[0]?.shell?.contract;
    const selected = contract?.pageIdentities.find((page) => page.tabId === "t0");
    if (!selected) return false;
    const layout = { bounds: contract.bounds, selected };
    if (!isDeepStrictEqual(layout, startupLayout)) {
      startupLayout = layout;
      stableSince = performance.now();
    }
    return performance.now() - stableSince >= 1000;
  }, { timeout: 15000 });
  const initialContract = validateWindowContract(first.windows[0].shell.contract);
  assert.equal(initialContract.hostCounts.sidebar, 1, "one native sidebar host");
  const checkRealization = async (tabIds, overflowing) => {
    const { pages } = await probe("realization");
    assert.ok(pages.length);
    for (const page of pages) validateSidebarRealization(page.realization);
    const logical = pages.flatMap((page) => page.realization.logical).filter((row) => row.key.startsWith("t:"));
    assert.deepEqual(logical.map((row) => row.key.slice(2)), tabIds, "the sidebar includes every fixture tab in order");
    const bound = pages.flatMap((page) => page.realization.bound).filter((row) => row.key.startsWith("t:"));
    assert.ok(bound.length > 0 && (!overflowing || bound.length < tabIds.length), "the sidebar binds visible rows and recycles offscreen rows");
  };
  await checkRealization(ids, false);
  const settled = async (what) => {
    await sleep(1200);
    const { list, rows, motion } = await probe("motion");
    const moving = motion.rows.filter((row) => !row.box &&
      (!Number.isFinite(row.shownY) || !Number.isFinite(row.y) || row.shownY !== row.y || row.alpha !== 1 || row.retired));
    const clipped = motion.rows.filter((row) => !row.box && row.clip !== null);
    assert.deepEqual(moving.map(({ key }) => key), [], `${what}: rows left part way through their slide`);
    assert.deepEqual(clipped.map(({ key }) => key), [], `${what}: rows left clipped`);
    const native = await app.waitForSnapshot({ windowId }, (state) => isDeepStrictEqual(state.windows[0]?.tabIds, list));
    const contract = validateWindowContract(native.windows[0].shell.contract);
    assert.equal(contract.hostCounts.sidebar, 1, "bulk changes retain one native sidebar host");
    assert.deepEqual(contract.bounds, initialContract.bounds, "bulk changes preserve shell bounds");
    const selectedPage = initialContract.pageIdentities.find((page) => page.tabId === "t0");
    assert.ok(selectedPage, "selected pooled page identity is present");
    assert.deepEqual(contract.pageIdentities.find((page) => page.tabId === "t0"), selectedPage, "bulk changes preserve the selected pooled page identity");
    await checkRealization(list, contract.nativeLayout || what === "open");
    assert.deepEqual(native.windows[0].tabIds, list, `${what}: native store order differs from the measured rows`);
    assert.deepEqual(native.tabs.map((tab) => tab.id).sort(), [...list].sort(), `${what}: native tab IDs differ from the measured row order`);
    const shown = rows.filter((r) => r.f);
    const placed = [...shown].sort((a, b) => a.f.y - b.f.y);
    assert.deepEqual(placed.map((r) => r.id), shown.map((r) => r.id), `${what}: rows out of store order`);
    for (let i = 1; i < placed.length; i++) {
      const pitch = placed[i].f.y - placed[i - 1].f.y;
      assert.ok(Math.abs(pitch - 37) < 0.6, `${what}: ${placed[i - 1].id} -> ${placed[i].id} is ${pitch} apart, not 37`);
    }
    const visible = placed.filter((r) => r.f.y > 40 && r.f.y + r.f.height < 700);
    if (locked) {
      rep.record(`${what}: the row under the pointer is the one hovered`, { skip: screenLockedPending });
      rep.log(`${what}: ${list.length} rows`);
      return;
    }
    for (const row of [visible[1], visible[Math.floor(visible.length / 2)], visible.at(-2)]) {
      await pointer(700, 500);
      await sleep(300);
      await pointer(row.f.x + 40, row.f.y + row.f.height / 2);
      await sleep(800);
      const { windows } = await app.snapshot({ windowId, fields: ["windows.hoverCard"] });
      const hovered = windows[0]?.hoverCard?.target;
      assert.equal(hovered, row.id, `${what}: the pointer over ${row.id} hovers ${hovered}`);
    }
    await pointer(700, 500);
    rep.log(`${what}: ${list.length} rows`);
  };

  await rep.check("eight tabs duplicated at once settle at an even pitch", async () => {
    await probe("bulk", { operation: "duplicate" });
    await settled("duplicate");
  });
  await rep.check("eight tabs opened at once settle at an even pitch", async () => {
    await probe("bulk", { operation: "open" });
    await settled("open");
  });
  await rep.check("six tabs closed at once settle at an even pitch", async () => {
    await probe("bulk", { operation: "close" });
    await settled("close");
  });
} finally {
  await app?.quit();
  if (!keep) rmSync(data, { recursive: true, force: true });
  else rep.say(`data: ${data}`);
}
process.exit(rep.summary() ? 0 : 1);
