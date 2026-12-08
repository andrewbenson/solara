import assert from "node:assert/strict";
import { createServer } from "node:http";
import { mkdirSync, mkdtempSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { pageProbe } from "../../../scripts/lib/page-probe.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg || args.some((arg) => arg.startsWith("--") && arg !== "--keep-data")) {
  console.error(`usage: node download-magnet-test.mjs <Debug Solara.app> [--keep-data]

A real download from a local server into a scratch folder (SOLARA_DOWNLOADS_DIR), with DownloadMagnetView read
in process through SolaraHosted.downloadMagnet. The file icon flies once, about 0.7 s, from the page toward
the downloads target on an arc above the straight line, fades in and out, and settles with nothing left animating.`);
  process.exit(2);
}
const appPath = resolve(appArg);
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-download-magnet-"));
const rep = reporter(join(scratch, "download-magnet-test.log"), { name: "download-magnet-test" });

const server = createServer((req, res) => {
  if (req.url.startsWith("/file.bin")) {
    res.writeHead(200, { "content-type": "application/octet-stream", "content-disposition": 'attachment; filename="magnet-test.bin"' });
    return res.end(Buffer.alloc(64 * 1024, 7));
  }
  res.writeHead(200, { "content-type": "text/html" });
  res.end("<!doctype html><title>MAGNET</title><body style='background:#fff'>magnet</body>");
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const base = `http://127.0.0.1:${server.address().port}`;

const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [{ id: "a", url: `${base}/`, title: "MAGNET" }],
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
});

let app = null;
const untilSnapshot = async (what, accept, ms = 5000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    last = await app.snapshot({ windowId: "w1" }).catch((error) => ({ error: error.message }));
    if (!last.error && last.consistent && accept(last)) return last;
    await sleep(100);
  }
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};

try {
  const downloads = join(scratch, "downloads");
  mkdirSync(downloads, { recursive: true });
  app = await launch(appPath, {
    data: join(scratch, "data"), fresh: true, session: fixture, onboarded: true, probe: true,
    env: { SOLARA_DOWNLOADS_DIR: downloads },
    ready: false,
  });
  await pageProbe(app).waitForWindows("w1");
  rep.log(`native: pid ${app.pid}`);
  await rep.check("the native magnet flies to the downloads target and settles", () => magnetChecks(downloads));
} finally {
  await app?.quit();
  server.close();
  if (!keep) rmSync(join(scratch, "data"), { recursive: true, force: true });
  else rep.say(`data: ${scratch}`);
}
process.exit(rep.summary() ? 0 : 1);

async function magnetChecks(downloads) {
  const end = Date.now() + 10000;
  let mounted = null;
  while (Date.now() < end && !(mounted?.inWindow && mounted.size[0] > 0)) {
    mounted = await pageProbe(app).magnet("w1");
    if (!(mounted?.inWindow && mounted.size[0] > 0)) await new Promise((r) => setTimeout(r, 200));
  }
  assert.ok(mounted?.inWindow && mounted.size[0] > 0, `the native magnet view is mounted and laid out (${JSON.stringify(mounted)})`);
  assert.equal(mounted.flights, 0, "nothing flew before the download");

  const driver = pageProbe(app);
  const t0 = Date.now();
  const samples = [];
  await driver.openTab("w1", `${base}/file.bin`);
  do {
    const sample = { t: Date.now() - t0, d: await driver.magnet("w1") };
    samples.push(sample);
    const first = samples.find((sample) => sample.d?.flights > 0);
    if (sample.t > 8000 || (first && sample.t - first.t > 1400)) break;
    await sleep(25);
  } while (true);
  rep.log(`${samples.length} samples over ${samples.at(-1).t} ms`);

  const deadline = Date.now() + 10000;
  let download;
  do {
    download = await driver.downloads();
    if (download.some((item) => item.filename)) break;
    await sleep(100);
  } while (Date.now() < deadline);
  const got = download.find((d) => d.filename?.includes("magnet-test"));
  assert.ok(got, `the download reached the store (${JSON.stringify(download)})`);
  assert.ok(!got.path || got.path.startsWith(downloads), `downloaded to ${got.path}, not the scratch folder`);
  assert.ok(readdirSync(downloads).some((f) => f.startsWith("magnet-test")) || got.state !== "finished", "the finished file is in the scratch folder");
  const snapshot = await untilSnapshot("download in native store", (state) => state.downloads.count === download.length && state.downloads.finished === download.filter((item) => item.state === "finished").length);
  assert.equal(snapshot.downloads.count, download.length, "the summary agrees with the detailed download rows");

  const flight = samples.map((s) => s.d?.flight).find(Boolean);
  assert.ok(flight, "the native store update triggered a flight");
  const [sx, sy] = flight.start;
  const [tx, ty] = flight.target;
  const animating = samples.filter((s) => s.d?.animating);
  assert.ok(animating.length >= 3, `the icon animated (${animating.length} samples)`);
  const span = animating.at(-1).t - animating[0].t;
  assert.ok(span >= 400 && span <= 1100, `the flight lasted about 0.7 s (${span} ms)`);
  const visible = animating.filter((s) => s.d.opacity > 0.05);
  assert.ok(visible.length > 0, "the icon was visible mid-flight");
  assert.ok(animating.some((s) => s.d.opacity > 0.9), "it faded in to full opacity");
  const dist = (p) => Math.hypot(p[0] - tx, p[1] - ty);
  const along = visible.map((s) => s.d.position);
  assert.ok(dist(along.at(-1)) < dist(along[0]), `it moved toward the target (${JSON.stringify(along[0])} -> ${JSON.stringify(along.at(-1))}, target ${tx},${ty})`);
  const lift = Math.max(...along.map(([x, y]) => {
    const p = Math.abs(tx - sx) > 1 ? (x - sx) / (tx - sx) : (y - sy) / (ty - sy);
    return sy + (ty - sy) * p - y;
  }));
  assert.ok(lift > 20, `it flew on an arc above the straight line (${lift.toFixed(1)} pt at most)`);
  const last = samples.at(-1).d;
  assert.equal(last.flights, 1, "it flew once");
  assert.equal(last.animating, false, "nothing is left animating");
  assert.equal(last.flying, undefined, "the flight ended");
  assert.ok(Math.abs(last.restingPosition[0] - tx) <= 0.5 && Math.abs(last.restingPosition[1] - ty) <= 0.5, `it settled at the target (${last.restingPosition} vs ${tx},${ty})`);
  assert.equal(last.restingOpacity, 0, "it settled faded out");
  rep.log(`native flight ${span} ms, arc ${lift.toFixed(1)} pt, ${flight.start} -> ${flight.target}`);
  return `native flight ${span} ms, arc ${lift.toFixed(1)} pt`;
}
