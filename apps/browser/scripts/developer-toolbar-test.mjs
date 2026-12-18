const HELP = `Checks the Developer Mode toolbar and its edit-in-place.

  node apps/browser/scripts/developer-toolbar-test.mjs <Debug Solara.app> [--keep DIR]

A hidden instance on a page served from 127.0.0.1, which is in Developer Mode by default. For light and dark it snapshots the window at rest and with the URL being
edited (⌘L), and checks:
  - Chromium's level for the loopback page is NONE and the field shows no red not-secure badge;
  - the URL's ink box doesn't move (1 px at 2x) when editing starts;
  - ⌘L opens no command bar, typed text and Return navigate the tab, Escape leaves the URL as it was;
  - the stripes cover the toolbar band from its top to its bottom, across its width.
Exits 1 on any failure.`;

import assert from "node:assert/strict";
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, unlinkSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { inflateSync } from "node:zlib";
import { launch, session, sleep } from "../../../scripts/lib/instance.mjs";
import { windowFixture } from "../../../scripts/lib/window-fixture.mjs";
import { developerPage } from "../../../scripts/lib/fixture-html.mjs";

const argv = process.argv.slice(2);
if (!argv.length || argv.includes("-h") || argv.includes("--help")) {
  console.log(HELP);
  process.exit(argv.length ? 0 : 2);
}
const app = resolve(argv[0]);
const scratch = argv.includes("--keep") ? resolve(argv[argv.indexOf("--keep") + 1]) : mkdtempSync(join(tmpdir(), "ac-developer-toolbar-"));

mkdirSync(scratch, { recursive: true });

function readPng(path) {
  const buf = readFileSync(path);
  let width = 0, height = 0, channels = 4;
  const idat = [];
  for (let at = 8; at < buf.length; ) {
    const length = buf.readUInt32BE(at), type = buf.toString("ascii", at + 4, at + 8);
    if (type === "IHDR") {
      width = buf.readUInt32BE(at + 8);
      height = buf.readUInt32BE(at + 12);
      channels = { 2: 3, 6: 4 }[buf[at + 17]];
    } else if (type === "IDAT") idat.push(buf.subarray(at + 8, at + 8 + length));
    at += 12 + length;
  }
  const raw = inflateSync(Buffer.concat(idat));
  const stride = width * channels;
  const data = Buffer.alloc(stride * height);
  for (let y = 0; y < height; y++) {
    const filter = raw[y * (stride + 1)];
    for (let x = 0; x < stride; x++) {
      const v = raw[y * (stride + 1) + 1 + x];
      const a = x >= channels ? data[y * stride + x - channels] : 0;
      const b = y ? data[(y - 1) * stride + x] : 0;
      const c = x >= channels && y ? data[(y - 1) * stride + x - channels] : 0;
      const p = a + b - c, pa = Math.abs(p - a), pb = Math.abs(p - b), pc = Math.abs(p - c);
      const pred = [0, a, b, (a + b) >> 1, pa <= pb && pa <= pc ? a : pb <= pc ? b : c][filter];
      data[y * stride + x] = (v + pred) & 255;
    }
  }
  return { width, height, channels, data };
}

const rgb = (png, x, y) => {
  const i = (y * png.width + x) * png.channels;
  return [png.data[i], png.data[i + 1], png.data[i + 2]];
};
const lum = ([r, g, b]) => (0.2126 * r + 0.7152 * g + 0.0722 * b) / 255;

function inkBox(png, dark, [x0, y0, x1, y1]) {
  let left = Infinity, right = -1, top = Infinity, bottom = -1;
  for (let y = y0; y < y1; y++) for (let x = x0; x < x1; x++) {
    const c = rgb(png, x, y);
    if (Math.max(...c) - Math.min(...c) < 40 && (dark ? lum(c) > 0.6 : lum(c) < 0.45)) {
      left = Math.min(left, x); right = Math.max(right, x); top = Math.min(top, y); bottom = Math.max(bottom, y);
    }
  }
  return right < 0 ? null : { left, right, top, bottom };
}

function striped(png, scale, y, x0, x1) {
  const row = [];
  for (let x = Math.round(x0 * scale); x < Math.round(x1 * scale); x++) row.push(Math.round(lum(rgb(png, x, Math.round(y * scale))) * 1000));
  const period = Math.round(36 * scale);
  const lo = Math.min(...row), hi = Math.max(...row);
  if (hi - lo < 4) return { ok: false, spread: hi - lo };
  let same = 0, opposite = 0;
  for (let i = 0; i + period < row.length; i++) {
    same += Math.abs(row[i] - row[i + period]);
    opposite += Math.abs(row[i] - row[i + (period >> 1)]);
  }
  return { ok: same * 2 < opposite, spread: hi - lo };
}

