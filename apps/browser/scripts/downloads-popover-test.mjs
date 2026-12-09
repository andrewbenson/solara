import { copyFileSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error(`usage: node downloads-popover-test.mjs <Debug Solara.app> [--keep-data]

The native Downloads popover. Checks button placement,
card and list geometry, hover stability, View all downloads, click-away dismissal and Clear.`);
  process.exit(2);
}
const keep = args.includes("--keep-data");
const out = args.includes("--out") ? resolve(args[args.indexOf("--out") + 1]) : null;
if (out) mkdirSync(out, { recursive: true });
const scratch = mkdtempSync(join(tmpdir(), "ac-downloads-popover-"));
const rep = reporter(join(scratch, "downloads-popover-test.log"), { name: "downloads-popover-test" });
const files = Object.fromEntries(["one.zip", "two.pdf"].map((name) => [name, "x".repeat(10)]));
const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [{ id: "a", url: "about:blank", title: "BLANK" }],
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
});

let app;
const windowId = "w1";
const inspect = (action, args = {}) => app.probe("page.inspect", { action, windowId, ...args });
const click = ([x, y]) => app.probe("input.click", { windowId, x, y, asKey: true });
const until = async (what, read, accept, timeout = 8000) => {
  const end = Date.now() + timeout;
  let last;
  while (Date.now() < end) {
    last = await read();
    if (accept(last)) return last;
    await sleep(100);
  }
  throw new Error(`${what}: last state ${JSON.stringify(last)}`);
};
const nativeFrame = (frame) => frame && [frame.x, frame.y, frame.width, frame.height];
const untilSnapshot = async (what, accept, ms = 5000) => {
  const deadline = Date.now() + ms;
  let last;
  while (Date.now() < deadline) {
    last = await app.snapshot().catch((e) => ({ error: e.message }));
    if (!last.error && accept(last)) return last;
    await sleep(100);
  }
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};
const near = (a, b) => a && b && a.length === b.length && a.every((v, i) => Math.abs(v - b[i]) <= 0.5);
const centre = (f) => [Math.round(f[0] + f[2] / 2), Math.round(f[1] + f[3] / 2)];
const expected = (root, p, list) => {
  const arrowRoom = p.arrow === "none" ? 0 : 9;
  const height = list + arrowRoom;
  const y = p.bottom !== undefined ? root[1] + root[3] - p.bottom - height : root[1] + p.top;
  return [root[0] + p.left, y, p.width, height];
};

