import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, session, sleep } from "../../../scripts/lib/instance.mjs";
import { command, gesture, pager, workspace } from "../../../scripts/lib/workspace-probe.mjs";

const [path] = process.argv.slice(2);
assert.ok(path, "usage: node pull-new-profile-test.mjs <Debug app>");
const scratch = mkdtempSync(join(tmpdir(), "pull-new-profile-"));
const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], sidebarOpen: true }, { id: "w2", frame: [120, 120, 1200, 760], tabLayout: "top" }],
  tabs: ["w1", "w2"].map(windowId => ({ id: "tab-" + windowId, windowId, url: "solara://newtab", title: "New Tab" })),
});
let app;
const steps = (...rows) => rows.map(([phase, dx, atMs, dy = 0]) => ({ phase, dx, dy, atMs, timestampMs: atMs }));
const start = ["began", 0, 0];
const full = ["changed", -350, 32];
const ramp = [["changed", -80, 8], ["changed", -135, 72], ["changed", -135, 136]];
const lift = ["ended", 0, 284];
const ticks = async () => (await app.snapshot({ fields: ["root.haptics"] })).haptics.suppressed;

async function rest(id, index, form = false) {
  const end = Date.now() + 8000;
  let last;
  while (Date.now() < end && app.alive) {
    last = await pager(app, id);
    if (last.state?.phase === "idle" && last.state.position === index && last.state.selected === index &&
        last.description.profileForm === form && !last.description.sidebar.pull && !last.description.strip.pull) return;
    await sleep(50);
  }
  assert.fail(JSON.stringify(last));
}

try {
  app = await launch(resolve(path), { data: join(scratch, "data"), fresh: true, session: fixture, onboarded: true, probe: true });
  for (const [id, surface, x, y, index] of [["w1", "sidebar", 120, 400, 0], ["w2", "strip", 420, 20, 1]]) {
    await app.waitForSnapshot({ windowId: id, fields: ["windows.pager"] }, state => state.windows.some(w => w.id === id && w.pager?.areas > 0));
    const send = (...rows) => gesture(app, id, x, y, steps(...rows));
    await rest(id, 0);
    if (index) {
      const other = (await workspace(app)).profileOrder[1];
      await send(start, ["changed", 350, 32], lift);
      await rest(id, 0);
      await command(app, "switchProfile", id, other);
      await rest(id, index);
    }
    const before = await workspace(app);
    assert.equal(before.profileOrder.length, index + 1);
    const baseline = await ticks();
    await send(start, ["changed", -100, 16], ["ended", 0, 32], ["momentumBegan", -400, 40], ["momentum", -400, 160], ["momentumEnded", 0, 200]);
    await rest(id, index);
    await send(start, ["changed", 0, 16, -60], full, lift);
    await rest(id, index);
    if (!index) {
      await send(start, ["changed", 350, 32], lift);
      await rest(id, 0);
      await gesture(app, id, 680, 400, steps(start, ...ramp, lift));
      await rest(id, 0);
      await gesture(app, id, 680, 400, steps(start, ["changed", -12, 8]));
      await send(...ramp, lift);
      await rest(id, 0);
    }
    await send(start, full, ["changed", -200, 48], ["ended", 0, 180]);
    await rest(id, index);
    if (!index) {
      const diagonal = await send(start, ["changed", -5, 8, 6], ["changed", 0, 20, 50], lift);
      assert.ok(diagonal.events.length === 4 && diagonal.events.every(e => e.swallowed === false));
      await rest(id, 0);
    }
    assert.equal(await ticks(), baseline);
    await send(start, ...ramp, ["ended", 0, 214]);
    await rest(id, index);
    await send(start, ...ramp, ["changed", 150, 264], ["ended", 0, 314]);
    await rest(id, index);
    await send(start, ...ramp, ["changed", 30, 152], ["changed", -30, 168], ["changed", 130, 184], ["changed", -130, 200], ["cancelled", 0, 344]);
    await rest(id, index);
    assert.equal(await ticks(), baseline + 4);
    await send(start, ["changed", -215, 16]);
    const partial = (await pager(app, id)).description[surface].pull;
    assert.ok(partial > 0.65 && partial < 0.7, String(partial));
    await sleep(125);
    await send(["changed", -135, 0]);
    assert.equal((await pager(app, id)).description[surface].pull, 1);
    await send(["ended", 0, 150], ["momentumBegan", -400, 166], ["momentumEnded", 0, 300]);
    await rest(id, index, true);
    if (!index) {
      await gesture(app, "w2", 420, 20, steps(start, ...ramp, lift));
      await rest("w2", 0, true);
    }
    assert.equal(await ticks(), baseline + 5);
    assert.deepEqual((await workspace(app)).profileOrder, before.profileOrder);
    await app.probe("input.click", { windowId: id, x: 60, y: 180, asKey: true });
    await rest(id, index);
    const after = await workspace(app);
    assert.deepEqual(after.profileOrder, before.profileOrder);
    assert.equal(after.windows[id].profileId, before.windows[id].profileId);
    assert.deepEqual(after.windows[id].tabIds, before.windows[id].tabIds);
    if (!index) {
      await send(start, ...ramp, lift);
      await rest(id, index, true);
      await app.waitForSnapshot({ windowId: id }, state =>
        /NSTextView|NSTextField|FieldEditor|TextField/.test(state.windows.find(w => w.id === id)?.firstResponder));
      await app.probe("input.key", { windowId: id, key: "\r", keyCode: 36, modifiers: [], responder: true });
      await rest(id, 1);
      const created = await workspace(app);
      assert.equal(created.profileOrder.length, 2);
      assert.equal(created.windows[id].profileId, created.profileOrder[1]);
    }
    console.log("PASS", surface, "pull, hold, re-arm, cancellation and momentum");
  }
  await app.quit();
  app = null;
  app = await launch(resolve(path), {
    data: join(scratch, "refused"), fresh: true, session: fixture, onboarded: true, probe: true,
    env: { SOLARA_IMPORT_TEST_REFUSE_CREATE: "1" },
  });
  await app.waitForSnapshot({ windowId: "w1", fields: ["windows.pager"] }, state => state.windows.some(w => w.id === "w1" && w.pager?.areas > 0));
  const baseline = await ticks();
  await gesture(app, "w1", 120, 400, steps(start, ...ramp));
  const refused = await pager(app, "w1");
  assert.equal(refused.description.sidebar.pull, 0);
  assert.equal(refused.state.phase, "idle");
  await gesture(app, "w1", 120, 400, steps(lift));
  await rest("w1", 0);
  assert.equal(await ticks(), baseline);
  console.log("PASS creation refusal leaves the single-profile edge inactive");
} finally {
  await app?.quit();
  rmSync(scratch, { recursive: true, force: true });
}
