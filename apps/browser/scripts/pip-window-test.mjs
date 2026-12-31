import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { createHash, X509Certificate } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { createServer as createHttpsServer } from "node:https";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { frontApp, launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { pageProbe } from "../../../scripts/lib/page-probe.mjs";

const args = process.argv.slice(2);
const positionals = args.filter((arg) => !arg.startsWith("--"));
if (args.includes("--help") || positionals.length !== 2) {
  console.log("usage: node pip-window-test.mjs <Debug Solara.app> <output-directory> [--before | --captions-only]");
  process.exit(args.includes("--help") ? 0 : 2);
}
const before = args.includes("--before");
const captionsOnly = args.includes("--captions-only");
const output = resolve(positionals[1]);
mkdirSync(output, { recursive: true });
const data = join(mkdtempSync(join(output, "data-")), "instance");
const rep = reporter(join(output, "pip-window-test.log"), { name: "pip-window-test" });
const evidence = { mode: before ? "baseline" : "fixed", spaceChange: "in-process notification simulation", accessibility: "AppKit geometry permissions and external AXUIElement setter outcomes are observed when already trusted; the probe never requests permission", frontBefore: frontApp(), snapshots: [], placements: [], zoom: [], swipes: [], externalAX: [] };
const axProbe = join(output, "pip-ax-probe");
const fixture = `<!doctype html><title>PiP window fixture</title><body><canvas id="c" width="640" height="360"></canvas><video id="v" muted playsinline></video><script>
const canvas = document.getElementById("c");
const context = canvas.getContext("2d");
let count = 0;
function paint() {
  context.fillStyle = count++ % 2 ? "#315a85" : "#294b70";
  context.fillRect(0, 0, canvas.width, canvas.height);
  context.fillStyle = "white";
  context.font = "28px sans-serif";
  context.fillText("PiP placement " + count, 24, 70);
}
paint();
setInterval(paint, 40);
v.srcObject = canvas.captureStream(25);
window.openVideo = async () => { await v.play(); await v.requestPictureInPicture(); return "video opened"; };
window.openClip = async () => {
  if (document.pictureInPictureElement) await document.exitPictureInPicture();
  if (!v.src) {
    v.srcObject = null;
    v.muted = false;
    v.loop = true;
    v.src = "/clip.mp4?transport";
  }
  await v.play();
  await v.requestPictureInPicture();
  return "clip opened";
};
window.openDocument = async () => {
  window.pipDocument = await documentPictureInPicture.requestWindow({width: 360, height: 220});
  pipDocument.document.body.textContent = "Document PiP placement fixture";
  return "document opened";
};
</script>`;
const clip = readFileSync(join(dirname(fileURLToPath(import.meta.url)), "../../../.claude/skills/release/scripts/pages/clip.mp4"));
const captionFixtures = join(dirname(fileURLToPath(import.meta.url)), "fixtures/pip-captions");
const captionHosts = { native: "127.0.0.1", youtube: "www.youtube.com", netflix: "www.netflix.com" };
const transportClip = readFileSync(join(dirname(fileURLToPath(import.meta.url)), "fixtures/pip-transport.mp4"));
const captionClip = process.env.SOLARA_PIP_CAPTION_SAMPLE ? readFileSync(process.env.SOLARA_PIP_CAPTION_SAMPLE) : clip;
const serveFixture = (request, response) => {
  const movie = request.socket.encrypted ? captionClip : request.url === "/clip.mp4?transport" ? transportClip : clip;
  if (request.url === "/clip.mp4" || request.url === "/clip.mp4?transport") {
    const range = /^bytes=(\d*)-(\d*)$/.exec(request.headers.range ?? "");
    const from = range?.[1] ? Number(range[1]) : 0;
    const to = range?.[2] ? Math.min(Number(range[2]), movie.length - 1) : movie.length - 1;
    response.writeHead(range ? 206 : 200, { "content-type": "video/mp4", "accept-ranges": "bytes", "content-length": String(to - from + 1), ...(range ? { "content-range": `bytes ${from}-${to}/${movie.length}` } : {}) });
    return response.end(movie.subarray(from, to + 1));
  }
  const resources = { "/captions.vtt": "text/vtt", "/player.js": "text/javascript" };
  if (Object.hasOwn(resources, request.url)) {
    response.writeHead(200, { "content-type": resources[request.url] });
    return response.end(readFileSync(join(captionFixtures, request.url.slice(1))));
  }
  response.writeHead(200, { "content-type": "text/html", "cache-control": "no-store" });
  const source = /^\/(native|youtube|netflix)$/.exec(request.url)?.[1];
  response.end(source ? `<!doctype html><title>PiP captions fixture</title>${readFileSync(join(captionFixtures, source + ".html"), "utf8")}<script src="/player.js"></script>` : fixture);
};
const server = createServer(serveFixture);
let captionsServer;
let app;
let page;
const deadline = async (name, operation, timeout = 10000) => {
  const end = Date.now() + timeout;
  let last;
  while (Date.now() < end) {
    if (!app?.alive) throw new Error("the hidden instance exited");
    last = await operation();
    if (last) return last;
    await sleep(100);
  }
  throw new Error(`${name} timed out after ${timeout} ms; last=${JSON.stringify(last)}`);
};
async function startCaptionServer() {
  const certPath = join(dirname(data), "caption-cert.pem");
  const keyPath = join(dirname(data), "caption-key.pem");
  execFileSync("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2",
    "-subj", "/CN=127.0.0.1", "-keyout", keyPath, "-out", certPath], { stdio: "ignore", timeout: 5000 });
  const cert = readFileSync(certPath);
  captionsServer = createHttpsServer({ key: readFileSync(keyPath), cert }, serveFixture);
  await new Promise((accept, reject) => {
    captionsServer.once("error", reject);
    captionsServer.listen(0, "127.0.0.1", accept);
  });
  const spki = createHash("sha256").update(new X509Certificate(cert).publicKey.export({ type: "spki", format: "der" })).digest("base64");
  return `--ignore-certificate-errors-spki-list=${spki} --host-resolver-rules=MAP www.youtube.com 127.0.0.1, MAP www.netflix.com 127.0.0.1`;
}
const snapshots = () => app.probe("media.pipWindows");
const nativePiP = async () => (await app.probe("media.pipTabs"))["t-pip"] ?? null;
const action = (action) => app.probe("media.pipAction", { action });
async function current(kind) {
  return deadline(`${kind} PiP window`, async () => (await snapshots()).find((window) => window.visible && window[kind]));
}
function checkHidden(label, window) {
  const front = frontApp();
  assert.notEqual(front?.pid, app.pid, "Solara became the frontmost application");
  assert.equal(window.alpha, 0, "the test PiP window is visible to the owner");
  assert.equal(window.ignoresMouseEvents, true, "the test PiP window intercepts mouse events");
  evidence.snapshots.push({ label, front, window });
}
function checkSettings(window) {
  assert.equal(window.allSpaces, true);
  assert.equal(window.fullScreenAuxiliary, true);
  assert.equal(window.level, 3);
  if (before) return;
  assert.equal(window.canJoinAllApplications, true);
  assert.equal(window.canHide, false);
  assert.equal(window.activationIndependent, true);
  assert.equal(window.stationary, false, "a stationary window stays on the desktop and never shows in a full-screen Space");
  assert.equal(window.excludesWindowsMenu, true);
  assert.equal(window.disallowsTiling, true);
  assert.equal(window.role, "AXWindow");
  assert.equal(window.subrole, "AXFloatingWindow");
  assert.equal(typeof window.positionWritable, "boolean");
  assert.equal(typeof window.sizeWritable, "boolean");
}
async function zoom(kind) {
  const path = join(data, `pip-zoom-${kind}.json`);
  rmSync(path, { force: true });
  assert.equal(await action(`zoom:${kind}`), "started", `${kind}: native zoom test did not start`);
  const result = await deadline(`${kind} inactive PiP zoom`, () => existsSync(path) && JSON.parse(readFileSync(path, "utf8")), 15000);
  evidence.zoom.push({ kind, ...result });
  assert.equal(result.inactive, true, `${kind}: zoom test needs Solara inactive`);
  assert.ok(Array.isArray(result.steps) && result.steps.length > 0, `${kind}: no native zoom checks ran`);
  assert.ok(result.inputPaths?.some((path) => path.includes("NSWindow.sendEvent")), `${kind}: no window magnify dispatch`);
  assert.ok(result.inputPaths?.some((path) => path.includes("global routing")), `${kind}: no global routing coverage`);
  const failedSteps = result.steps.filter((step) => !step.pass);
  const firstEvent = result.windowEvents?.[0];
  const hit = firstEvent && { root: firstEvent.hitRoot, view: firstEvent.hitView, recognizer: firstEvent.recognizerView, ancestor: firstEvent.recognizerAncestor, valid: firstEvent.valid, consumed: firstEvent.localMonitorConsumed };
  assert.equal(failedSteps.length, 0, `${kind}: ${JSON.stringify({ hit, evidencePath: path, failedSteps: failedSteps.map((step) => step.step), recognizerAttempts: result.recognizerAttempts, recognizerActions: result.recognizerActions, expectedLimits: result.expectedLimits })}`);
  assert.ok(Array.isArray(result.windowEvents), `${kind}: missing native window gesture sequence`);
  assert.deepEqual(result.windowEvents.map((event) => event.phase), [1, 4, 8, 1, 4, 8], `${kind}: incomplete pinch/spread phases`);
  for (const event of result.windowEvents) {
    assert.equal(event.cgBacked, true, `${kind}: magnify has no CGEvent payload: ${JSON.stringify(event)}`);
    assert.equal(event.valid, true, `${kind}: magnify payload failed read-back: ${JSON.stringify(event)}`);
    assert.equal(event.windowNumber, event.expectedWindowNumber, `${kind}: magnify targets another window: ${JSON.stringify(event)}`);
    assert.equal(event.localMonitorConsumed, false, `${kind}: local monitor consumed the native gesture: ${JSON.stringify(event)}`);
    assert.equal(event.recognizerAncestor, true, `${kind}: magnify hit bypasses the recognizer view: ${JSON.stringify(event)}`);
  }
  assert.ok(result.recognizerAttempts?.some((attempt) => attempt.allowed), `${kind}: recognizer never accepted a window event`);
  assert.ok(result.recognizerActions?.some((action) => action.magnification < 0), `${kind}: recognizer never received pinch`);
  assert.ok(result.recognizerActions?.some((action) => action.magnification > 0), `${kind}: recognizer never received spread`);
  const settled = await current(kind);
  checkHidden(`${kind}-zoom-settled`, settled);
  checkSettings(settled);
  result.settled = settled;
  return result;
}
function rect(value) {
  const parts = /^\{\{([^,]+), ([^}]+)\}, \{([^,]+), ([^}]+)\}\}$/.exec(value);
  assert.ok(parts, `invalid AppKit frame: ${value}`);
  const [x, y, width, height] = parts.slice(1).map(Number);
  return { x, y, width, height };
}
async function swipe() {
  const original = await current("video");
  const state = await app.snapshot({ fields: ["windows.chromeWindowNumber", "root.chromeWindows"] });
  const number = state.windows.find(({ id }) => id === "w-pip")?.chromeWindowNumber;
  const browser = state.chromeWindows.find((window) => window.window === number && window.visible && window.hasRoot);
  assert.ok(browser, "the owned browser has no visible native window");
  const focus = (number) => action(`swipeFocus${number === undefined ? "" : `:${number}`}`).then(JSON.parse);
  const initialFocus = await focus();
  const { width, height } = rect(original.frame);
  const area = rect(original.visibleFrame);
  const startX = Math.round(area.x + (area.width - width) / 2);
  const startY = Math.round(area.y + (area.height - height) / 2);
  const scenarios = [
    ["simulated inactive application", 0],
    ["simulated active application with the browser window key", browser.window],
    ["simulated active application with PiP key", original.window],
  ];
  for (const [index, [label, key]] of scenarios.entries()) {
    const check = `video PiP moves on locally delivered phased precise scroll with ${label}`;
    if (key === original.window && !initialFocus.canBecomeKey) {
      rep.record(check, { skip: "the video PiP window cannot become key" });
      continue;
    }
    await rep.check(check, async () => {
      const result = { label, inputPath: "CGEvent-backed precise scroll posted to the hidden application's AppKit queue" };
      evidence.swipes.push(result);
      try {
        result.focus = await focus(key);
        assert.equal(result.focus.systemActive, false, "the test app took system focus");
        assert.equal(result.focus.throwEnabled, true, "the PiP move preference is disabled");
        assert.equal(result.focus.appActive, key !== 0);
        assert.equal(result.focus.keyWindow, key);
        assert.equal(result.focus.pipKey, key === original.window);
        assert.equal(await action(`frame:{{${startX + index * 10}, ${startY}}, {${width}, ${height}}}`), "started");
        result.start = await current("video");
        checkHidden("video-swipe-start", result.start);
        result.input = JSON.parse(await action("swipe:48,24,24,window"));
        assert.deepEqual(result.input.phases, [1, 4, 8]);
        assert.equal(result.input.precise, true);
        assert.equal(result.input.cgBacked, true);
        assert.equal(result.input.target, original.window);
        assert.equal(Math.abs(result.input.dx), 2);
        assert.equal(Math.abs(result.input.dy), 1);
        result.throw = await deadline("local monitor completed the swipe", async () => {
          const receipt = JSON.parse(await action("throw"));
          return receipt.lastSwipe.start === result.start.frame && !receipt.swiping ? receipt : null;
        });
        result.end = await current("video");
        checkHidden("video-swipe-end", result.end);
        assert.equal(result.throw.lastSwipe.cancelled, false);
        const start = rect(result.start.frame);
        const end = rect(result.end.frame);
        assert.ok(Math.abs(end.x - start.x) > 10 && Math.abs(end.y - start.y) > 10, `PiP did not move on both axes: ${result.start.frame} → ${result.end.frame}`);
        assert.deepEqual([end.width, end.height], [start.width, start.height], "scroll resized the window");
        return result;
      } finally {
        assert.equal(await action(`frame:${original.frame}`), "started");
        await focus(initialFocus.keyWindow);
      }
    });
  }
}
async function placement(kind) {
  if (before) return { baseline: true, note: "placement hook absent from baseline" };
  const result = JSON.parse(await action(`placement:${kind}`));
  evidence.placements.push({ kind, ...result });
  assert.ok(Array.isArray(result.steps) && result.steps.length > 0, "no native placement checks ran");
  for (const step of result.steps) assert.equal(step.pass, true, `${kind}: ${step.step}: ${JSON.stringify(step)}`);
  assert.equal(typeof result.placedFrame, "string", "native placement omitted its expected frame");
  assert.notEqual(result.chosenScreenID, undefined, "native placement omitted its selected display");
  await sleep(600);
  const settled = await current(kind);
  checkHidden(`${kind}-placement-settled`, settled);
  checkSettings(settled);
  assert.equal(settled.frame, result.placedFrame, `${kind}: PiP moved after lifecycle notifications settled`);
  assert.equal(settled.screenID, result.chosenScreenID, `${kind}: PiP changed displays after lifecycle notifications settled`);
  result.settled = settled;
  const probeRun = spawnSync("timeout", ["15", axProbe, String(app.pid), String(settled.window)], { encoding: "utf8", timeout: 16000 });
  if (probeRun.error) throw probeRun.error;
  const external = JSON.parse(probeRun.stdout);
  evidence.externalAX.push({ kind, ...external });
  assert.equal(probeRun.status, 0, JSON.stringify(external));
  if (external.skipped) rep.record(`${kind} external AX setter observation (level ${settled.level})`, { skip: external.skipped, evidence: external });
  else {
    await sleep(600);
    const afterExternal = await current(kind);
    checkHidden(`${kind}-external-ax-settled`, afterExternal);
    external.after = afterExternal;
    assert.equal(external.trusted, true);
    assert.equal(external.role, "AXWindow");
    assert.equal(external.subrole, "AXFloatingWindow");
    assert.equal(external.positionQueryStatus, 0);
    assert.equal(external.sizeQueryStatus, 0);
    assert.equal(typeof external.positionWritable, "boolean");
    assert.equal(typeof external.sizeWritable, "boolean");
    assert.equal(typeof external.positionWriteStatus, "number");
    assert.equal(typeof external.sizeWriteStatus, "number");
    assert.equal(external.geometryRead, true, "external AX geometry could not be read after attempted writes");
    assert.equal(typeof external.geometryChanged, "boolean");
    assert.equal(external.geometryRestored, true, "the AX probe could not restore the original geometry");
    assert.equal(afterExternal.frame, settled.frame, "the AX probe did not restore the PiP frame");
    assert.equal(afterExternal.screenID, settled.screenID, "the AX probe did not restore the PiP display");
    rep.say(`${kind}: observed external AX setters: ${JSON.stringify(external)}`);
  }
  if (!result.secondDisplay) rep.say(`SKIP ${kind}: second physical display is not connected`);
  return result;
}

