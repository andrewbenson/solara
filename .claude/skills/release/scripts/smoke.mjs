import { execFileSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { attach, sleep } from "../../../../scripts/lib/instance.mjs";
import { dialogOver } from "./dialog-window.mjs";

const [version, windowsTool, pages] = process.argv.slice(2);
const product = process.env.SMOKE_PRODUCT;
const instance = attach(process.env.SMOKE_DATA);
const { port, pid } = instance;
const quietly = (session, method, params = {}) => session.send(method, params, { timeout: 2 ** 31 - 1 }).catch(() => ({}));
const results = [];
const check = (name, ok, detail = "") => {
  results.push({ name, ok });
  console.log(`${ok ? "PASS" : "FAIL"}  ${name}${detail ? `  (${detail})` : ""}`);
};
const locked = process.env.SMOKE_LOCKED === "1";
const checkUnlocked = (name, ok, detail = "") =>
  locked ? console.log(`SKIP  ${name}  (screen locked; ${ok ? "would pass" : "would fail"}${detail ? `: ${detail}` : ""})`) : check(name, ok, detail);
const canPostKeys = process.env.SMOKE_CAN_POST !== "0";
const checkKeys = (name, ok, detail = "") =>
  canPostKeys ? check(name, ok, detail) : console.log(`SKIP  ${name}  (this terminal may not post key events: System Settings › Privacy & Security › Accessibility)`);
const windows = () =>
  execFileSync(windowsTool, [pid], { encoding: "utf8" }).trim().split("\n").filter(Boolean).map((l) => JSON.parse(l));

const chromiumVersion = readFileSync(new URL("../../../../engine/patches/build/env.sh", import.meta.url), "utf8")
  .match(/^export CHROMIUM_VERSION=(\S+)$/m)[1];
const browserInfo = await (await fetch(`http://localhost:${port}/json/version`)).json();
check(`engine is Chromium ${chromiumVersion}`, browserInfo.Browser === `Chrome/${chromiumVersion}`, browserInfo.Browser);

let targets = (await instance.targets()).filter((t) => t.type === "page");
const notes = targets.filter((t) => new RegExp(`/(release-notes/?|releases)#${version.replace(/\./g, "\\.")}$`).test(t.url));
check("release notes opened once after the update", notes.length === 1, targets.map((t) => t.url).join(", "));
const page = notes[0] ?? targets.find((t) => t.url.startsWith("http") && !t.url.includes("/count.html"));
if (!page) {
  console.log("no web page to drive; stopping");
  process.exit(1);
}

const session = await instance.page((t) => t.id === page.id);
const send = (method, params = {}) => quietly(session, method, params);
const evaluate = async (expression) =>
  (await session.send("Runtime.evaluate", { expression, awaitPromise: true, returnByValue: true }, { timeout: 5000 }).catch(() => ({}))).result?.value;
async function poll(read, timeout = 6000) {
  const end = Date.now() + timeout;
  do {
    const value = await read();
    if (value) return value;
    await sleep(100);
  } while (Date.now() < end);
  return null;
}
async function go(url, wait = 15000) {
  let off;
  const loaded = new Promise((r) => (off = session.on("Page.loadEventFired", r)));
  await send("Page.navigate", { url });
  await Promise.race([loaded, sleep(wait)]);
  off();
  await sleep(800);
}
async function click(selector, button = "left") {
  const b = JSON.parse(await evaluate(`JSON.stringify(document.querySelector(${JSON.stringify(selector)}).getBoundingClientRect())`));
  const at = { x: b.x + 20, y: b.y + b.height / 2, button, clickCount: 1 };
  await send("Input.dispatchMouseEvent", { type: "mousePressed", ...at, buttons: button === "left" ? 1 : 2 });
  if (button === "left") await send("Input.dispatchMouseEvent", { type: "mouseReleased", ...at, buttons: 0 });
}
async function key(k) {
  const [windowsVirtualKeyCode, nativeVirtualKeyCode] = { ArrowDown: [40, 125], Enter: [13, 36] }[k];
  const base = { key: k, code: k, windowsVirtualKeyCode, nativeVirtualKeyCode };
  await send("Input.dispatchKeyEvent", { type: "rawKeyDown", ...base });
  await send("Input.dispatchKeyEvent", { type: "keyUp", ...base });
}
await send("Page.enable");
await send("Runtime.enable");

await go("https://example.com/");
check("a web page loads", (await evaluate("document.title")) === "Example Domain");

const adScript = "https://pagead2.googlesyndication.com/pagead/js/adsbygoogle.js";
const adRequest = "https://ib.adnxs.com/ut/v3?solara-smoke";
async function adFate(adUrl, run) {
  const ids = new Set();
  let fate;
  const listener = (method) => (p = {}) => {
    if (method === "Network.requestWillBeSent" && (p.request?.url === adUrl || ids.has(p.requestId))) {
      ids.add(p.requestId);
      if (p.request.url.startsWith("chrome-extension://")) fate ??= "blocked";
    } else if (!ids.has(p.requestId)) {
      return;
    } else if (method === "Network.loadingFailed") {
      fate ??= /ERR_BLOCKED_BY_CLIENT/.test(p.errorText ?? "") || p.blockedReason ? "blocked" : `failed (${p.errorText})`;
    } else if (method === "Network.responseReceived" && new URL(p.response.url).hostname === new URL(adUrl).hostname) {
      fate ??= p.response.status < 400 ? "loaded" : `failed (${p.response.status})`;
    }
  };
  const offs = ["Network.requestWillBeSent", "Network.loadingFailed", "Network.responseReceived"].map((m) => session.on(m, listener(m)));
  await run();
  for (const start = Date.now(); !fate && Date.now() - start < 5000; ) await sleep(100);
  for (const off of offs) off();
  return fate ?? (ids.size ? "pending" : "not requested");
}
await send("Network.enable");
const ad = await adFate(adRequest, () => evaluate(`fetch(${JSON.stringify(adRequest)},{mode:"no-cors"}).then(()=>"loaded",e=>"blocked")`));
const script = await adFate(adScript, () => evaluate(`fetch(${JSON.stringify(adScript)},{mode:"no-cors"}).then(()=>"loaded",e=>"blocked")`));
const control = await evaluate(`fetch("https://www.iana.org/favicon.ico",{mode:"no-cors"}).then(()=>"loaded",e=>"failed")`);
check("uBlock blocks an ad request, lets other requests through", ad === "blocked" && control === "loaded", `${ad}/${control}`);
check("…and Google's ad script never loads (uBlock swaps in its stand-in)", script !== "loaded", script);
const blockedDetails = encodeURIComponent(JSON.stringify({ url: "https://awstrack.me/", hn: "awstrack.me", dn: "awstrack.me", fs: "||awstrack.me^" }));
await go(`chrome-extension://fajbdaomknpkicfjcpipdmcpoamdmilh/document-blocked.html?details=${blockedDetails}`);
const blockedText = await evaluate(`["docblockedPrompt1", "docblockedBack"].map((k) => document.querySelector('[data-i18n="' + k + '"]')?.textContent.trim() ?? "")`);
check("…and its pages show their text (uBlock's strict-blocking page)",
  Array.isArray(blockedText) && blockedText.every((t) => t && t !== "_"), JSON.stringify(blockedText));
await go("https://example.com/");

const media = JSON.parse(
  await evaluate(
    `JSON.stringify([MediaSource.isTypeSupported('video/mp4; codecs="avc1.42E01E"'), MediaSource.isTypeSupported('audio/mp4; codecs="mp4a.40.2"'), !!document.createElement("canvas").getContext("webgl2")])`,
  ),
);
check("H.264, AAC and WebGL2", media.every(Boolean), JSON.stringify(media));

const level = (w) => (w.layer <= -1000000 + 2000 && w.layer > -2000000 ? w.layer + 1000000 : w.layer);
const appWindows = () => windows().filter((w) => level(w) === 0 && w.w > 400 && w.h > 300);
const [appWindow] = appWindows().filter((w) => w.alpha > 0);
const hidden = appWindows().filter((w) => w.alpha === 0);
check("no hidden full-size Chrome window (the app window is Chrome's own)", !!appWindow && hidden.length === 0,
  JSON.stringify(appWindows().map((w) => [w.w, w.h, w.alpha])));
check("a window left on its second profile reopens as that profile's window, alone on screen",
  appWindows().filter((w) => w.alpha > 0).length === 1, JSON.stringify(appWindows().map((w) => [w.title, w.alpha])));
async function browserCall(method, params = {}) {
  const browser = await instance.browser();
  try {
    return await quietly(browser, method, params);
  } finally {
    browser.close();
  }
}
async function onPage(target, method, params = {}, timeout = 5000) {
  const other = await instance.page((t) => t.id === target.id, { timeout }).catch(() => null);
  if (!other) return {};
  try {
    return await other.send(method, params, { timeout }).catch(() => ({}));
  } finally {
    other.close();
  }
}
const { targetInfos = [] } = await browserCall("Target.getTargets");
const workContext = targetInfos.find((t) => t.type === "page" && t.url.endsWith("?pin-a"))?.browserContextId;
const shownContext = targetInfos.find((t) => t.targetId === page.id)?.browserContextId;
const shownVisible = await evaluate("document.visibilityState");
check("…showing the Work profile's pages", !!workContext && shownContext === workContext && shownVisible === "visible",
  `work ${workContext}, shown ${shownContext} (${shownVisible})`);

await go(`${pages}/form.html`);
const frontmost = () => execFileSync(windowsTool, ["--frontmost"], { encoding: "utf8" }).trim();
const frontBefore = frontmost();
await send("Page.bringToFront");
const formVisible = await poll(() => evaluate(`document.visibilityState === "visible" && !!document.getElementById("c")`));
const frontAfter = frontmost();
const city = "Springfield";
let typed, submitted, blank, focused, filled;
if (formVisible) {
  await click("#c");
  await send("Input.insertText", { text: city });
  typed = await evaluate(`document.getElementById("c")?.value === ${JSON.stringify(city)}`);
}
if (typed) {
  await click("#b");
  submitted = await poll(() => evaluate(`location.search === "?city=Springfield" && document.readyState === "complete"`));
}
if (submitted) {
  await go(`${pages}/form.html`);
  blank = await evaluate(`location.search === "" && document.getElementById("c")?.value === ""`);
}
if (blank) {
  await click("#c");
  focused = await poll(() => evaluate(`document.activeElement?.id === "c"`));
  if (focused) {
    await sleep(1500);
    await key("ArrowDown");
    await sleep(300);
    await key("Enter");
    filled = await poll(() => evaluate(`location.search === "" && document.getElementById("c")?.value === ${JSON.stringify(city)}`));
  }
}
check("autofill dropdown accepts a suggestion", !!filled,
  JSON.stringify({ formVisible, typed, submitted, blank, focused, filled }));
const frontAfterStep = frontmost();
check("…and Solara never comes in front of the frontmost app",
  frontAfter === frontBefore && frontAfterStep === frontBefore && !frontBefore.startsWith(`${pid} `),
  `${frontBefore} → ${frontAfter} → ${frontAfterStep}`);

await go(`${pages}/passkey.html`);
const beforePasskey = windows();
await click("#b");
await sleep(1500);
let list = windows();
for (let i = 0, last = ""; i < 12; i++) {
  const now = JSON.stringify(list.map((w) => [w.id, w.x, w.y, w.w, w.h]));
  if (now === last && dialogOver(beforePasskey, list, level)) break;
  last = now;
  await sleep(500);
  list = windows();
}
const { dialog, owner } = dialogOver(beforePasskey, list, level) ?? {};
const passkeyState = await evaluate("window.passkeyState");
check("passkey dialog shows", !!dialog && passkeyState === "pending",
  dialog ? `${dialog.title || "untitled"} ${dialog.w}x${dialog.h} over the app window; create() ${passkeyState}`
    : `no new window centred over the app window; create() ${passkeyState}; windows ${list.map((w) => `${w.id} L${w.layer} @${w.x},${w.y} ${w.w}x${w.h}`).join(" | ")}`);
if (dialog) {
  const ok = list[0]?.id === dialog.id && owner?.alpha > 0;
  checkUnlocked("…in front, directly over the visible app window it belongs to", ok,
    `dialog @${dialog.x},${dialog.y} ${dialog.w}x${dialog.h} alpha ${dialog.alpha}; window under it ${owner ? `@${owner.x},${owner.y} ${owner.w}x${owner.h} alpha ${owner.alpha}` : "none"}` +
      (ok ? "" : `; windows ${list.map((w) => `${w.id} L${w.layer} @${w.x},${w.y} ${w.w}x${w.h} a${w.alpha} "${w.title}"`).join(" | ")}`));
}
await go(`${pages}/form.html`);
await sleep(1500);
checkUnlocked("…and closes when the page navigates", !!dialog && !windows().some((w) => w.id === dialog.id));

const adsOnPage = () => adFate(adScript, () => go(`${pages}/ad.html`));
const allowAds = (allowed) => instance.eval(`return globalThis.expo.modules.SolaraCEF.setContentBlockerAllowed("localhost", ${allowed})`, { timeout: 30000 });
const unblocked = [];
let firstAd = await adsOnPage();
for (const start = Date.now(); firstAd !== "blocked" && Date.now() - start < 20000; firstAd = await adsOnPage()) {
  unblocked.push(firstAd);
  await sleep(1000);
}
if (unblocked.length) console.log(`note: the ad page loaded unblocked ${unblocked.length} time(s) before uBlock blocked it (${unblocked.join(", ")})`);
const adSteps = [firstAd];
await allowAds(true);
adSteps.push(await adsOnPage());
await allowAds(false);
adSteps.push(await adsOnPage());
check("allowing ads on a site, then not, applies on the next load", adSteps.join(" → ") === "blocked → loaded → blocked", adSteps.join(" → "));

await go("chrome://version");
check("chrome://version", (await evaluate("document.body.innerText")).includes(`${product}\t${chromiumVersion} (Official Build)`));

await send("Network.enable");
await send("Network.emulateNetworkConditions", { offline: true, latency: 0, downloadThroughput: 0, uploadThroughput: 0 });
await go("https://example.org/");
check("offline page is Where's the raccoon?", /No internet/.test(await evaluate("document.title")) && /raccoon/.test(await evaluate("document.getElementById('offline-sub')?.textContent ?? ''")));
await send("Network.emulateNetworkConditions", { offline: false, latency: 0, downloadThroughput: -1, uploadThroughput: -1 });
await go(`${pages}/form.html`);

const pinUrl = `${pages}/count.html?pin-a`;
async function readPage(url) {
  const target = await instance.pageTarget((t) => t.url === url);
  if (!target) return undefined;
  const { result } = await onPage(target, "Runtime.evaluate", {
    expression: "({ loads: window.loadNo, visibility: document.visibilityState, documentStart: performance.timeOrigin })",
    returnByValue: true,
  }, 1000);
  return { id: target.id, ...result?.value };
}
const pinSelected = await instance.eval('ac.store.getState().activate("t-pin-a"); return true;', { timeout: 5000 }).catch((e) => e.message);
const pinA = pinSelected === true && await poll(async () => {
  const pin = await readPage(pinUrl);
  return pin?.visibility === "visible" && Number.isInteger(pin.loads) && pin;
});
const rounds = [];
for (let i = 0; pinA && i < 5; i++) {
  const overUrl = `${pages}/form.html?over-${i}`;
  const { targetId } = await browserCall("Target.createTarget", { url: overUrl });
  const covered = !!targetId && await poll(async () => {
    const [over, pin] = await Promise.all([readPage(overUrl), readPage(pinUrl)]);
    return over?.id === targetId && over.visibility === "visible" && pin?.visibility === "hidden";
  });
  const { targetInfos: roundTargets = [] } = await browserCall("Target.getTargets");
  const context = roundTargets.find((t) => t.targetId === targetId)?.browserContextId;
  const { success } = targetId ? await browserCall("Target.closeTarget", { targetId }) : {};
  const closed = !!success && await poll(async () => !(await instance.pageTarget((t) => t.id === targetId)));
  let pin;
  const shown = closed && await poll(async () => {
    pin = await readPage(pinUrl);
    return pin?.visibility === "visible" && Number.isInteger(pin.loads);
  });
  rounds.push({ covered, context, closed, shown, pin });
  if (!covered || context !== workContext || !closed || !shown) break;
}
check("a pinned tab's page, shown again after a tab over it closed (5 times), is the same page, loaded once",
  !!workContext && pinA?.loads === 1 && rounds.length === 5 && rounds.every(({ covered, context, closed, shown, pin }) =>
    covered && context === workContext && closed && shown && pin.id === pinA.id && pin.loads === 1 && pin.documentStart === pinA.documentStart),
  JSON.stringify({ pinSelected, workContext, first: pinA || await readPage(pinUrl), rounds }));
async function shownPage() {
  for (const t of (await instance.targets()).filter((t) => t.type === "page" && t.url.startsWith("http") && !t.url.endsWith("?home"))) {
    const { result } = await onPage(t, "Runtime.evaluate", { expression: "document.visibilityState", returnByValue: true });
    if (result?.value === "visible") return t.url;
  }
}
const numbered = [];
for (const [key, code] of [["⌘2", 19], ["⌘9", 25], ["⌘1", 18]]) {
  execFileSync(process.env.SMOKE_KEYS, [pid, String(code), "c"]);
  await sleep(1500);
  numbered.push([key, await shownPage()]);
}
const [two, nine, one] = numbered.map(([, url]) => url);
checkKeys("⌘2, ⌘9 and ⌘1 select the sidebar's second, last and first (pinned) tab",
  /\?pin-a$/.test(one ?? "") && !!two && !!nine && new Set([one, two, nine]).size === 3 && !/\?pin-a$/.test(two),
  numbered.map(([key, url]) => `${key} ${url?.replace(/^.*\//, "") ?? "nothing shown"}`).join(", "));

await send("Page.bringToFront");
await sleep(800);

await evaluate(`new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(() => {
  const b = document.querySelector("#c").getBoundingClientRect();
  r(b.width > 0 && b.height > 0);
})))`);
await click("#c", "right");
const menuLog = () => {
  try {
    return readFileSync(`${process.env.SMOKE_DATA}/activation.log`, "utf8").match(/context menu \(not shown\): (.*)/)?.[1];
  } catch {
    return undefined;
  }
};
let logged, menu;
for (const start = Date.now(); !logged && !menu && Date.now() - start < 3000; ) {
  logged = menuLog();
  menu = logged ? undefined : windows().find((w) => level(w) === 101);
}
check(
  "right-click shows the context menu",
  (logged && /Paste/.test(logged)) || !!menu,
  logged ? `logged: ${logged.slice(0, 80)}` : menu ? `layer ${menu.layer}` : "no menu",
);

await go(`${pages}/video.html`);
await send("Runtime.evaluate", { expression: "v.play().then(() => v.requestPictureInPicture())", awaitPromise: true, userGesture: true });
const pipClick = () => {
  try {
    return JSON.parse(readFileSync(`${process.env.SMOKE_DATA}/pip-button-selftest.json`, "utf8"));
  } catch {
    return undefined;
  }
};
let closed;
for (const start = Date.now(); !closed && Date.now() - start < 8000; await sleep(250)) closed = pipClick();
const before = await evaluate("v.currentTime");
await sleep(1000);
const after = await evaluate("({ paused: v.paused, time: v.currentTime, pip: !!document.pictureInPictureElement })");
check(
  "closing the Picture in Picture window pauses its video",
  !!closed?.closed && !after?.pip && after?.paused === true && after.time === before,
  closed ? `closed ${closed.closed}, paused ${after?.paused}, ${before?.toFixed(2)} → ${after?.time?.toFixed(2)} s` : "no close click",
);
check(
  "a click on the Picture in Picture window doesn't activate the app",
  closed?.preventsActivation === true && closed?.activations === 0,
  closed ? `tag ${closed.preventsActivation}, activations ${closed.activations}` : "no close click",
);

execFileSync(process.env.SMOKE_KEYS, [pid, "18", "t"]);
let homeContext;
for (const start = Date.now(); !homeContext && Date.now() - start < 8000; await sleep(500)) {
  homeContext = (await browserCall("Target.getTargets")).targetInfos?.find((t) => t.type === "page" && t.url.endsWith("?home"))?.browserContextId;
}
checkKeys("Personal's pages run in Personal's profile when Work was the last used", !!homeContext && !!workContext && homeContext !== workContext,
  `personal ${homeContext}, work ${workContext}`);

const hangEvents = async () =>
  (await instance.eval("return Object.values(ac.pageState.getState().pages).filter((p) => p.unresponsive).length", { timeout: 10000 })) ?? 0;
let hang;
try {
  const { targetId: busyId } = await browserCall("Target.createTarget", { url: `${pages}/busy.html` });
  await sleep(4000);
  const before = await hangEvents();
  const busy = await instance.page((t) => t.id === busyId, { timeout: 0 });
  for (const type of ["mousePressed", "mouseReleased"])
    quietly(busy, "Input.dispatchMouseEvent", { type, x: 200, y: 200, button: "left", clickCount: 1 });
  await sleep(300);
  busy.close();
  const start = Date.now();
  while (!hang && Date.now() - start < 28000) {
    await sleep(1000);
    if ((await hangEvents()) > before) hang = `${Math.round((Date.now() - start) / 1000)} s after a click`;
  }
  await browserCall("Target.closeTarget", { targetId: busyId });
} catch (error) {
  console.log(`note: ${error.message}`);
}
check("a page that stops responding is reported (Page Unresponsive)", !!hang, hang ?? "no unresponsive event within 28 s");

const newTabId = await (async () => {
  const before = await instance.eval(`return ac.store.getState().tabs ? Object.keys(ac.store.getState().tabs) : [];`).catch(() => []);
  execFileSync(process.env.SMOKE_KEYS, [pid, "17", "c"]);
  for (const end = Date.now() + 5000; Date.now() < end; await sleep(200)) {
    const now = await instance.eval(`return Object.keys(ac.store.getState().tabs);`).catch(() => []);
    const added = now.filter((id) => !before.includes(id));
    if (added.length) return added[0];
  }
  return null;
})();
await sleep(1500);
const firstUrl = `${pages}/form.html?from-new-tab`;
let newTabHistory = null;
if (newTabId) {
  await instance.eval(`ac.store.getState().navigate(${JSON.stringify(newTabId)}, ${JSON.stringify(firstUrl)}); return true;`).catch(() => null);
  for (const end = Date.now() + 10000; !newTabHistory && Date.now() < end; await sleep(250)) {
    const t = (await instance.targets()).find((x) => x.type === "page" && x.url === firstUrl);
    if (t) newTabHistory = (await onPage(t, "Page.getNavigationHistory")).entries ?? null;
  }
}
const newTabBack = newTabId ? await instance.eval(`return !!ac.store.getState().live[${JSON.stringify(newTabId)}]?.canGoBack;`).catch(() => null) : null;
checkKeys("the first page opened from ⌘T has no Back (the prewarmed about:blank isn't in its history)",
  newTabHistory?.length === 1 && newTabBack === false,
  newTabId ? `${newTabHistory ? newTabHistory.map((e) => e.url.replace(/^.*\//, "")).join(" → ") : "page never loaded"}; canGoBack ${newTabBack}` : "⌘T made no tab");
if (newTabId) await instance.eval(`ac.store.getState().closeTab(${JSON.stringify(newTabId)}); return true;`).catch(() => null);

const linkUrl = `${pages}/form.html?from-another-app`;
const linkWindow = `const s = ac.store.getState();
  return Object.values(s.windows).find((w) => w.kind === "small" && s.tabs[w.tabIds[0]]?.url === ${JSON.stringify(linkUrl)})?.id ?? null;`;
let linked = null;
let linkedPage = false;
try {
  execFileSync(process.env.SMOKE_GURL, [String(pid), linkUrl]);
  for (const end = Date.now() + 10000; !(linked && linkedPage) && Date.now() < end; await sleep(250)) {
    linked = await instance.eval(linkWindow, { timeout: 5000 }).catch(() => null);
    linkedPage = (await instance.targets()).some((t) => t.type === "page" && t.url === linkUrl);
  }
} catch (error) {
  console.log(`note: ${error.message}`);
}
check(`a link from another app (a GURL Apple Event) opens in Little ${product}`, !!linked && linkedPage,
  linked ? `${linked}${linkedPage ? "" : ", but no page loaded"}` : `no Little ${product} within 10 s`);

const failed = results.filter((r) => !r.ok).length;
console.log(`\n${results.length - failed}/${results.length} passed`);
process.exit(failed ? 1 : 0);
