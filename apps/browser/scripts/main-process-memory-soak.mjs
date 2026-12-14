import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { homedir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { attach, session, sleep } from "../../../scripts/lib/instance.mjs";

const { positionals, values } = parseArgs({
  allowPositionals: true,
  options: {
    repetitions: { type: "string", default: "600" },
    "max-growth-mib": { type: "string", default: "28" },
    help: { type: "boolean" },
  },
});
if (values.help || positionals.length !== 2) {
  console.log("Usage: node apps/browser/scripts/main-process-memory-soak.mjs <Debug app> <new scratch directory> [--repetitions 600] [--max-growth-mib 28]");
  process.exit(values.help ? 0 : 64);
}
const [appPath, outputPath] = positionals.map(path => resolve(path));
const repetitions = Number(values.repetitions);
const maxGrowth = Number(values["max-growth-mib"]);
if (!Number.isSafeInteger(repetitions) || repetitions < 1 || !Number.isFinite(maxGrowth) || maxGrowth <= 0) {
  throw new Error("Repetitions must be a positive integer and maximum growth must be positive");
}

const ac = fileURLToPath(new URL("../../../scripts/agent/ac", import.meta.url));
const data = join(outputPath, "data");
const windowId = "w1";
let fixtureRequests = 0;
const fixture = createServer((request, response) => {
  if (request.url === "/icon.svg") {
    response.writeHead(200, { "Content-Type": "image/svg+xml" });
    response.end('<svg xmlns="http://www.w3.org/2000/svg" width="32" height="32"><circle cx="16" cy="16" r="14" fill="blue"/></svg>');
    return;
  }
  if (request.url === "/ephemeral") fixtureRequests++;
  response.writeHead(200, { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store" });
  const title = new URL(request.url, "http://127.0.0.1").pathname.slice(1);
  response.end(`<!doctype html><meta charset="utf-8"><title>${title}</title><link rel="icon" href="/icon.svg"><h1>${title}</h1>${"<p>Solara memory fixture</p>".repeat(200)}`);
});

function allowed(app) {
  if (existsSync(join(homedir(), "Workbench", "DISK-LOW"))) throw new Error("DISK-LOW");
  if (app?.exited) throw new Error(`Solara pid ${app.pid} exited`);
}

async function pause(ms, app) {
  const end = Date.now() + ms;
  while (Date.now() < end) {
    allowed(app);
    await sleep(Math.min(500, end - Date.now()));
  }
}

function footprint(app) {
  allowed(app);
  const output = execFileSync("footprint", ["--noCategories", "-f", "bytes", "-p", String(app.pid)], {
    timeout: 15000, encoding: "utf8",
  });
  const bytes = output.match(/^\s*phys_footprint:\s*(\d+) B/m)?.[1];
  if (bytes === undefined) throw new Error(`No physical footprint for Solara pid ${app.pid}`);
  return Number(bytes) / 1048576;
}

function pageCommand(app, action, args) {
  return app.probe("page.driver", { action, windowId, ...args }, { timeout: 10000 });
}

allowed();
mkdirSync(outputPath);
await new Promise((start, reject) => {
  fixture.once("error", reject);
  fixture.listen(0, "127.0.0.1", start);
});
let app;
let stopping = false;
for (const signal of ["SIGINT", "SIGTERM"]) process.on(signal, () => {
  if (stopping) return;
  stopping = true;
  fixture.close();
  try { if (app) execFileSync(ac, ["quit", data], { timeout: 20000, encoding: "utf8" }); } finally { process.exit(128 + (signal === "SIGINT" ? 2 : 15)); }
});
try {
  const base = `http://127.0.0.1:${fixture.address().port}`;
  const tabs = Array.from({ length: 3 }, (_, index) => ({ id: `tab-${index}`, url: `${base}/seed-${index}` }));
  const seed = join(outputPath, "session.json");
  writeFileSync(seed, JSON.stringify(session({ tabs })));
  console.log(execFileSync(ac, ["launch", appPath, "--data", data, "--env", "SOLARA_STALL_WATCHDOG=0",
    "--session", seed, "--onboarded"], { timeout: 95000, encoding: "utf8", env: { ...process.env, AC_UITEST_MAX_HOLD: "12" } }).trim());
  app = attach(data);
  for (const tab of [tabs[1], tabs[2], tabs[0]]) {
    await pageCommand(app, "activate", { tabId: tab.id });
    const page = await app.page(tab.url, { timeout: 15000 });
    page.close();
  }
  await pause(100000, app);
  const start = Date.now();
  const initialMiB = footprint(app);
  let nextSample = start + 30000;
  console.log(`pid=${app.pid} seconds=0 repetitions=0 footprint=${initialMiB.toFixed(2)} MiB`);
  for (let count = 1; count <= repetitions; count++) {
    if (Date.now() - start > 480000) throw new Error(`Only completed ${count - 1}/${repetitions} repetitions within 480s`);
    const before = fixtureRequests;
    const { id: tabId } = await pageCommand(app, "openTab", { url: `${base}/ephemeral` });
    if (!tabId) throw new Error("Could not open fixture tab");
    const deadline = Date.now() + 8000;
    while (fixtureRequests === before && Date.now() < deadline) await pause(25, app);
    if (fixtureRequests === before) throw new Error("New tab did not request the fixture");
    await pause(75, app);
    await pageCommand(app, "closeTab", { tabId });
    await pause(200, app);
    if (Date.now() >= nextSample) {
      const currentMiB = footprint(app);
      console.log(`pid=${app.pid} seconds=${((Date.now() - start) / 1000).toFixed(2)} repetitions=${count} footprint=${currentMiB.toFixed(2)} MiB`);
      nextSample += 30000;
    }
  }
  const finalMiB = footprint(app);
  const elapsed = ((Date.now() - start) / 1000).toFixed(2);
  const { tabIds } = await app.probe("window.fixture", { action: "view", windowId }, { timeout: 10000 });
  if (tabIds.length !== tabs.length || tabs.some(tab => !tabIds.includes(tab.id))) {
    throw new Error(`Expected the original three tabs after closing fixtures, found ${JSON.stringify(tabIds)}`);
  }
  const growth = finalMiB - initialMiB;
  console.log(`pid=${app.pid} seconds=${elapsed} repetitions=${repetitions} footprint=${finalMiB.toFixed(2)} MiB growth=${growth.toFixed(2)} MiB limit=${maxGrowth} MiB`);
  if (growth > maxGrowth) throw new Error("Main process footprint exceeded its growth limit");
} finally {
  fixture.close();
  if (app) console.log(execFileSync(ac, ["quit", data], { timeout: 20000, encoding: "utf8" }).trim());
}
