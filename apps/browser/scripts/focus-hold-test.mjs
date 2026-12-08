import assert from "node:assert/strict";
import { mkdtempSync } from "node:fs";
import { sidebarSession, assertSidebarPosition } from "./sidebar-position-test.mjs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, session, sleep } from "../../../scripts/lib/instance.mjs";

const appArg = process.argv.slice(2).find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error(`usage: node focus-hold-test.mjs <Debug Solara.app>

A tab switch then ⌘L or ⌘F 0, 30 and 80 ms later, with the leaving page focused: the address field or the find field
keeps the focus. A tab switch holds the leaving page up until the incoming one draws (TabViewPool); when the leaving page
had focus, the incoming page takes it a turn later, but never after the app has moved it to a field. The switch goes
through the native store and the Debug probe schedules the shortcut in-process.`);
  process.exit(2);
}
const server = createServer((req, res) => {
  const n = Number((/\/p(\d+)/.exec(req.url) ?? [])[1] ?? 0);
  res.writeHead(200, { "content-type": "text/html" });
  res.end(`<!doctype html><title>p${n}</title><body style="margin:0;background:#${n ? "1e8449" : "2471a3"};height:3000px"><input id="f"><h1>page ${n}</h1></body>`);
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const base = `http://127.0.0.1:${server.address().port}`;
const scratch = mkdtempSync(join(tmpdir(), "ac-focus-hold-"));
const w = "w1";
const tabs = ["p0", "p1"];
const instance = await launch(resolve(appArg), {
  data: join(scratch, "data"), fresh: true, onboarded: true,
  session: session(sidebarSession({
    windows: [{ id: w, frame: [60, 60, 1200, 800], activeTabIds: { default: tabs[1] } }],
    tabs: tabs.map(id => ({ id, url: `${base}/${id}` })),
  })),
});
const press = (key, keyCode, options = {}) => instance.probe("input.key", { windowId: w, key, keyCode, modifiers: [], ...options });
const selected = (id) => instance.waitForSnapshot({ windowId: w, fields: ["windows.selectedTabId"] },
  ({ windows }) => windows[0]?.selectedTabId === id);
const clickTab = async (id) => {
  const { frame } = await instance.probe("sidebar.row", { windowId: w, id });
  assert.ok(frame?.width > 0 && frame.height > 0, `${id} is a visible native row`);
  await instance.probe("input.click", { windowId: w,
    x: frame.x + Math.min(frame.width / 2, 60), y: frame.y + frame.height / 2 });
  await selected(id);
};
const responder = async () => (await instance.snapshot({ windowId: w, fields: ["windows.firstResponder"] })).windows[0]?.firstResponder;
const isPage = (name) => /RenderWidgetHostViewCocoa/.test(name ?? "");
const out = { checks: [] };
let failed = 0;
try {
  await instance.waitForSnapshot({ windowId: w, fields: ["windows.chromeWindowNumber"] },
    ({ windows }) => !!windows[0]?.chromeWindowNumber);
  await assertSidebarPosition(instance, w);
  for (const id of tabs) {
    await clickTab(id);
    const page = await instance.page(`${base}/${id}`);
    try {
      const deadline = Date.now() + 8000;
      while (!await page.eval("document.readyState === 'complete'")) {
        assert.ok(Date.now() < deadline, `${id} finished loading`);
        await sleep(75);
      }
    } finally {
      page.close();
    }
  }
  const keys = [["⌘L", "address"], ["⌘F", "find"]];
  let at = 1;
  for (const [name, key] of keys) {
    for (let round = 0; round < 3; round++) {
      const from = tabs[at], to = tabs[1 - at];
      const delay = [0, 30, 80][round];
      let sample;
      for (let attempt = 1; attempt <= 3; attempt++) {
        await clickTab(from);
        await sleep(700);
        const { windows: [source] } = await instance.waitForSnapshot({
          windowId: w, fields: ["windows.shell"],
        }, ({ windows }) => windows[0]?.shell?.card?.[2] > 0);
        const [x, y, width, height] = source.shell.card;
        const click = await instance.probe("input.click", {
          windowId: w, x: x + width / 2, y: y + height / 2, asKey: true,
        });
        assert.match(click.hit, /RenderWidgetHostViewCocoa|WebContentsViewCocoa/);
        await sleep(300);
        const before = await responder();
        assert.ok(isPage(before), `the leaving renderer owns focus: ${before}`);
        const keyPress = await instance.probe("input.switchThenKey", { windowId: w, tabId: to, delay, key });
        const { windows: [window] } = await instance.snapshot({ windowId: w, shortcuts: true,
          fields: ["windows.shortcuts"] });
        await sleep(400);
        const later = await responder();
        const after = window.shortcuts?.press?.firstResponderAfter;
        const routed = ["menu", "window"].includes(keyPress.handledBy) && !!after && !!later && !isPage(after) && !isPage(later);
        const onTime = keyPress.postedMs >= delay - 1 && keyPress.postedMs < delay + 30;
        sample = { ...keyPress, before, after, later, ok: routed && onTime };
        await press("\u001b", 53, { responder: true });
        if (!routed || onTime || attempt === 3) break;
        console.log(`Retry ${name} at ${delay} ms after a late post at ${keyPress.postedMs.toFixed(1)} ms`);
      }
      if (!sample.ok) failed++;
      out.checks.push({ name, delay, ...sample });
      console.log(`${sample.ok ? "PASS" : "FAIL"} switch then ${name} ${delay} ms after the switch (posted after ${sample.postedMs.toFixed(1)} ms): handled by ${sample.handledBy}, first responder ${sample.before} → ${sample.after} → ${sample.later}`);
      at = 1 - at;
    }
  }
} catch (error) {
  out.error = String(error?.stack ?? error);
  failed++;
  console.log(out.error);
} finally {
  await instance.quit();
  server.close();
}
console.log(failed ? `${failed} failed` : `${out.checks.length}/${out.checks.length} passed`);
process.exit(failed ? 1 : 0);