function redPixels(png, [x0, y0, x1, y1]) {
  let n = 0;
  for (let y = y0; y < y1; y++) for (let x = x0; x < x1; x++) {
    const [r, g, b] = rgb(png, x, y);
    if (r > 200 && g < 120 && b < 120) n++;
  }
  return n;
}

const server = createServer((req, res) => {
  res.writeHead(200, { "content-type": "text/html" });
  res.end(developerPage(req.url));
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const base = `http://127.0.0.1:${server.address().port}`;

const windowId = "w1";
const startURL = `${base}/some/path?x=1`;
const otherURL = `${base}/other`;
const near = (a, b) => !!a && !!b && ["left", "right", "top", "bottom"].every((k) => Math.abs(a[k] - b[k]) <= 1);
let instance;
try {
  instance = await launch(app, {
    data: join(scratch, "data"), fresh: true, onboarded: true, probe: true,
    env: { SOLARA_REACT_NATIVE: "0" },
    session: session({
      windows: [{ id: windowId, frame: [80, 80, 1280, 800], activeTabIds: { default: "dev" } }],
      tabs: [{ id: "dev", url: startURL }],
      settings: { appearance: "light", addressBar: "toolbar" },
    }),
  });
  const window = windowFixture(instance, windowId);
  const backdropChecks = [];
  const press = (key, keyCode, modifiers = []) => instance.probe("input.key", {
    windowId, key, keyCode, modifiers, ...(modifiers.length ? { send: true } : { responder: true }),
  });
  const edit = async () => {
    await press("l", 37, ["command"]);
    const state = await instance.waitForSnapshot({ windowId }, ({ windows }) =>
      /NSTextView|NSTextField|FieldEditor|TextField/.test(windows[0]?.firstResponder));
    assert.equal(state.windows[0].panelOpen, false, "Cmd-L edits in place");
  };
  const capture = async (name) => {
    const result = await instance.probe("view.capture", { windowId }, { timeout: 10000 });
    const artifact = join(instance.data, result.artifact);
    const path = join(scratch, `${name}.png`);
    copyFileSync(artifact, path);
    unlinkSync(artifact);
    const image = readPng(path);
    assert.equal(image.width, result.width);
    assert.equal(image.height, result.height);
    return { image, scale: result.scale };
  };
  await window.until("loopback document loaded", (state) =>
    state.active === "dev" && state.tabs.dev.title === "dev" && state.live.dev?.isLoading === false);
  for (const appearance of ["light", "dark"]) {
    await window.settings({ appearance });
    await sleep(900);
    const security = await window.command("developerSecurity");
    assert.equal(security.chromium, "none", "loopback Chromium security level");
    const { image: rest, scale } = await capture(`${appearance}-rest`);
    await edit();
    await sleep(900);
    const { image: editing } = await capture(`${appearance}-edit`);
    await press("\u001b", 53);
    const field = [Math.round(336 * scale), Math.round(10 * scale), Math.round(rest.width - 200 * scale), Math.round(42 * scale)];
    assert.equal(redPixels(rest, field), 0, `${appearance}: no red not-secure badge`);
    const startInk = inkBox(rest, appearance === "dark", field);
    const editInk = inkBox(editing, appearance === "dark", field);
    assert.ok(near(startInk, editInk), `${appearance}: URL ink moved ${JSON.stringify({ startInk, editInk })}`);
    for (const y of [8, 44]) {
      backdropChecks.push({ appearance, y, ...striped(rest, scale, y, 300, rest.width / scale - 12) });
    }
  }

  await edit();
  assert.equal((await window.command("developerType", { text: otherURL })).delivered, true);
  await press("\r", 36);
  await window.until("Return navigates the selected tab", (state) => state.active === "dev" &&
    state.tabs.dev.url === otherURL && state.live.dev?.isLoading === false);
  const page = await instance.page("/other");
  assert.equal(await page.eval("location.href"), otherURL, "the renderer committed the typed URL");
  await edit();
  assert.equal((await window.command("developerType", { text: "junk" })).delivered, true);
  await press("\u001b", 53);
  await sleep(800);
  const final = await instance.snapshot({ windowId });
  assert.equal(final.windows[0].selectedTabId, "dev");
  assert.equal(final.windows[0].panelOpen, false);
  assert.equal(final.tabs.find((tab) => tab.id === "dev")?.url, otherURL, "Escape keeps the committed native URL");
  assert.equal(await page.eval("location.href"), otherURL, "Escape keeps the committed renderer URL");
  const missingStripes = backdropChecks.filter(({ ok }) => !ok);
  assert.deepEqual(missingStripes, [], "developer stripes fill the top and bottom of the toolbar in both appearances");
  console.log(`PASS Developer Mode toolbar (captures in ${scratch})`);
} finally {
  await instance?.quit();
  server.closeAllConnections();
  server.close();
}
