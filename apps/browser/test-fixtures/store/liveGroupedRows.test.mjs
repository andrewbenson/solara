import assert from "node:assert/strict";
import { test } from "node:test";
import { countOps } from "../../scripts/perf/ops.mjs";
const { useBrowser } = await import("../../test-fixtures/workspace/legacyWorkspace.ts");
const { sidebarEntries, numberedTabs } = await import("../components/sidebar/entries.ts");

const S = () => useBrowser.getState();

test("a Live Folder tab moved into a group is a group row, even as its only member", () => {
  S().hydrate({});
  const w = S().createWindow({ url: "https://first.com/" });
  const live = S().newTab(w, { index: 1, url: "https://doc.com/", background: true });
  S().updateTab(live, { liveItem: { folderId: "f1", itemId: "gone" } });
  assert.deepEqual(numberedTabs(S(), w).includes(live), false, "ungrouped, it belongs to the folder");
  const g = S().groupTabs([live], { pinned: false, name: "Group" });
  assert.equal(sidebarEntries(S(), w).list.includes(`g:${g}`), true);
  assert.equal(numberedTabs(S(), w).includes(live), true);
});

test("sidebar entries recompute Live Folder membership in one group walk", () => {
  S().hydrate({});
  const w = S().createWindow({ url: "https://first.com/" });
  const live = S().newTab(w, { index: 1, url: "https://doc.com/", background: true });
  const anchor = S().newTab(w, { index: 2, url: "https://example.com/", background: true });
  S().updateTab(live, { liveItem: { folderId: "f1", itemId: "gone" } });
  const parent = S().groupTabs([anchor], { pinned: false, name: "Parent" });
  const child = S().newNestedGroup(parent);
  S().addTabsToGroup(child, [live]);
  sidebarEntries(S(), w);

  S().updateTab(live, { title: "Updated" });
  let entries;
  const { by } = countOps(() => { entries = sidebarEntries(S(), w); });
  assert.equal(by["Object.values"], 1);
  assert.equal(entries.list.includes(`g:${parent}`), true);
  assert.equal(entries.list.includes(`t:${live}`), false);
  assert.equal(numberedTabs(S(), w).includes(live), true);
});