try {
  app = await launch(resolve(appArg), {
    data: join(scratch, "data"), session: fixture, files, onboarded: true, probe: true, ready: false,
  });
  await untilSnapshot("the window", (state) => state.windows.some(({ id, chromeWindowNumber }) => id === windowId && chromeWindowNumber !== null));
  const native = () => inspect("downloads");
  const setOpen = (open) => inspect("downloadsOpen", { open });
  const open = async () => { await inspect("seedDownloads"); await setOpen(true); };
  const close = () => setOpen(false);
  const gone = () => until("the panel goes", native, (value) => value === null, 4000);
  const shown = (control) => until("the native card", native, (value) => value?.card && value.opacity === 1 &&
    (!control || value.controls[control]), 4000);
  const address = (placement) => inspect("addressBar", { placement });
  const state = () => app.snapshot({ windowId });

  await rep.check("native-downloads-button", async () => {
    await open();
    const { button } = await shown();
    if (!button) throw new Error("the native panel has no Downloads button anchor");
    await close();
    await gone();
    await click(centre(button));
    await shown();
    await close();
    await gone();
    return { button };
  });

  for (const addressBar of ["toolbar", "sidebar"]) await rep.check(`native-frame-${addressBar}`, async () => {
    await address(addressBar);
    await sleep(600);
    await open();
    const d = await shown();
    const { placement: p, root, card, button } = d;
    const list = d.list[3];
    const shifts = await inspect("downloadHover");
    if (!shifts.hosts || !shifts.hovered || shifts.shifts.length) throw new Error(`hover shifts in the native list: ${JSON.stringify(shifts)}`);
    const snapshot = await untilSnapshot("native downloads card", (state) => state.windows.some((w) => w.id === "w1" && w.overlays.some((o) => o.kind === "downloads" && o.opacity === 1)));
    const overlay = snapshot.windows.find((w) => w.id === "w1")?.overlays.find((o) => o.kind === "downloads");
    if (!overlay.visible || !near(nativeFrame(overlay.frame), d.card) || !near(nativeFrame(overlay.list), d.list) ||
      ["View all downloads", "Clear"].some((id) => d.controls[id] && !overlay.controls.some((c) => c.id === id && near(nativeFrame(c.frame), d.controls[id]))) ||
      snapshot.downloads.finished !== 2) throw new Error(`native downloads ${JSON.stringify(overlay)} vs ${JSON.stringify(d)}`);
    if (!button || Math.abs(root[0] + p.left + p.arrowX - button[0] - button[2] / 2) > 0.5) {
      throw new Error(`the arrow misses the button: ${JSON.stringify({ p, root, button })}`);
    }
    const gap = p.arrow === "bottom" ? button[1] - card[1] - card[3] : card[1] - button[1] - button[3];
    if (Math.abs(gap - 1) > 0.5) throw new Error(`button-to-card gap ${gap} pt`);
    const want = expected(root, p, list);
    if (!near(card, want)) throw new Error(`card ${card}, want ${want} from ${JSON.stringify(p)} in ${root}`);
    if (addressBar === "sidebar" && p.bottom === undefined) throw new Error(`the panel opens downward with the address bar in the sidebar: ${JSON.stringify(p)}`);
    if (out) {
      const { artifact } = await app.probe("view.capture", { windowId });
      copyFileSync(join(app.data, artifact), join(out, `native-${addressBar}.png`));
      writeFileSync(join(out, `native-${addressBar}.json`), JSON.stringify({ card, list, p, root }, null, 2));
    }
    await close();
    await gone();
    return { card, list, arrow: p.arrow, bottom: p.bottom };
  });
  await address("toolbar");
  await sleep(600);

  await rep.check("native-gone-after-close", async () => {
    await gone();
    await untilSnapshot("native downloads closed", (state) => !state.windows.some((w) => w.overlays.some((o) => o.kind === "downloads" && o.visible)));
    return true;
  });

  await rep.check("native-view-all", async () => {
    await open();
    const d = await shown("View all downloads");
    await click(centre(d.controls["View all downloads"]));

    await gone();
    const opened = await untilSnapshot("native downloads page", (state) => state.tabs.some((t) => t.url && /downloads/.test(t.url)) &&
      !state.windows.some((w) => w.overlays.some((o) => o.kind === "downloads" && o.visible)));
    return { page: opened.tabs.find(({ url }) => /downloads/.test(url)).url };
  });

  await rep.check("native-click-away", async () => {
    await open();
    const d = await shown();
    const tabs = (await state()).windows.find(({ id }) => id === windowId).tabIds.length;
    const away = [Math.round(d.card[0] + d.card[2] + 200), Math.round(d.card[1] + d.card[3] / 2)];
    await click(away);
    await gone();
    const latest = await state();
    const after = [latest.windows.find(({ id }) => id === windowId).tabIds.length, latest.downloads.count];
    if (after[0] !== tabs || after[1] !== 2) throw new Error(`tabs ${tabs} -> ${after[0]}, downloads ${after[1]}`);
    const snapshot = await untilSnapshot("native downloads click-away", (state) => state.downloads.count === 2 &&
      !state.windows.some((w) => w.overlays.some((o) => o.kind === "downloads" && o.visible)));
    if (snapshot.windows.find((w) => w.id === "w1")?.tabIds.length !== after[0]) throw new Error(`native tab count ${JSON.stringify(snapshot.windows)}`);
    return { away };
  });

  await rep.check("native-clear", async () => {
    await open();
    const d = await shown("Clear");
    await click(centre(d.controls.Clear));
    await gone();
    await untilSnapshot("native downloads cleared", (state) => state.downloads.finished === 0 &&
      !state.windows.some((w) => w.overlays.some((o) => o.kind === "downloads" && o.visible)));
    return true;
  });
} catch (e) {
  rep.record("run", { error: e });
} finally {
  await app?.quit().catch(() => {});
  if (!keep && rep.disposable) rmSync(scratch, { recursive: true, force: true });
}
const failed = rep.results.filter((r) => !r.ok);
console.log(`${rep.results.length - failed.length}/${rep.results.length} passed${failed.length ? `; log ${rep.logFile}` : ""}`);
process.exit(failed.length ? 1 : 0);
