#!/usr/bin/env node
import { mkdirSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { join, resolve } from "node:path";
import { devtools, launch, session, sleep } from "../../../scripts/lib/instance.mjs";

const [appArg, scratchArg] = process.argv.slice(2);
if (!appArg) {
  console.error("usage: popup-check.mjs <Solara.app> [scratch dir]");
  process.exit(64);
}
const scratch = resolve(scratchArg ?? join(process.env.TMPDIR ?? "/tmp", `ac-popup-check-${process.pid}`));
rmSync(scratch, { recursive: true, force: true });
const ext = join(scratch, "ext");
mkdirSync(ext, { recursive: true });
writeFileSync(join(ext, "manifest.json"), JSON.stringify({
  manifest_version: 3, name: "Popup check", version: "1.0",
  action: { default_title: "Popup check", default_popup: "popup.html" },
  background: { service_worker: "sw.js" },
}));
writeFileSync(join(ext, "sw.js"), "");
writeFileSync(join(ext, "popup.html"), `<!doctype html><meta charset="utf-8"><body style="margin:0;width:300px;height:200px;background:#2a6"><script src="popup.js"></script></body>`);
writeFileSync(join(ext, "popup.js"), `
const instance = crypto.randomUUID();
chrome.runtime.onMessage.addListener((action, sender, reply) => {
  if (action === "shrink") document.body.style.height = "80px";
  reply({ instance, path: location.pathname, state: document.readyState, visibility: document.visibilityState, width: innerWidth, height: innerHeight });
});`);

const server = createServer((req, res) => res.end("<!doctype html><title>Popup check page</title><p>page</p>"));
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const pageUrl = `http://127.0.0.1:${server.address().port}/page`;

let failed = 0;
const check = (name, ok, detail = "") => {
  if (!ok) failed++;
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}${detail ? `  (${detail})` : ""}`);
};
const until = async (what, fn, ms = 10000) => {
  for (const end = Date.now() + ms; Date.now() < end; await sleep(150)) {
    const v = await fn().catch(() => null);
    if (v) return v;
  }
  throw new Error(`timed out waiting for ${what}`);
};

const app = await launch(appArg, {
  data: join(scratch, "data"), js: process.env.JS ?? "none", probe: true, onboarded: true,
  session: session({ tabs: [{ id: "popup-page", url: pageUrl }] }),
  switches: [`--load-extension=${ext}`, "--disable-features=DisableLoadExtensionCommandLineSwitch"],
});
try {
  const browser = await app.browser();
  const worker = await until("the fixture's service worker", async () => {
    const t = (await app.targets()).find((x) => x.type === "service_worker" && x.url.endsWith("/sw.js"));
    return t ? devtools(t) : null;
  });
  const extensionId = (await worker.send("Runtime.evaluate", { expression: "chrome.runtime.id", returnByValue: true })).result.value;
  await until("the restored page to be the active tab in the focused window", async () => {
    const page = (await app.targets()).find((t) => t.type === "page" && t.url === pageUrl);
    if (!page) return;
    const { windowId } = await browser.send("Browser.getWindowForTarget", { targetId: page.id });
    const focused = await worker.eval("chrome.windows.getLastFocused({ populate: true })");
    return focused.id === windowId && focused.focused && focused.tabs.length === 1 &&
      focused.tabs[0].active && focused.tabs[0].status === "complete";
  });
  const openPopup = async () => (await worker.send("Runtime.evaluate", {
    expression: "chrome.action.openPopup().then(() => 'ok', (e) => e.message)", awaitPromise: true, returnByValue: true,
  }, { timeout: 15000 })).result.value;
  const readPopup = (action = "read") => worker.eval(`chrome.runtime.sendMessage(${JSON.stringify(action)})`);
  const ready = (page) => page?.path === "/popup.html" && page.state === "complete" && page.visibility === "visible";

  const trace = [];
  if (process.env.SOLARA_POPUP_TRACE === "1") {
    const ids = new Set();
    for (const event of ["targetCreated", "targetInfoChanged", "targetCrashed", "targetDestroyed"]) {
      browser.on(`Target.${event}`, ({ targetInfo, targetId, status }) => {
        const id = targetInfo?.targetId ?? targetId;
        if (targetInfo?.url.startsWith(`chrome-extension://${extensionId}/popup.html`)) ids.add(id);
        if (ids.has(id)) trace.push({ time: Date.now(), event, id, type: targetInfo?.type, status });
      });
    }
    await browser.send("Target.setDiscoverTargets", { discover: true, filter: [{}] });
  }
  const started = Date.now();
  const first = await openPopup();
  const replied = Date.now();
  check("chrome.action.openPopup() from the service worker, no user gesture", first === "ok", `${first}, ${Date.now() - started} ms`);
  const popup = await until("the popup page", async () => {
    const page = await readPopup();
    return ready(page) ? page : null;
  }).catch(() => null);
  check("the popup's page opens", !!popup);
  if (process.env.SOLARA_POPUP_TRACE === "1") {
    const contexts = await worker.eval("chrome.runtime.getContexts({ contextTypes: ['POPUP'] }).then(c => c.length)").catch(() => null);
    console.log(JSON.stringify({ started, replied, trace, contexts, popup }));
  }
  if (popup) {
    const size = await until("the popup sized to its page", async () => {
      const page = await readPopup();
      return page.instance === popup.instance && page.width === 300 && page.height === 200 ? page : null;
    }, 5000).catch(() => null);
    check("the popup takes its page's size", !!size, size && `${size.width}×${size.height}`);
    const changed = await readPopup("shrink");
    const shrunk = await until("the popup shrunk", async () => {
      const page = await readPopup();
      return page.instance === popup.instance && page.height === 80 ? page : null;
    }, 5000).catch(() => null);
    check("the popup shrinks with its page", changed.instance === popup.instance && !!shrunk, shrunk && `${shrunk.width}×${shrunk.height}`);
    const again = await openPopup();
    const fresh = await until("a fresh popup", async () => {
      const page = await readPopup();
      return ready(page) && page.instance !== popup.instance;
    }, 8000).catch(() => null);
    check("openPopup over the open popup opens it afresh", again === "ok" && !!fresh, again);
  }
} catch (e) {
  check("ran to the end", false, e.message);
} finally {
  await app.quit().catch(() => app.kill());
  server.close();
}
console.log(failed ? `${failed} failed` : "all passed");
process.exit(failed ? 1 : 0);