async function windowChecks() {
  await deadline("canvas video metadata", () => page.eval("typeof openVideo === 'function' && v.readyState >= 2"));
  if (!before) {
    await rep.check("document PiP installs inactive zoom before any video PiP", async () => {
      assert.equal(await page.eval("openDocument()", { userGesture: true }), "document opened");
      await current("document");
      return zoom("document");
    });
    await page.eval("window.pipDocument?.close(); true");
    await deadline("initial document PiP closed", async () => !(await snapshots()).some((window) => window.visible && window.document));
  }
  await rep.check("video PiP window settings and hidden focus guard", async () => {
    assert.equal(await page.eval("openVideo()", { userGesture: true }), "video opened");
    await current("video");
    const window = await current("video");
    if (!before) await deadline("Swift owns the video PiP", () => nativePiP().then((kind) => kind === "video"));
    checkHidden("video-on", window);
    checkSettings(window);
    return window;
  });
  if (!before) await rep.check("video PiP pinch and command scroll resize while inactive", () => zoom("video"));
  if (before) rep.record("video PiP lifecycle placement", { skip: "the baseline has no placement hook" });
  else await rep.check("video PiP keeps its chosen display through simulated lifecycle notifications", () => placement("video"));
  const chrome = async () => JSON.parse(await action("chrome") || "null");
  await rep.check("Swift glass chrome takes over Chromium video controls", async () => {
    const state = await chrome();
    assert.ok(state?.glass, "Swift Liquid Glass chrome is missing");
    assert.equal(state.engineControlsHidden, true);
    for (const button of ["backToTab", "close", "minimize", "mute", "playPause"]) assert.ok(state.buttons[button]);
    assert.equal(state.hovered, false);
    const systemDark = spawnSync("defaults", ["read", "-g", "AppleInterfaceStyle"], { encoding: "utf8", timeout: 5000 }).stdout.trim() === "Dark";
    assert.equal(state.appearance, systemDark ? "dark" : "light", "the glass doesn't follow the system appearance");
    const window = await current("video");
    assert.equal(window.shadowRadius, "{12, 12}", "the PiP window lacks the standard window shadow");
    assert.equal(window.shadowOffset, "{0, 8}", "the PiP window lacks the standard window shadow");
    return { ...state, shadowRadius: window.shadowRadius, shadowOffset: window.shadowOffset };
  });
  const originalChromeFrame = (await current("video")).frame;
  const { x: chromeX, y: chromeY } = rect(originalChromeFrame);
  await action(`frame:{{${chromeX}, ${chromeY}}, {328, 185}}`);
  for (const appearance of ["light", "dark", "reduced"]) {
    await rep.check(`PiP chrome appearance and geometry (${appearance})`, async () => {
      const state = JSON.parse(await action(`chrome:${appearance}`) || "null");
      assert.ok(state?.hovered, "hover did not reveal the Swift chrome");
      assert.equal(state.appearance, appearance);
      assert.equal(state.glassVisible, appearance !== "reduced");
      assert.equal(state.opaqueControls, appearance === "reduced");
      assert.deepEqual(state.size, [328, 185], "the video crop differs from the WebKit reference");
      const [width, height] = state.size;
      const { close, backToTab, minimize, mute, playPause } = state.buttons;
      assert.deepEqual(close, [8, 8, 28, 28]);
      assert.deepEqual(backToTab, [width - 36, 8, 28, 28]);
      assert.deepEqual(minimize, [width - 70, 8, 28, 28]);
      assert.deepEqual(mute, [width - 36, height - (state.progress?.visible ? 64 : 36), 28, 28]);
      assert.deepEqual(playPause, [Math.round((width - 44) / 2), Math.round((height - 44) / 2), 44, 44]);
      const png = await action(`snapshot:glass-${appearance}`);
      assert.ok(existsSync(png), "PiP snapshot did not write a PNG");
      return { ...state, png };
    });
  }
  await action("chrome:rest");
  await action(`frame:${originalChromeFrame}`);
  await swipe();
  await rep.check("PiP background drag still throws into a corner", async () => {
    const original = await current("video");
    const { width, height } = rect(original.frame);
    const area = rect(original.visibleFrame);
    const x = Math.round(area.x + (area.width - width) / 2);
    const y = Math.round(area.y + (area.height - height) / 2);
    try {
      await action(`frame:{{${x}, ${y}}, {${width}, ${height}}}`);
      await action("chrome:light");
      const read = () => action("throw").then(JSON.parse);
      const beforeDrag = await read();
      assert.equal(await action("drag:72,36,9,8,0"), "started");
      const receipt = await deadline("the drag release reached PiP", async () => {
        const state = await read();
        return JSON.stringify(state.lastRelease) !== JSON.stringify(beforeDrag.lastRelease) ? state : null;
      });
      evidence.drag = receipt;
      assert.equal(receipt.lastRelease.thrown, true, JSON.stringify(receipt.lastRelease));
      const settled = await deadline("the thrown window reached its corner", async () => {
        const state = await read();
        return state.lastThrow.settledAfter ? state.lastThrow : null;
      });
      assert.equal((await current("video")).frame, settled.target);
      return settled;
    } finally {
      await action("chrome:rest");
      await action(`frame:${original.frame}`);
    }
  });
  const press = async (button) => {
    const receipt = await action(`chrome:press:${button}`);
    await sleep(300);
    evidence.presses = [...(evidence.presses ?? []), { button, receipt, chrome: await chrome() }];
    assert.equal(receipt, "clicked");
  };
  const open = async () => {
    if (!(await snapshots()).some((window) => window.visible && window.video)) {
      assert.equal(await page.eval("openClip()", { userGesture: true }), "clip opened");
      await current("video");
    }
    return deadline("the glass chrome on the clip", async () => {
      const state = await chrome();
      return state?.glass && state.engineControlsHidden ? state : null;
    });
  };
  const closed = () => deadline("the Swift control closed video PiP", async () => !(await snapshots()).some((window) => window.visible && window.video));
  await rep.check("PiP glass play and pause control the video", async () => {
    assert.equal(await page.eval("openClip()", { userGesture: true }), "clip opened");
    await deadline("the clip plays in PiP", () => page.eval("!v.paused && v.currentSrc.endsWith('/clip.mp4?transport') && document.pictureInPictureElement === v"));
    await open();
    await press("playPause");
    await deadline("video paused", () => page.eval("v.paused"));
    await press("playPause");
    await deadline("video playing again", () => page.eval("!v.paused"));
  });
  const resizeChrome = async (width) => {
    const height = Math.round(width * 9 / 16);
    await action(`frame:{{${chromeX}, ${chromeY}}, {${width}, ${height}}}`);
    await action("chrome:light");
    return deadline(`PiP content at ${width} pt with its timeline`, async () => {
      const state = await chrome();
      return state?.size[0] === width && state.progress?.visible ? state : null;
    });
  };
  await rep.check("PiP width thresholds at 279, 280, 399 and 400 pt", async () => {
    try {
      for (const width of [279, 280, 399, 400]) {
        const state = await resizeChrome(width);
        const expected = ["backToTab", "close", "minimize", "playPause"];
        if (width >= 280) expected.push("mute", "skipBack", "skipForward");
        assert.deepEqual(state.shown, expected.sort());
        assert.equal(state.progress.visible, true);
        assert.equal(state.progress.trackHeight, width < 280 ? 3 : 5);
        assert.equal(state.progress.timesVisible, width >= 400);
        if (width >= 400) {
          assert.match(state.progress.elapsed, /^\d+:\d{2}$/);
          assert.match(state.progress.remaining, /^−\d+:\d{2}$/);
        }
        assert.ok(state.progress.frame[1] > state.size[1] * 0.75);
        if (width >= 280) {
          assert.ok(state.buttons.skipBack[0] < state.buttons.playPause[0]);
          assert.ok(state.buttons.skipForward[0] > state.buttons.playPause[0]);
        }
      }
    } finally {
      await resizeChrome(400);
    }
  });
  await rep.check("PiP chrome snapshots at 420, 320 and 260 pt", async () => {
    const pngs = {};
    try {
      for (const width of [420, 320, 260]) {
        for (const appearance of ["light", "reduced"]) {
          await resizeChrome(width);
          await action(`chrome:${appearance}`);
          const png = await action(`snapshot:chrome-${width}-${appearance}`);
          assert.ok(existsSync(png), `no snapshot at ${width} pt (${appearance})`);
          pngs[`${width}-${appearance}`] = png;
        }
      }
    } finally {
      await resizeChrome(400);
    }
    evidence.chromeSnapshots = pngs;
    return pngs;
  });
  const atFraction = async (fraction) => {
    await deadline(`video position at ${fraction} of its duration`, () =>
      page.eval(`!v.seeking && Math.abs(v.currentTime - v.duration * ${fraction}) < 0.08`));
  };
  await rep.check("PiP clear glass backdrop is active above the remote video in each focus state", async () => {
    const video = await current("video");
    const snapshot = await app.snapshot({ fields: ["windows.chromeWindowNumber"] });
    const browser = snapshot.windows.find(({ id }) => id === "w-pip").chromeWindowNumber;
    const focus = (number) => action(`swipeFocus:${number}`).then(JSON.parse);
    const initial = await focus(0);
    const states = [[0, false, false], [browser, true, false]];
    if (initial.canBecomeKey) states.push([video.window, true, true]);
    try {
      const results = [];
      for (const [number, appActive, keyWindow] of states) {
        const focusState = await focus(number);
        assert.equal(focusState.systemActive, false);
        assert.equal(focusState.appActive, appActive);
        assert.equal(focusState.pipKey, keyWindow);
        await action("chrome:hover");
        const state = await chrome();
        assert.equal(state.hoveredControl, "close");
        assert.equal(state.appActive, appActive);
        assert.equal(state.keyWindow, keyWindow);
        assert.deepEqual(Object.keys(state.glassSurfaces).sort(), [...state.shown, "progress"].sort());
        for (const [name, surface] of Object.entries(state.glassSurfaces)) {
          assert.deepEqual(surface, { active: true, aboveVideo: true }, `${name}: ${JSON.stringify(state.glassSurfaces)}`);
        }
        results.push({ focusState, surfaces: state.glassSurfaces });
      }
      return { results, pipCanBecomeKey: initial.canBecomeKey };
    } finally {
      await focus(0);
      await action("chrome:light");
    }
  });
  const checkSkip = async (activate) => {
    const duration = await page.eval("v.duration");
    assert.ok(duration > 0);
    for (const direction of [-1, 1]) {
      await page.eval("v.pause(); v.currentTime = v.duration / 2; true");
      await atFraction(0.5);
      await activate(direction);
      await atFraction(Math.max(0, Math.min(1, 0.5 + direction * 10 / duration)));
    }
    return { duration };
  };
  await rep.check("PiP glass skip buttons seek backwards and forwards", () =>
    checkSkip((direction) => press(direction < 0 ? "skipBack" : "skipForward")));
  await rep.check("PiP left and right video thirds still skip", () =>
    checkSkip((direction) => action(direction < 0 ? "skipBack" : "skipForward")));
  await rep.check("PiP bottom progress bar seeks on click and drag at all widths", async () => {
    try {
      for (const width of [279, 280, 400]) {
        await resizeChrome(width);
        assert.equal(await action("chrome:scrub:0.25"), "clicked");
        await atFraction(0.25);
        assert.equal(await action("chrome:scrub:0.3,0.75"), "clicked");
        await atFraction(0.75);
      }
    } finally {
      await page.eval("v.play().then(() => true)");
      await resizeChrome(400);
    }
  });
  await rep.check("PiP glass mute toggles in both directions", async () => {
    const muted = await page.eval("v.muted");
    await press("mute");
    await deadline("mute toggled", async () => (await page.eval("v.muted")) !== muted);
    await press("mute");
    await deadline("mute toggled back", async () => (await page.eval("v.muted")) === muted);
  });
  await rep.check("PiP glass minimize keeps the video playing", async () => {
    await press("minimize");
    await closed();
    assert.equal(await page.eval("v.paused"), false);
  });
  await rep.check("PiP glass return selects the video's tab without pausing", async () => {
    await open();
    await pageProbe(app).openTab("w-pip", "about:blank");
    const active = async () => (await app.snapshot({ windowId: "w-pip", fields: ["windows.selectedTabId"] }))
      .windows.find(({ id }) => id === "w-pip")?.selectedTabId;
    await deadline("another tab selected", async () => (await active()) !== "t-pip");
    await press("backToTab");
    await closed();
    await deadline("the video tab selected", async () => (await active()) === "t-pip");
    assert.equal(await page.eval("v.paused"), false);
  });
  await rep.check("PiP glass close pauses the video", async () => {
    await open();
    await press("close");
    await closed();
    await deadline("video paused by Close", () => page.eval("v.paused"));
  });
  await page.eval("document.pictureInPictureElement ? document.exitPictureInPicture() : true");
  await deadline("video PiP closed", async () => !(await snapshots()).some((window) => window.visible && window.video));
  await rep.check("document PiP window settings and hidden focus guard", async () => {
    assert.equal(await page.eval("openDocument()", { userGesture: true }), "document opened");
    const window = await current("document");
    if (!before) await deadline("Swift owns the document PiP", () => nativePiP().then((kind) => kind === "document"));
    checkHidden("document", window);
    checkSettings(window);
    return window;
  });
  if (!before) await rep.check("document PiP pinch and command scroll resize while inactive", () => zoom("document"));
  if (before) rep.record("document PiP lifecycle placement", { skip: "the baseline has no placement hook" });
  else await rep.check("document PiP keeps its chosen display through simulated lifecycle notifications", () => placement("document"));
  await page.eval("window.pipDocument?.close(); true");
  await deadline("document PiP closed", async () => !(await snapshots()).some((window) => window.visible && window.document));
  if (!before) await deadline("Swift cleared the PiP", () => nativePiP().then((kind) => kind === null));
  await rep.check("hidden instance never becomes the frontmost application", async () => {
    evidence.frontAfter = frontApp();
    assert.notEqual(evidence.frontAfter?.pid, app.pid);
    return { pid: app.pid, front: evidence.frontAfter };
  });
}

