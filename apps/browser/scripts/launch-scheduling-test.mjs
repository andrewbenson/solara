import assert from "node:assert/strict";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { windowFixture } from "../../../scripts/lib/window-fixture.mjs";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const appPath = process.argv[2];
if (!appPath) throw new Error("usage: node launch-scheduling-test.mjs <Debug Solara.app> [scratch]");
const scratch = process.argv[3] ? resolve(process.argv[3]) : mkdtempSync(join(tmpdir(), "solara-launch-work-"));
const rep = reporter(join(scratch, "launch-scheduling.log"), { name: "launch-scheduling" });
let app;
const firstWindowId = "w1";
const read = (task = "snapshot", options = {}) => app.probe("window.fixture", { action: "scheduler", task, options });
const until = async (description, test, milliseconds = 8000) => {
  let last;
  for (const end = Date.now() + milliseconds; Date.now() < end;) {
    last = await read();
    if (test(last)) return last;
    await sleep(30);
  }
  throw new Error(`${description}: ${JSON.stringify(last)}`);
};
const job = (snapshot, id) => snapshot.jobs?.find(entry => entry.id === id);

try {
  app = await launch(resolve(appPath), {
    data: join(scratch, "data"), onboarded: true, probe: true, ready: false,
    session: session({
      windows: [{ id: firstWindowId, activeTabIds: { default: "a" } }, { id: "w2", activeTabIds: { default: "b" } }],
      tabs: [{ id: "a", windowId: firstWindowId, url: "about:blank" }, { id: "b", windowId: "w2", url: "about:blank" }],
      settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
    }),
  });
  const first = windowFixture(app, firstWindowId);
  const second = windowFixture(app, "w2");
  await first.until("first window is available", (state) => state.tabIds.includes("a"));
  await rep.check("native readiness reaches a chrome commit", async () => {
    const state = await until("native chrome commit", value => Number.isFinite(value.chromeCommittedAt));
    assert.ok(state.windows.some(window => window.storeReady && window.ownerReady && window.slotsReady && window.guestReady));
    return state;
  });
  await rep.check("input pauses bounded optional chunks", async () => {
    await read("input", { holdMs: 1200 });
    const result = await read("queue", { id: "input-held", chunks: 20, milliseconds: 2 });
    assert.ok(result);
    const before = await read();
    await sleep(200);
    const held = await read();
    assert.equal(job(held, "input-held")?.runs ?? 0, job(before, "input-held")?.runs ?? 0);
    const settled = await until("bounded optional chunks finish", state => job(state, "input-held")?.runs === 20);
    assert.ok(settled.idleOpportunities >= 20);
    return { held, settled };
  });
  await rep.check("demand promotes an optional job at the next idle opportunity", async () => {
    await read("input", { holdMs: 600 });
    await read("queue", { id: "background", chunks: 100 });
    await read("queue", { id: "demanded", chunks: 1 });
    await read("promote", { id: "demanded" });
    const promoted = await until("promoted work runs", state => job(state, "demanded")?.runs === 1);
    assert.equal(job(promoted, "demanded")?.runs, 1);
    assert.ok((job(promoted, "background")?.runs ?? 0) < 100);
    await read("cancel", { id: "background" });
    return promoted;
  });
  await rep.check("closing and reopening the first window fences its pending chunks", async () => {
    const id = firstWindowId;
    assert.ok(id);
    await first.until("window has a restorable tab", (value) => value.tabs.a?.url === "about:blank");
    await read("input", { holdMs: 1200 });
    await read("queue", { id: "closed-generation", chunks: 50, windowId: id });
    await first.command("closeWindow");
    await sleep(1400);
    const state = await read();
    assert.ok(!state.windows.some(entry => entry.windowId === id));
    assert.equal(job(state, "closed-generation")?.runs ?? 0, 0);
    assert.equal(job(state, "closed-generation")?.pending ?? false, false);
    assert.ok(state.cancelled > 0);
    const { tabWindow: reopenedId } = await second.command("reopenWindow");
    assert.ok(reopenedId);
    await until("reopened window chrome", state => Number.isFinite(state.windows.find(entry => entry.windowId === reopenedId)?.chromeCommittedAt));
    await read("queue", { id: "reopened-generation", chunks: 1, windowId: reopenedId });
    const reopened = await until("new generation work runs", state => job(state, "reopened-generation")?.runs === 1);
    assert.equal(job(reopened, "closed-generation")?.runs ?? 0, 0);
    return { closed: state, reopened };
  });
  writeFileSync(join(scratch, "launch-work.json"), JSON.stringify(await read(), null, 2));
} finally {
  if (app) await app.quit();
}
process.exitCode = rep.summary() ? 0 : 1;
