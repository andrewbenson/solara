import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync } from "node:fs";
import { createServer } from "node:http";
import { join, resolve } from "node:path";
import { launch, session, sleep } from "../../../scripts/lib/instance.mjs";

const [appArg, scratchArg] = process.argv.slice(2);
assert.ok(appArg && scratchArg, "expected a Debug app and a new scratch directory");
const appPath = resolve(appArg);
const scratch = resolve(scratchArg);
assert.equal(execFileSync("/usr/libexec/PlistBuddy", ["-c", "Print CFBundleIdentifier", join(appPath, "Contents/Info.plist")],
  { encoding: "utf8", timeout: 5000 }).trim(), "network.benson.solara.dev");
mkdirSync(scratch);
const server = createServer((_, res) => {
  res.writeHead(200, { "Content-Type": "text/html", "Cache-Control": "no-store" });
  res.end(`<!doctype html><style>body{height:400vh;margin:0}input{position:fixed;inset:0;width:100%;height:100%;box-sizing:border-box}</style>
    <input id="field"><script>
    window.seen = [];
    for (const type of ["mousemove","mouseout","click","keydown","input","wheel","scroll"]) {
      addEventListener(type, e => {
        if (e.isTrusted && (type !== "mouseout" || !e.relatedTarget)) seen.push([type, e.clientX, e.clientY]);
      }, {passive:true});
    }
    </script>`);
});

async function check(kind) {
  const url = `http://127.0.0.1:${server.address().port}/${kind}`;
  const app = await launch(appPath, {
    data: join(scratch, kind), onboarded: true, probe: true, keepData: true,
    session: session({
      windows: [{ id: "w1", frame: [80, 80, 1100, 800], activeTabIds: { default: "a" } }],
      tabs: [{ id: "a", url, title: kind }],
    }),
  });
  let page;
  try {
    const probe = (action, args) => app.probe("driver.b", { action, windowId: "w1", ...args }, { timeout: 3000 });
    assert.equal((await probe("backgroundInstance")).hidden, true);
    page = await app.page(t => t.url === url);
    async function until(label, condition) {
      const deadline = Date.now() + 8000;
      do {
        assert.ok(app.alive, "instance exited");
        if (await condition()) return;
        await sleep(60);
      } while (Date.now() < deadline);
      assert.fail(`${kind} ${label}: ${JSON.stringify(await page.eval("window.seen"))}`);
    }
    await until("mounted", async () => (await probe("pageOwner", { tabId: "a" })).placed &&
      await page.eval("document.readyState === 'complete' && !!window.seen"));
    const boundary = async kind => assert.equal((await probe("pageMouseBoundary", { kind })).delivered, true,
      `AppKit changed the ${kind} coordinates`);
    await page.eval("seen.length = 0");
    await boundary("enter");
    await until("native entry", () => page.eval("seen.some(([t]) => t === 'mousemove')"));
    await page.eval("seen.length = 0");
    await boundary(kind);
    if (kind === "finite") await until("valid exit", () => page.eval("seen.some(([t]) => t === 'mouseout')"));
    const errors = [];
    const send = async (method, params) => {
      try { await page.send("Input." + method, params, { timeout: 2000 }); }
      catch (error) { errors.push([params.type, error.message]); }
    };
    const mouse = (type, extra) => send("dispatchMouseEvent", { type, x: 80, y: 90, ...extra });
    await mouse("mouseMoved");
    for (const type of ["mousePressed", "mouseReleased"]) await mouse(type, { button: "left", clickCount: 1 });
    for (const type of ["rawKeyDown", "char", "keyUp"]) await send("dispatchKeyEvent", {
      type, key: "x", code: "KeyX", windowsVirtualKeyCode: 88, text: type === "char" ? "x" : "",
    });
    await mouse("mouseWheel", { deltaX: 0, deltaY: 200 });
    console.log(kind, { errors, events: await page.eval("seen") });
    await until("input after exit", () => page.eval(`seen.some(([t,x,y]) => t === "mousemove" && x === 80 && y === 90)
      && ["click","keydown","input","wheel","scroll"].every(type => seen.some(([t]) => t === type))
      && document.querySelector("input").value === "x" && scrollY > 0`));
    assert.deepEqual(errors, []);
    console.log(kind, "passed");
  } finally {
    page?.close();
    await app.quit();
  }
}

try {
  await new Promise((resolve, reject) => server.once("error", reject).listen(0, "127.0.0.1", resolve));
  for (const kind of ["finite", "nan", "infinite"]) {
    try { await check(kind); }
    catch (error) { console.error(kind, error); process.exitCode = 1; }
  }
} finally {
  server.close();
  server.closeAllConnections();
}
