import { command, gesture, workspace } from "../../../scripts/lib/workspace-probe.mjs";
import assert from "node:assert/strict";
import { copyFileSync, mkdtempSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { fixturePage } from "../../../scripts/lib/fixture-html.mjs";

const args = process.argv.slice(2);
const appPath = args.find((arg) => !arg.startsWith("--"));
if (!appPath) throw new Error("usage: node little-swipe-test.mjs <Debug app> [--keep-data]");

const scratch = mkdtempSync(join(tmpdir(), "ac-little-swipe-"));
const rep = reporter(join(scratch, "little-swipe-test.log"), { name: "little-swipe-test" });
const server = createServer((request, response) => {
  response.writeHead(200, { "content-type": "text/html" });
  response.end(fixturePage(request.url.slice(1)));
});
await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
const url = (page) => `http://127.0.0.1:${server.address().port}/${page}`;
let app;
const drive = (method, ...args) => command(app, method, ...args);
const sample = async (windowId, tabId, steps, at, capture) => {
  const { frame } = (await app.snapshot({ windowId })).windows.find(w => w.id === windowId);
  const started = performance.now();
  const action = gesture(app, windowId, frame.width / 2, frame.height / 2, steps);
  const [result, native] = await Promise.all([action, (async () => {
    await sleep(at);
    const { hosts } = await app.probe("gesture.hosts", { windowId, tabId });
    rep.log({ windowId, sampledAt: performance.now() - started, hosts });
    const visible = hosts.filter(host => host.shown);
    assert.equal(visible.length, 1, "exactly one native swipe capsule is shown");
    const [swipe] = visible;
    assert.equal(swipe.current, true, "the visible capsule belongs to the current page");
    const { artifact } = await app.probe("view.capture", { windowId });
    copyFileSync(join(app.data, artifact), capture);
    return swipe;
  })()]);
  writeFileSync(capture + ".events.json", JSON.stringify(result, null, 2));
  assert.equal(result.events.length, steps.length);
  assert.ok(result.where.target);
  return { native, area: native.area, snapshot: capture, where: result.where };
};
const until = async (body, milliseconds = 15000) => {
  const end = Date.now() + milliseconds;
  while (Date.now() < end) {
    if (!app.alive) throw new Error("Little swipe instance exited");
    const result = body(await workspace(app));
    if (result) return result;
    await sleep(100);
  }
  throw new Error(`timed out: ${body}`);
};
try {
  app = await launch(resolve(appPath), {
    data: join(scratch, "data"), fresh: true, onboarded: true, probe: true,
    session: session({ windows: [{ id: "w1" }], tabs: [{ id: "a", url: url("main") }], settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false } }),

  });
  const windowId = await drive("createWindow", { small: true, url: url("one") });
  const tabId = await until(s => s.windows[windowId]?.tabIds[0]);
  await drive("setFocusedWindow", windowId);
  await until(s => s.tabs[tabId]?.title === "ONE");

  for (const name of ["two", "three"]) {
    await drive("navigate", tabId, url(name), { userInitiated: true });
    await until(s => s.tabs[tabId]?.title === name.toUpperCase());

  }
  await sleep(600);

  const pushes = Array.from({ length: 8 }, (_, i) => ({ phase: "changed", dx: 20, dy: 0, timestampMs: (i + 1) * 16 }));
  const kept = [{ phase: "began", dx: 0, dy: 0, timestampMs: 0 }, ...pushes, ...Array.from({ length: 6 }, (_, i) => ({ phase: "changed", dx: 1, dy: 0, timestampMs: 200 + i * 100 })), { phase: "cancelled", dx: 0, dy: 0, timestampMs: 760 }];
  const held = [{ phase: "began", dx: 0, dy: 0, timestampMs: 0 }, ...pushes, { phase: "ended", dx: 0, dy: 0, timestampMs: 1100 }];
  for (const step of [...kept, ...held]) step.atMs = step.timestampMs;
  for (const [name, steps, at, size] of [["capsule", kept, 620, [82, 82]], ["list", held, 950, [200, 92]]]) {
    await rep.check(`little-${name}`, async () => {
      const capture = join(scratch, `${name}.png`);
      const state = await sample(windowId, tabId, steps, at, capture);

      assert.ok(state && state.snapshot, `snapshot failed: ${JSON.stringify(state)}`);
      const frame = state.native?.frame;
      assert.ok(frame, `capsule absent: ${JSON.stringify(state)}`);
      assert.ok(frame.slice(2).every((value, i) => Math.abs(value - size[i]) <= 0.5), `size ${frame}`);
      const offset = name === "capsule" ? -41 : -27;
      assert.ok(Math.abs(frame[1] - (state.area[1] + state.area[3] / 2 + offset)) <= 0.5, `centre ${JSON.stringify(state)}`);
      assert.ok(state.native.shown, "Little Solara must host the native capsule");

      await sleep(400);
      assert.equal((await workspace(app)).tabs[tabId].title, name === "capsule" ? "THREE" : "TWO");
      writeFileSync(join(scratch, `${name}.json`), JSON.stringify(state, null, 2));
      return state;
    });
  }
  await rep.check("little-new-tab-destination", async () => {

    await drive("closeWindow", windowId);
    await until(s => !s.windows[windowId]);
    const markWindow = await drive("createWindow", { small: true });
    const markTab = await until(s => s.windows[markWindow]?.tabIds[0]);
    await drive("closePanel", markWindow);
    await drive("setFocusedWindow", markWindow);

    await sleep(1000);
    for (const name of ["one", "two"]) {
      await drive("navigate", markTab, url(name), { userInitiated: true });
      await until(s => s.tabs[markTab]?.title === name.toUpperCase());

    }
    await sleep(600);
    const { titles } = await app.probe("gesture.history", { windowId: markWindow, tabId: markTab });
    assert.deepEqual(titles, ["ONE", "New Tab"]);

    const steps = [{ phase: "began", dx: 0, dy: 0, atMs: 0 }, ...pushes,
      { phase: "changed", dx: 0, dy: 75, atMs: 850 }, { phase: "ended", dx: 0, dy: 0, atMs: 1300 }].map((step) => ({ ...step, timestampMs: step.atMs }));

    const capture = join(scratch, "new-tab-list.png");
    const state = await sample(markWindow, markTab, steps, 1050, capture);

    assert.ok(state?.snapshot && state.native?.newTabMark, `new-tab mark absent: ${JSON.stringify(state)}`);
    assert.deepEqual(state.native.items, ["ONE", "New Tab"]);
    assert.equal(state.native.selected, 1);
    const outcome = { tab: (await workspace(app)).tabs[markTab] };

    writeFileSync(join(scratch, "new-tab-list.json"), JSON.stringify({ ...state, outcome }, null, 2));
    const blank = await until(s => s.tabs[markTab]?.url === "" && { tab: s.tabs[markTab] });
    assert.equal(blank.tab.url, "", `New Tab destination did not display a blank tab: ${JSON.stringify(blank)}`);
    return { ...state, outcome: blank };
  });
  await rep.check("little-no-haptics", async () => {
    const state = await app.snapshot({}, { timeout: 1000 });
    assert.equal(state.haptics.performed, 0);
    return state.haptics;
  });
} catch (error) {
  rep.record("run", { error });
} finally {
  await app?.quit().catch(() => {});
  server.close();
}
console.log(`${rep.results.filter((row) => row.ok).length}/${rep.results.length} passed; artifacts ${scratch}`);
process.exit(rep.results.some((row) => !row.ok) ? 1 : 0);
