import assert from "node:assert/strict";
import { cpSync, mkdtempSync } from "node:fs";
import { createServer } from "node:http";
import { join, resolve } from "node:path";
import { acceptanceProbe } from "../../../scripts/lib/acceptance-probe.mjs";
import { devtools, launch, session, sleep } from "../../../scripts/lib/instance.mjs";

const [binary, scratch, repetitions = "10"] = process.argv.slice(2);
assert.ok(binary && scratch && Number.isSafeInteger(+repetitions) && +repetitions > 0);
const data = join(mkdtempSync(join(resolve(scratch), "profile-close-")), "data");
const asked = new Set();
const server = createServer((request, response) => {
  if (request.url.startsWith("/asked/")) asked.add(request.url);
  response.setHeader("Content-Type", "text/html");
  response.end('<input id="draft">');
});
await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
const base = `http://127.0.0.1:${server.address().port}`;
let app;
const driver = acceptanceProbe(() => app);

async function until(label, read) {
  for (const end = Date.now() + 20000; Date.now() < end;) {
    const result = await read();
    if (result) return result;
    await sleep(60);
  }
  throw new Error(`Timed out waiting for ${label}`);
}

async function install(profile) {
  const path = join(data, "fixture-ext-" + profile);
  cpSync(join(import.meta.dirname, "fixtures/ext"), path, { recursive: true });
  const { id, error } = await driver.engine("exts.install", path, profile);
  assert.ok(id, error);
  const target = await until("worker", async () => (await app.targets()).find(t =>
    t.type === "service_worker" && t.url.startsWith(`chrome-extension://${id}/`)));
  const worker = await devtools(target);
  await until("windows API", () => worker.eval("!!globalThis.chrome?.windows?.remove"));
  return worker;
}

async function trial(first, second, profile, index, button, count) {
  const prefix = `${base}/${index}-${button ? "button" : "extension"}-`;
  const home = prefix + "home";
  await first.eval(`chrome.windows.create({url:${JSON.stringify(home)}}).then(w => w.id)`);
  const tab = url => until(url, () => driver.read(s => Object.values(s.tabs).find(t => t.url === url)));
  const { windowId, id: homeId } = await tab(home);
  await driver.command("switchProfile", windowId, profile);
  await until("second profile", () => driver.read(s => s.windows[windowId]?.profileId === profile));
  const pages = [];
  const prompts = [];
  let cancel = true;
  try {
    for (let i = 0; i < count; i++) {
      const url = prefix + i;
      await driver.openUrls([url], windowId);
      const { id } = await tab(url);
      const page = await app.page(url);
      pages.push({ id, url, page });
      await until("mounted draft", () => driver.mounted(id));
      await until("loaded input", () => page.eval('document.readyState === "complete" && !!document.querySelector("input")').catch(() => false));
      await page.send("Page.enable");
      page.on("Page.javascriptDialogOpening", ({ type }) => {
        prompts.push([id, type]);
        page.send("Page.handleJavaScriptDialog", { accept: !cancel || prompts.length < count }).catch(() => {});
      });
      assert.equal(await page.eval(`draft.value = location.pathname; window.originalDraft = draft;
        onbeforeunload = event => {
          event.preventDefault();
          event.returnValue = "";
          navigator.sendBeacon("/asked" + location.pathname);
        };
        navigator.userActivation.hasBeenActive && document.visibilityState === "visible"`, { userGesture: true }), true);
    }
    const strips = (await driver.engine("tabStrips")).strips.filter(s => s.appWindow === windowId);
    assert.ok(strips.some(s => s.profile === "" && s.tabs.some(t => t.key === homeId)));
    const strip = strips.find(s => s.profile === profile);
    assert.ok(strip && pages.every(({ id }) => strip.tabs.some(t => t.key === id)));
    const urls = await second.eval(`chrome.windows.get(${strip.strip}, {populate:true}).then(w => w.tabs.map(t => t.url))`);
    assert.ok(pages.every(({ url }) => urls.includes(url)));
    const before = await driver.read(s => s.windows[windowId].tabIds);
    const close = () => button ? driver.engine("devWindow", strip.window, "close-button")
      : second.eval(`chrome.windows.remove(${strip.strip}).then(() => true)`);
    const expected = pages.map(({ id }) => [id, "beforeunload"]).sort();
    const remaining = async () => (await app.targets()).filter(t => pages.some(({ page }) => page.target.id === t.id));
    await close();
    await until("Cancel or lost page", async () => prompts.length >= count || (await remaining()).length < count);
    assert.deepEqual(prompts.sort(), expected);
    await until("restored window", () => driver.read(s => {
      const w = s.windows[s.tabs[homeId]?.windowId];
      return w && pages.every(({ id }) => w.tabIds.includes(id));
    }));
    assert.deepEqual(await driver.read(s => s.windows[s.tabs[homeId].windowId].tabIds), before);
    for (const { page, url } of pages) {
      assert.equal(await page.eval("originalDraft === draft && draft.value"), new URL(url).pathname);
      await until("beforeunload beacon", () => asked.has("/asked" + new URL(url).pathname));
    }
    cancel = false;
    prompts.length = 0;
    await close();
    await until("Leave", async () => !(await remaining()).length);
    assert.deepEqual(prompts.sort(), expected);
    await until("store settled", () => driver.read(s =>
      pages.every(({ id }) => !s.tabs[id]) && Boolean(s.tabs[homeId]) === !button));
    console.log("PASS", index, button ? "title bar" : "extension", count, "drafts");
  } finally {
    for (const { page } of pages) page.close();
  }
}

try {
  app = await launch(binary, { data, onboarded: true, probe: true, session: session({ tabs: [{ id: "seed", url: base + "/seed" }] }) });
  (await app.page(base + "/seed")).close();
  await driver.command("updateSettings", { warnBeforeClosingWindow: false });
  const profile = await driver.command("createProfile", { name: "Work" });
  const first = await install("");
  const second = await install(profile);
  try {
    for (let i = 0; i <= +repetitions; i++) {
      for (const button of [false, true]) await trial(first, second, profile, i, button, i === +repetitions ? 2 : 1);
    }
  } finally {
    first.close();
    second.close();
  }
} finally {
  server.close();
  await app?.quit();
}
