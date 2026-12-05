import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg || args.some((arg) => arg.startsWith("--") && arg !== "--keep-data" && arg !== "--stale-mirror")) {
  console.error(`usage: node tool-tour-test.mjs <Debug Solara.app> [--keep-data] [--stale-mirror]

Starts the native tool tour in a fresh window (1360×860) and clicks through it in-process: a click inside the spotlight
reaches the page, one on the dimmed rest does nothing, Next and Back step, Done ends it, and a skipped tour stays
gone.`);
  process.exit(2);
}
const appPath = resolve(appArg);
const keep = args.includes("--keep-data");
const staleMirror = args.includes("--stale-mirror");
const scratch = mkdtempSync(join(tmpdir(), "ac-tool-tour-"));
const data = join(scratch, "data");
const rep = reporter(join(scratch, "tool-tour-test.log"), { name: "tool-tour-test" });

const HELPERS = `
const shell = globalThis.expo.modules.SolaraApp;
`;

let app = null;
let windowId;
const run = (body) => app.eval(`${HELPERS}\n${body}`, { timeout: 20000 });
const start = () => run(`return shell.devWorkspaceMenuCommand(${JSON.stringify(windowId)}, "toolTour", null);`);
const click = (x, y) => run(`return shell.devClick(${JSON.stringify(windowId)}, { x: ${x}, y: ${y}, queued: true });`);
const untilSnapshot = async (what, accept, ms = 5000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    last = await app.snapshot().catch((error) => ({ error: error.message }));
    if (!last.error && accept(last)) return last;
    await sleep(100);
  }
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};
const nativeTour = (state) => state.windows.find((window) => window.id === windowId)?.tour;
const inside = ([x, y, width, height], point) =>
  point.x >= x && point.x < x + width && point.y >= y && point.y < y + height;
const assertNativeTour = async (what, expected) => {
  const state = await untilSnapshot(what, (snapshot) => {
    const tour = nativeTour(snapshot);
    return expected.active ? tour?.visible && tour.index === expected.index &&
      JSON.stringify(tour.stops) === JSON.stringify(expected.stops) : !tour || !tour.visible;
  });
  const tour = nativeTour(state);
  if (expected.active) {
    assert.equal(tour.index, expected.index, `${what}: native stop`);
    assert.deepEqual(tour.stops, expected.stops, `${what}: native anchors`);
  } else assert.ok(!tour || !tour.visible, `${what}: native tour remains visible`);
};
const measuredControl = async (label) => {
  const valid = (rect) => Array.isArray(rect) && rect.length === 4 && rect.every(Number.isFinite) && rect[2] > 0 && rect[3] > 0;
  const state = await untilSnapshot(`native tour ${label} control`, (snapshot) => {
    const tour = nativeTour(snapshot);
    if (!tour?.visible || !valid(tour.card) || !valid(tour.controls?.[label])) return false;
    const [x, y, width, height] = tour.controls[label];
    const [left, top, cardWidth, cardHeight] = tour.card;
    return x + width / 2 >= left && x + width / 2 <= left + cardWidth && y + height / 2 >= top && y + height / 2 <= top + cardHeight;
  });
  const tour = nativeTour(state);
  const [x, y, width, height] = tour.controls[label];
  const point = { x: x + width / 2, y: y + height / 2 };
  const [left, top, cardWidth, cardHeight] = tour.card;
  assert.ok(point.x >= left && point.x <= left + cardWidth && point.y >= top && point.y <= top + cardHeight, `${label}: measured control is inside the measured native callout`);
  rep.log(`${label} control ${JSON.stringify(tour.controls[label])}, card ${JSON.stringify(tour.card)}`);
  return { ...point, hole: tour.hole };
};
try {
  app = await launch(appPath, { data, onboarded: true, env: staleMirror ? {
    SOLARA_NATIVE_WINDOW_LAYOUT: "0", SOLARA_B3_MIRROR_TEST: "1",
  } : {} });
  rep.log(`instance: pid ${app.pid}, data ${data}`);
  await app.ready({ test: "return !!globalThis.expo?.modules?.SolaraApp?.devWorkspaceMenuCommand" });
  const snapshot = await untilSnapshot("browser window", (state) => state.windows.some((window) => window.kind === "browser"));
  windowId = snapshot.windows.find((window) => window.kind === "browser").id;
  if (staleMirror) {
    assert.equal(await run(`return expo.modules.SolaraWindowShell.nativeLayout(${JSON.stringify(windowId)});`), false);
    assert.equal(await run("return ac.pauseProfileWindowMirror();"), true);
  }
  await rep.check("the native tour steps, passes clicks through its spotlight and stays closed", () => tourChecks());
} finally {
  await app?.quit();
  if (!keep) rmSync(data, { recursive: true, force: true });
  else rep.say(`data: ${data}`);
}
process.exit(rep.summary() ? 0 : 1);

async function tourChecks() {
  await start();
  const started = { active: true, index: 0, stops: ["commandBar", "tabs", "sidebar", "split", "done"] };
  await assertNativeTour("tour start", started);

  await measuredControl("Next");
  const geometry = nativeTour(await app.snapshot());
  const [left, top, width, height] = geometry.hole;
  const spotlight = [left + 2, left + width - 2].map((x) => ({ x, y: top + height / 2 }))
    .find((point) => !inside(geometry.card, point) && !inside(geometry.target, point));
  assert.ok(spotlight && inside(geometry.hole, spotlight), "measured spotlight has a point outside the callout");
  const hole = await click(spotlight.x, spotlight.y);
  assert.notEqual(hole.hit, "ToolTourHost", "a click in the spotlight reaches the page");
  await assertNativeTour("spotlight click", started);
  const dim = await click(100, 600);
  assert.equal(dim.hit, "ToolTourHost", "a click on the dimmed page stays in the tour");
  await assertNativeTour("dim click", started);
  rep.log("spotlight passes clicks through, the dim swallows them");

  const steps = [
    ["Next on 1", "Next", 1],
    ["Back on 2", "Back", 0],
    ["Next on 1", "Next", 1],
    ["Next on 2", "Next", 2],
    ["Next on 3", "Next", 3],
    ["Next on 4 (inside the spotlight)", "Next", 4],
  ];
  for (const [label, control, index] of steps) {
    const { x, y, hole } = await measuredControl(control);
    if (index === 4) assert.ok(x >= hole[0] && x <= hole[0] + hole[2] && y >= hole[1] && y <= hole[1] + hole[3], "the split stop's measured Next is inside the spotlight");
    const after = await click(x, y);
    assert.equal(after.hit, "ToolTourHost", `${label} is hit-testable`);
    await assertNativeTour(`${label} (hit ${after.hit})`, { ...started, index });
    rep.log(`${label} → stop ${index + 1}`);
  }
  const donePoint = await measuredControl("Done");
  await click(donePoint.x, donePoint.y);
  await assertNativeTour("Done", { active: false });
  rep.log("Done ends it");

  await start();
  const skipPoint = await measuredControl("Skip Tour");
  await click(skipPoint.x, skipPoint.y);
  await assertNativeTour("Skip Tour", { active: false });
  await sleep(1500);
  assert.ok(!nativeTour(await app.snapshot())?.visible, "Skip Tour stays gone");
  rep.log("Skip Tour ends it, still gone 1.5 s later");
  return "5 stops, 6 steps, Done and Skip";
}
