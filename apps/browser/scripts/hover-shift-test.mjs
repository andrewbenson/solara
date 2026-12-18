import assert from "node:assert/strict";
import { sidebarSession, assertSidebarPosition } from "./sidebar-position-test.mjs";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const [appArg, port] = process.argv.slice(2);
if (!appArg) {
  console.error("usage: node hover-shift-test.mjs <Debug Solara.app> [cdpPort]");
  process.exit(2);
}
const pass = "native";
const scratch = mkdtempSync(join(tmpdir(), "ac-hover-shift-"));
const data = join(scratch, "data");
const rep = reporter(join(scratch, "hover-shift-test.log"), { name: `hover-shift-test ${pass}` });

const ids = ["pin1", "pin2", "a1", "a2", "a3", "b1", "b2", ...Array.from({ length: 12 }, (_, i) => `t${i}`)];
const tab = (id) => {
  const pinned = id.startsWith("pin");
  return { id, url: `https://example.com/?${id}`, title: `Tab ${id} with a title long enough to fade`, pinned,
    pinnedUrl: pinned ? `https://example.com/?${id}` : null };
};

let app;
try {
  app = await launch(resolve(appArg), {
    data, port, probe: true, onboarded: true, files: { "report.pdf": "%PDF-1.4\n" },
    env: { SOLARA_REACT_NATIVE: "0", SOLARA_NATIVE_WINDOW_LAYOUT: "1" },
    session: session(sidebarSession({
      profiles: ["Personal", "Work"],
      windows: [{ id: "w1", tabIds: ids, activeTabIds: { default: "t2" } }],
      tabs: ids.map(tab),
      groups: [
        { id: "open", windowId: "w1", profileId: "default", name: "Open group", color: "gray", collapsed: false, pinned: false, tabIds: ["a1", "a2", "a3"], createdAt: 1 },
        { id: "shut", windowId: "w1", profileId: "default", name: "Shut group", color: "blue", collapsed: true, pinned: false, tabIds: ["b1", "b2"], createdAt: 2 },
      ],
    })),
  });
  await app.waitForSnapshot({ windowId: "w1" }, (state) => state.windows[0]?.shell?.contract?.nativeLayout === true);
  await assertSidebarPosition(app);
  const page = (action, args = {}) => app.probe("page.inspect", { action, windowId: "w1", ...args });
  const layout = (tabLayout) => app.probe("layout.fixture", { action: "settings", windowId: "w1", settings: { tabLayout } });
  const download = (operation) => app.probe("driver.b", { action: "sidebarDownload", windowId: "w1", operation });
  const hoverNative = async (area, expected) => {
    const first = await app.waitForSnapshot({ windowId: "w1", hoverArea: area }, (state) =>
      state.consistent && state.windows[0]?.shell?.contract?.nativeLayout === true &&
      state.windows[0]?.hoverLayout?.targets?.length > 0 && (area !== "sidebar" || Boolean(state.windows[0]?.sidebarShell)));
    const targets = first.windows[0].hoverLayout.targets;
    assert.equal(targets.length, expected, "snapshot and native sweep cover the same number of targets");
    assert.ok(targets.length <= 128, "bounded hover targets");
    if (area === "downloads") assert.ok(first.windows[0].hoverLayout.hosts > 0, "native downloads host is shown");
    let moved = 0;
    for (const target of targets) {
      const before = await app.snapshot({ windowId: "w1", hoverArea: area }, { timeout: 1000 });
      assert.equal(before.consistent, true);
      const input = await app.probe("input.hover", { windowId: "w1", area, target, on: true });
      assert.equal(input.delivered, true);
      try {
        const during = await app.snapshot({ windowId: "w1", hoverArea: area }, { timeout: 1000 });
        assert.equal(during.consistent, true);
        const a = before.windows[0].hoverLayout, b = during.windows[0].hoverLayout;
        const duringFrames = new Map(b.frames.map((frame) => [frame.id, frame]));
        for (const was of a.frames) {
          const now = duringFrames.get(was.id);
          if (!now) continue;
          const wasGeometry = was.frame ?? was.origin, nowGeometry = now.frame ?? now.origin;
          assert.equal(wasGeometry.length, nowGeometry.length);
          const changed = wasGeometry.some((v, j) => Math.abs(v - nowGeometry[j]) > 0.01);
          const labelMakesRoom = area === "downloads" && was.label && was.frame.slice(0, 2).every((v, j) => Math.abs(v - now.frame[j]) <= 0.01) && Math.abs(was.frame[3] - now.frame[3]) <= 0.01 && now.frame[2] < was.frame[2];
          if (changed && !labelMakesRoom) moved++;
        }
      } finally {
        assert.equal((await app.probe("input.hover", { windowId: "w1", area, target, on: false })).delivered, true);
      }
    }
    assert.equal(moved, 0, `${area}: native element frames stay fixed through hover`);
    return moved;
  };
  const pr = (n, extra) => ({ number: n, repo: "solara/app", author: "a", authorAvatar: null, draft: false, headRef: "h" + n, baseRef: "main",
    review: null, mergeable: "mergeable", checks: [], comments: 0, unresolvedThreads: 0, additions: 1, deletions: 1, changedFiles: 1, ...extra });
  const item = (n, extra) => ({ id: "pr" + n, source: "github", url: "https://example.com/pr/" + n, title: "Pull request " + n + " with a long title",
    subtitle: "", icon: null, updatedAt: Date.now() - n, section: "authored", pr: pr(n, extra) });
  const items = [item(1, { review: "approved" }), item(2, {}), item(3, { mergeable: "conflicting" })];
  await download("addReport");
  await download("close");
  const { folderId } = await app.probe("live.fixture", {
    seed: { profileId: "default", kind: "pullRequests", sources: ["github"], items, collapsed: false },
  });
  const openItem = (itemId) => app.probe("live.fixture", { open: { windowId: "w1", folderId, itemId, background: true } });
  const first = await openItem(items[1].id);
  assert.ok(first.tabId);
  assert.equal((await openItem(items[1].id)).tabId, first.tabId);
  assert.notEqual((await openItem(items[2].id)).tabId, first.tabId);
  await sleep(1500);

  for (const [name, area, tabLayout] of [
    ["sidebar", "sidebar", "sidebar"],
    ["tab strip", "topStrip", "top"],
    ["downloads", "downloads", "sidebar"],
  ]) {
    await rep.check(name, async () => {
      await layout(tabLayout);
      if (area === "downloads") await download("open");
      await sleep(1200);
      const sweep = area === "downloads" ? await page("downloadHover") : await page("hoverSweep", { area });
      if (area === "downloads") assert.ok(sweep.hosts > 0, "the native downloads host is shown");
      const hovered = Array.isArray(sweep.hovered) ? sweep.hovered.length : sweep.hovered;
      assert.ok(hovered > 0, "the mounted views have hover-tracked targets");
      assert.deepEqual(sweep.shifts, [], `${area}: native hover sweep keeps views fixed`);
      assert.equal(await hoverNative(area, hovered), sweep.shifts.length);
      if (sweep.forced) rep.say(`${name}: hover tracking areas installed by the check (forced: ${sweep.forced})`);
      return `${hovered} hovered views, nothing moved`;
    });
  }
} catch (error) {
  rep.record("setup", { error });
} finally {
  await app?.quit();
  if (process.env.AC_KEEP_DATA !== "1") rmSync(data, { recursive: true, force: true });
}
process.exit(rep.summary() ? 0 : 1);
