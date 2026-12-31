import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { appendFileSync, mkdirSync } from "node:fs";
import { createServer } from "node:http";
import { join, resolve } from "node:path";
import { settingsProbe } from "../../../scripts/lib/settings-probe.mjs";
import { acceptanceProbe } from "../../../scripts/lib/acceptance-probe.mjs";
import { launch, session, sleep } from "../../../scripts/lib/instance.mjs";

const [binary, output, mode] = process.argv.slice(2);
const settled = mode === "--settled";
assert(binary && output, "Pass a Debug app and a new scratch directory");
const root = resolve(output);
mkdirSync(root);
const extra = ["adguard-generic", "adguard-spyware-url", "adguard-popup-overlays", "easylist-chat", "easylist-newsletters"];
const server = createServer((req, res) => {
  res.setHeader("Cache-Control", "no-store");
  if (req.url.startsWith("/asset")) return res.end("void 0");
  res.setHeader("Content-Type", "text/html");
  res.end("<!doctype html><title>Fixture</title>" + Array.from({ length: 40 }, (_, i) =>
    `<article>Story ${i}</article><script defer src="/asset?${i}"></script>`).join(""));
});
await new Promise(resolve => server.listen(0, "127.0.0.1", resolve));
const origin = `http://127.0.0.1:${server.address().port}`;

async function poll(read) {
  for (const end = Date.now() + 45000; Date.now() < end; await sleep(100)) {
    const value = await read();
    if (value) return value;
  }
  throw new Error("Fixture or filters did not settle");
}

async function memory(app) {
  const targets = await (await fetch(`http://127.0.0.1:${app.port}/json/list`, { signal: AbortSignal.timeout(3000) })).json();
  if (!targets.some(t => t.type === "background_page" && t.url.startsWith("chrome-extension://fajbdaomknpkicfjcpipdmcpoamdmilh/"))) return { pid: null, rssKiB: null };
  const rows = execFileSync("ps", ["-axww", "-o", "pid=,ppid=,rss=,command="], { encoding: "utf8", timeout: 5000, maxBuffer: 16777216 })
    .split("\n").map(line => line.trim().split(/\s+/))
    .filter(row => +row[1] === app.pid && row.includes("--extension-process") && row.includes("--type=renderer"));
  if (rows.length !== 1) return { pid: null, rssKiB: null };
  return { pid: +rows[0][0], rssKiB: +rows[0][2] };
}

let commonLists;
const counts = new Map();

async function run(level, index) {
  const url = origin + "/first?" + index;
  const app = await launch(binary, { data: join(root, level), keepData: true, onboarded: true,
    session: session({ tabs: [{ id: "fixture", url }] }) });
  try {
    const driver = acceptanceProbe(() => app);
    const state = () => poll(async () => {
      const s = await driver.engine("getContentBlocker");
      return s?.enabled && s.stats.ready && s.stats.networkFilters > 0 && s;
    });
    if (index < 0) {
      await state();
      const settings = settingsProbe(app);
      await settings.open("privacy");
      await poll(async () => (await settings.ui("state")).pane === "privacy");
      const pick = async () => {
        assert((await settings.ui("blockingLevel", level === "strict" ? "Strict" : "Standard")).pending);
        return (await poll(async () => {
          const change = await settings.ui("filterListResult");
          return !change.pending && change;
        })).applied;
      };
      if (!(await pick())) {
        await sleep(1000);
        assert(await pick(), "The level was refused after the pane had loaded");
      }
      await settings.ui("close");
      await poll(async () => {
        const s = await driver.engine("getContentBlocker");
        return s?.enabled && s.stats.ready && extra.every(id => s.lists.some(l =>
          l.id === id && (level === "strict" ? l.enabled && l.filters > 0 : !l.enabled)));
      });
      if (settled) await sleep(80000);
      return;
    }
    const page = await app.page(url, { timeout: 30000 });
    try {
      const timing = path => poll(() => page.call(function (expected) {
        const nav = performance.getEntriesByType("navigation")[0];
        return location.href === expected && nav?.loadEventEnd > 0 && { start: performance.timeOrigin, loadMs: nav.loadEventEnd };
      }, [path]));
      const first = await timing(url);
      const s = await state();
      for (const list of s.lists) {
        if (list.category !== "regional") assert.equal(list.enabled, list.defaultOn || (level === "strict" && extra.includes(list.id)), list.id);
      }
      for (const id of extra) assert(s.lists.some(l => l.id === id && (level !== "strict" || l.filters > 0)), id);
      const common = s.lists.filter(l => l.enabled && !extra.includes(l.id)).map(l => l.id).sort();
      commonLists ??= common;
      assert.deepEqual(common, commonLists, "Baseline lists differ between runs");
      const filters = [s.stats.networkFilters, s.stats.cosmeticFilters];
      if (counts.has(level)) assert.deepEqual(filters, counts.get(level), "Filters changed during measurement");
      counts.set(level, filters);
      await page.send("Page.enable");
      const loads = [];
      for (let n = 0; n < 5; n++) {
        const next = origin + "/load?" + n;
        const loaded = new Promise(resolve => {
          const off = page.on("Page.loadEventFired", () => { off(); resolve(); });
        });
        await page.send("Page.navigate", { url: next });
        await Promise.race([loaded, sleep(10000).then(() => { throw new Error("Navigation timed out"); })]);
        loads.push((await timing(next)).loadMs);
      }
      await driver.engine("listTasks");
      await sleep(3000);
      const tasks = (await driver.engine("listTasks")).filter(t => t.type === "extension" && /ublock origin/i.test(t.title));
      const usage = await memory(app);
      const footprintBytes = tasks.find(t => t.memory > 0)?.memory ?? null;
      assert(usage.rssKiB || footprintBytes, "Cannot attribute memory to uBlock");
      const row = { index, level, firstPageMs: first.start + first.loadMs - app.launchedAt, firstLoadMs: first.loadMs,
        loads, footprintBytes, ...usage, network: s.stats.networkFilters, cosmetic: s.stats.cosmeticFilters,
        lists: Object.fromEntries(s.lists.filter(l => l.enabled).map(l => [l.id, l.filters])) };
      appendFileSync(join(root, "runs.jsonl"), JSON.stringify(row) + "\n");
      console.log(JSON.stringify(row));
    } finally { page.close(); }
  } finally { assert.equal((await app.quit()).how, "quit"); }
}

try {
  await run("standard", -1);
  await run("strict", -1);
  const order = ["standard", "strict", "strict", "standard"];
  for (let i = 0; i < 12; i++) await run(order[i % 4], i);
} finally { server.close(); }