try {
  if (!before && !captionsOnly) execFileSync("timeout", ["30", "clang", "-fobjc-arc", "-fmodules", `-fmodules-cache-path=${join(output, "clang-module-cache")}`, "-framework", "AppKit", "-framework", "ApplicationServices", join(dirname(fileURLToPath(import.meta.url)), "pip-ax-probe.m"), "-o", axProbe], { encoding: "utf8", timeout: 31000 });
  await new Promise((accept, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", accept);
  });
  const url = `http://127.0.0.1:${server.address().port}/pip-window`;
  const switches = before ? undefined : await startCaptionServer();
  app = await launch(resolve(positionals[0]), {
    data, keepData: true, onboarded: true, probe: true,
    session: session({ windows: [{ id: "w-pip" }], tabs: [{ id: "t-pip", url }], settings: { protectedVideoInWebKit: false } }),
    switches, env: { SOLARA_ACCEPT_EXTERNAL_URLS: "1" }, ready: false,
  });
  page = await app.page(url);
  if (!captionsOnly) await windowChecks();
  if (!before) {
    for (const [source, host] of Object.entries(captionHosts)) {
      await rep.check(`PiP captions follow CC, cue timing and markup (${source})`, async () => {
        const target = `https://${host}:${captionsServer.address().port}/${source}`;
        await page.call((url) => { setTimeout(() => { location.href = url; }, 0); }, [target]);
        page.close();
        page = await app.page(target);
        await deadline(`${source} fixture ready`, () => page.eval("typeof enableCaptions === 'function'"));
        const read = async () => {
          const state = JSON.parse(await action("chrome") || "null");
          return state?.caption;
        };
        const expect = (label, text, enabled) => deadline(`${source}: ${label}`, async () => {
          const caption = await read();
          assert.ok(caption, "Swift PiP caption bar is missing");
          if (caption.text && caption.text !== "First & ready" && caption.text !== "Second cue") {
            throw new Error(`Unexpected cue ${JSON.stringify(caption.text)}`);
          }
          return caption.text === text && caption.visible === Boolean(text) && (enabled === undefined || caption.enabled === enabled);
        }, 4500);
        try {
          await page.eval("video.loop = true; video.play()", { userGesture: true, timeout: 15000 });
          await page.eval("video.requestPictureInPicture().then(() => true)", { userGesture: true });
          const opened = await current("video");
          rep.log({ opened, native: await nativePiP() });
          await page.eval("video.pause(); video.currentTime = 0.4; enableCaptions(true); true");
          const readable = await deadline("caption is readable from the PiP source page", () => page.eval(`document.pictureInPictureElement === video &&
            !video.seeking && (cue?.textContent || track?.track.activeCues?.[0]?.getCueAsHTML().textContent) || null`));
          assert.equal(readable, "First & ready");
          (evidence.captionSources ??= {})[source] = readable;
          await deadline("Swift video chrome ready", async () => Boolean(await action("chrome")));
          await expect("first cue with CC on", "First & ready", true);
          const first = JSON.parse(await action("chrome"));
          assert.equal(first.hovered, false, "captions require the pointer over PiP");
          const png = await action(`snapshot:captions-${source}`);
          assert.ok(existsSync(png), "caption snapshot did not write a PNG");
          await page.eval("enableCaptions(false); true");
          await expect("CC off during the cue", "", false);
          await page.eval("enableCaptions(true); true");
          await expect("CC back on", "First & ready", true);
          await page.eval("video.play(); true");
          await expect("gap between cues", "");
          await expect("second cue as video plays", "Second cue", true);
          await page.eval("video.pause(); changeCaptionMarkup(); true");
          await expect("markup changed and unrelated captions ignored", "");
          for (let i = 0; i < 4; i++) {
            assert.equal((await read()).text, "");
            await sleep(100);
          }
          return { png };
        } finally {
          await page.eval("document.pictureInPictureElement ? document.exitPictureInPicture() : true");
          await deadline("caption PiP closed", async () => !(await snapshots()).some((window) => window.visible && window.video));
        }
      });
    }
  }
} catch (error) {
  rep.record("PiP driver", { error });
} finally {
  page?.close();
  if (app) {
    try {
      evidence.quit = await app.quit({ timeout: 10000 });
      assert.ok(app.exited, "the hidden instance did not exit");
    } catch (error) {
      rep.record("hidden instance cleanup", { error });
    }
  }
  for (const listener of [server, captionsServer]) {
    if (listener?.listening) await new Promise((accept) => { listener.closeAllConnections(); listener.close(accept); });
  }
  evidence.results = rep.results;
  writeFileSync(join(output, "pip-window-results.json"), `${JSON.stringify(evidence, null, 2)}\n`);
}
const failures = rep.results.filter((result) => !result.ok);
const skipped = rep.results.filter((result) => result.skipped).length;
rep.say(`${rep.results.length - failures.length - skipped} passed, ${failures.length} failed, ${skipped} skipped; evidence: ${join(output, "pip-window-results.json")}`);
process.exit(failures.length ? 1 : 0);
