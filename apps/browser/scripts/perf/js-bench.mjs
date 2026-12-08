#!/usr/bin/env node
// React Native fallback only. For shipped (React Native off) builds, use native-bench and ratchet run --own.
// JS/React benchmark for Solara on a production (Hermes) bundle: what each interaction costs the JS thread
// (React commits and renders, store updates, native→JS tasks, timers, document writes), counted by the opt-in probe
// in src/lib/perfProbe.ts. Gate recipe and the other benches: docs/perf/README.md.
//
//   node js-bench.mjs bundle <outDir> [--profiling 1]
//       Builds the production JS bundle of the current tree (metro, --dev false) and compiles it with
//       hermesc, as the Release build does. Prints sizes and the biggest packages. --profiling 1 bundles
//       React's profiling renderer, which times each component's render (render-bench.mjs uses it).
//   node js-bench.mjs run --app <Debug or Release Solara.app> --bundle <main.jsbundle> --label <name> [flags]
//       Clones the app (APFS clone), swaps in the bundle, and for each run seeds a fresh data folder
//       (seed.mjs: 200 tabs, 5000 history entries, 1000 bookmarks), launches a hidden instance, runs
//       the scenarios of bench-app.js through the dev harness and quits it. Writes <out>/<label>.json.
//       Native sidebar scenarios require native sidebar/pager ownership and test facilities with a scratch data dir.
//       Release hover needs the native devSetPointer notification path (older Release apps return false).
//       Debug apps use Metro; use Release with its matching production bundle for comparable JS costs.
//       The bundle must match the app's NATIVE_API_VERSION; a release's own is <app>/Contents/Resources/main.jsbundle.
//         --runs <n>           launches, one per run (default 5)
//         --scenarios <a,b>    of: startup, persistence, idle, typing, switchTabs, openClose, scroll, pageLoad, hover,
//                              profileSwipe, storeUpdate, idleLate (default all, in that order; startup must stay first)
//         --port <n>           the test page server's port (default 47817); instance CDP ports are 9500 + run + …
//         --out <dir>          default $AC_PERF_OUT or /tmp/ac-perf-js
//         --append 1           add these runs to an existing <label>.json (to interleave two builds' runs: alternate
//                              `run --runs 1 --append 1` between them)
//         --probe <options>    the probe's slower options, written into the perf-probe file: selectors (every store
//                              selector timed by call site), renders (why each component rendered), listeners
//         --lib <a.js,b.js>    the scenario files to load instead of bench-app.js, in order (a copy of another revision of
//                              it; ratchet-app.js adds the scenarios ratchet.mjs needs)
//         --native-work 1     gated Debug native work counters, with independent nativeWorkRevision; required samples fail if unavailable
//         --seed small         one window with one tab instead of the 200-tab session (the report's `seed` says which)
//         --trace 1            names anonymous timer callbacks by call site (slower: for finding, not timing)
//         --options '<json>'   options passed to every scenario (bench-app.js), e.g. '{"seconds":20}'
//   node js-bench.mjs compare <before.json> <after.json>
//       Prints a before/after table of medians, after a warning line when the two reports' probe or bench
//       revisions differ (their numbers count different things).
//   node js-bench.mjs summary <report.json>
//       Recomputes a report's summary from its raw results (older reports pick up new lines) and prints it.
//
// The app side is the opt-in probe in src/lib/perfProbe.ts, on only when the data folder holds a
// `perf-probe` file (the seed writes one).
//
// Scenarios on the native sidebar (bench revision 4):
//   scroll        native scrollTo, 60 steps to 2400 px and back, with 16 ms waits
//   hover         native row rects and devSetPointer, 24 rows with 60 ms waits, then off the sidebar
//   profileSwipe  nextProfile/previousProfile commands through the native pager, 1500 ms to settle each
//   storeUpdate   60 background loading-fact changes, 5 ms apart, through native page reports when live is owned
//   cenHover      the census variant of native row hover (14 rows, 150 ms per action)
// Native work can leave zero React counts; P.reset/read still record each interaction's JS work.
// The ratchet re-baselined only scroll.timers and hover.timers for revision 4; its other ceilings are 0.2.40's.
// Revision 6: hover counts each step from the pointer move to the end of its wait, without the bench's own sleep
// timer and promise steps, and a run records the scenarios that saw a locked screen (the ratchet leaves hover pending).
//
// Report (<out>/<label>.json):
//   { label, version (the app's CFBundleShortVersionString), bundle, bundleSize (bytes), when,
//     probeRevision   acPerf.revision of the bundle (PERF_PROBE_REVISION in perfProbe.ts; inferred for bundles from
//                     before it existed: 2 if the probe counts commitTasks, else 1). Mixed after --append: an array.
//     benchRevision   BENCH_REVISION below: this script's seed, scenarios, launch timing and network
//     results: [{ run, launchedAt (epoch ms before `open`, after the UI gate's wait), probeRevision, <scenario>: what
//                 acBench.run returned, screenLocked: the scenarios that ran while the screen was locked, if any,
//                 blocker: uBlock Origin's { allReadyAfter, urlhausEntries } at the end of the run, or null }]
//     Instances resolve only 127.0.0.1 and localhost (BENCH_ALLOW_NETWORK=1 lifts it): uBlock Origin then keeps its
//     bundled lists, where online it drew a urlhaus list of 122,620 or 548,835 entries by mirror and its memory followed.
//       startup      { marks: { bundleStart, bundleEnd, firstCommit, firstWindow, processStart }, stats }
//       idle, idleLate   { settled, stats }               scroll   { stats }
//       typing       { keys: [ms per key], items, stats }       switchTabs, hover, storeUpdate   { steps: [ms], stats }
//       openClose    { open: [ms], close: [ms], openStats, closeStats }
//       pageLoad     { runs: [{ loadMs, stats }] }              profileSwipe   { runs: [{ ms, stats }] }
//       persistence  { history|session|bookmarks: { ms, bytes } }
//       stats        acPerf.read(): counters keyed by name (commits, renders, mounts, hostUpdates, storeUpdates,
//                    listenerMs, tasks, taskMs, timers, timerMs, writes, writeBytes, writeMs, commitTasks, …)
//     summary: { lines: { "<scenario>.<metric>": { median, min, max, n } }, detail: { <scenario>: top offenders } } }

import { execFileSync, spawnSync } from "node:child_process";
import { cpSync, existsSync, mkdirSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { binaryOf, devtools, screenLocked, uiGateLaunching, uiGateWatch } from "../../../../scripts/lib/instance.mjs";
import { escapeHtml } from "../../../../scripts/lib/fixture-html.mjs";
import { resignForBench } from "./bench-signing.mjs";
import { stallLibrary, stallCheckpoint, measureStalls } from "./stall-watchdog.mjs";
import { writeSeed } from "./seed.mjs";
import { NATIVE_WORK_REVISION, nativeWorkCounts, validateNativeWork, validateNativeWorkAppend } from "./native-work.mjs";

const here = dirname(fileURLToPath(import.meta.url));
const appDir = resolve(here, "../..");
const repo = resolve(appDir, "../..");
const defaultOut = process.env.AC_PERF_OUT ?? "/tmp/ac-perf-js";
const BENCH_REVISION = 9;

const [command, ...rest] = process.argv.slice(2);
const flags = {};
const positional = [];
for (let i = 0; i < rest.length; i++) {
  if (rest[i].startsWith("--")) flags[rest[i].slice(2)] = rest[++i];
  else positional.push(rest[i]);
}

const median = (xs) => {
  const s = xs.filter((x) => typeof x === "number" && Number.isFinite(x)).sort((a, b) => a - b);
  if (!s.length) return null;
  const m = s.length >> 1;
  return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2;
};
const pct = (xs, p) => {
  const s = xs.filter(Number.isFinite).sort((a, b) => a - b);
  return s.length ? s[Math.min(s.length - 1, Math.floor(p * s.length))] : null;
};
const sum = (o) => Object.values(o ?? {}).reduce((a, b) => a + b, 0);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

export function bundle(outDir, { profiling = false } = {}) {
  mkdirSync(outDir, { recursive: true });
  const js = join(outDir, "main.js");
  const hbc = join(outDir, "main.jsbundle");
  const rn = join(repo, "node_modules/react-native-macos");
  execFileSync(
    process.execPath,
    [
      join(rn, "scripts/bundle.js"), "bundle", "--entry-file", "index.js", "--platform", "macos", "--dev", "false",
      "--minify", "false", "--bundle-output", js, "--sourcemap-output", `${js}.map`, "--assets-dest", join(outDir, "assets"),
      "--config-cmd", `'${process.execPath}' '${join(rn, "cli.js")}' config`,
    ],
    { cwd: appDir, stdio: ["ignore", "ignore", "inherit"], env: { ...process.env, ...(profiling ? { AC_REACT_PROFILING: "1" } : {}) } },
  );
  const hermesc = join(appDir, "macos/Pods/hermes-engine/destroot/bin/hermesc");
  execFileSync(hermesc, ["-emit-binary", "-max-diagnostic-width=80", "-O", "-out", hbc, js], { stdio: "inherit" });
  const sizes = { js: statSync(js).size, hbc: statSync(hbc).size, packages: packageSizes(js) };
  writeFileSync(join(outDir, "sizes.json"), JSON.stringify(sizes, null, 2));
  console.log(`JS ${(sizes.js / 1024).toFixed(0)} KB, Hermes bytecode ${(sizes.hbc / 1024).toFixed(0)} KB`);
  for (const [name, bytes] of Object.entries(sizes.packages).slice(0, 15)) console.log(`  ${(bytes / 1024).toFixed(0).padStart(6)} KB  ${name}`);
  return sizes;
}

function packageSizes(js) {
  const map = JSON.parse(readFileSync(`${js}.map`, "utf8"));
  const lines = readFileSync(js, "utf8").split("\n");
  const chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  const decode = (seg) => {
    const out = [];
    let value = 0;
    let shift = 0;
    for (const ch of seg) {
      const d = chars.indexOf(ch);
      value += (d & 31) << shift;
      if (d & 32) shift += 5;
      else {
        out.push(value & 1 ? -(value >> 1) : value >> 1);
        value = 0;
        shift = 0;
      }
    }
    return out;
  };
  const bytes = new Array(map.sources.length).fill(0);
  let source = 0;
  map.mappings.split(";").forEach((line, row) => {
    let col = 0;
    const segs = line ? line.split(",").map(decode) : [];
    const cols = segs.map((seg) => (col += seg[0]));
    const length = lines[row]?.length ?? 0;
    segs.forEach((seg, i) => {
      if (seg.length < 2) return;
      source += seg[1];
      bytes[source] += Math.max(0, (cols[i + 1] ?? length) - cols[i]);
    });
  });
  const byPackage = {};
  map.sources.forEach((src, i) => {
    const m = /node_modules\/((?:@[^/]+\/)?[^/]+)/.exec(src);
    const key = m ? m[1] : /(apps\/browser\/src|packages\/[^/]+)/.exec(src)?.[1] ?? "other";
    byPackage[key] = (byPackage[key] ?? 0) + bytes[i];
  });
  return Object.fromEntries(Object.entries(byPackage).sort((a, b) => b[1] - a[1]));
}

const PNG = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==", "base64");

const TONE = (() => {
  const rate = 8000;
  const samples = rate * 2;
  const wav = Buffer.alloc(44 + samples * 2);
  wav.write("RIFF", 0);
  wav.writeUInt32LE(36 + samples * 2, 4);
  wav.write("WAVEfmt ", 8);
  wav.writeUInt32LE(16, 16);
  wav.writeUInt16LE(1, 20);
  wav.writeUInt16LE(1, 22);
  wav.writeUInt32LE(rate, 24);
  wav.writeUInt32LE(rate * 2, 28);
  wav.writeUInt16LE(2, 32);
  wav.writeUInt16LE(16, 34);
  wav.write("data", 36);
  wav.writeUInt32LE(samples * 2, 40);
  for (let i = 0; i < samples; i++) wav.writeInt16LE(Math.round(Math.sin((2 * Math.PI * 440 * i) / rate) * 2000), 44 + i * 2);
  return wav;
})();


export function startServer(port) {
  let pending = 0;
  const server = createServer((req, res) => {
    const url = new URL(req.url, "http://localhost");
    if (url.pathname.startsWith("/img/") || url.pathname === "/favicon.ico") {
      const value = url.searchParams.get("d") ?? "0";
      const delay = Number(value);
      if (!/^\d+$/.test(value) || !Number.isInteger(delay) || delay < 0 || delay > 2000) {
        res.writeHead(400);
        return void res.end();
      }
      if (pending >= 128) {
        res.writeHead(503);
        return void res.end();
      }
      pending++;
      const release = () => {
        clearTimeout(timer);
        res.off("close", release);
        pending--;
      };
      const timer = setTimeout(() => {
        release();
        res.writeHead(200, { "content-type": "image/png", "cache-control": "no-store" });
        res.end(PNG);
      }, delay);
      res.once("close", release);
      return;
    }
    if (url.pathname === "/heavy") {
      const run = url.searchParams.get("run") ?? "";
      const runQuery = escapeHtml(new URLSearchParams({ r: run }).toString());
      const images = Array.from({ length: 40 }, (_, i) => `<img src="/img/${i}?${new URLSearchParams({ d: 40 + ((i * 37) % 900) })}&${runQuery}" width=40 height=40>`).join("");
      res.writeHead(200, { "content-type": "text/html", "cache-control": "no-store" });
      return void res.end(`<!doctype html><html><head><meta name="theme-color" content="#336699"><title>Loading ${escapeHtml(run)}</title>
<link rel="icon" href="/favicon.ico?${new URLSearchParams({ d: 300 })}&${runQuery}"></head><body><h1>Heavy page</h1>${images}
<script>let n=0;const t=setInterval(()=>{document.title='Heavy '+(++n);if(n>=5)clearInterval(t)},150);</script></body></html>`);
    }
    if (url.pathname === "/ticker") {
      res.writeHead(200, { "content-type": "text/html", "cache-control": "no-store" });
      return void res.end(`<!doctype html><html><head><title>Tick 0</title><link id=i rel="icon" href="/favicon.ico?t=0"></head>
<body><p>ticker</p><script>let n=0;setInterval(()=>{document.title='Tick '+(++n);if(n%3===0)document.getElementById('i').href='/favicon.ico?t='+n},1000);</script></body></html>`);
    }
    if (url.pathname === "/tone.wav") {
      res.writeHead(200, { "content-type": "audio/wav", "cache-control": "no-store" });
      return void res.end(TONE);
    }
    if (url.pathname === "/media") {
      res.writeHead(200, { "content-type": "text/html", "cache-control": "no-store" });
      return void res.end(`<!doctype html><html><head><title>Media</title></head><body><audio id=a src="/tone.wav" loop></audio></body></html>`);
    }
    if (url.pathname === "/long") {
      const rows = Array.from({ length: 400 }, (_, i) => `<p style="height:40px">Row ${i}</p>`).join("");
      res.writeHead(200, { "content-type": "text/html", "cache-control": "no-store" });
      return void res.end(`<!doctype html><html><head><title>Long page</title></head><body>${rows}</body></html>`);
    }
    const name = escapeHtml(url.pathname.split("/").pop());
    res.writeHead(200, { "content-type": "text/html", "cache-control": "no-store" });
    res.end(`<!doctype html><html><head><title>Page ${name}</title></head><body><p>${name}</p></body></html>`);
  });
  return new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(port, "127.0.0.1", () => resolve(server));
  });
}

function pidsOf(binary) {
  const r = spawnSync("ps", ["-ww", "-ax", "-o", "pid=", "-o", "command="], { encoding: "utf8", timeout: 5000 });
  return r.stdout
    .split("\n")
    .map((l) => /^\s*(\d+)\s+(.*)$/.exec(l))
    .filter((m) => m && (m[2] === binary || m[2].startsWith(`${binary} `)))
    .map((m) => Number(m[1]));
}
const alive = (pid) => {
  try {
    process.kill(pid, 0);
    return true;
  } catch {
    return false;
  }
};

export function writeSwitches(dataDir, text) {
  if (!text) return;
  const switches = {};
  for (const part of text.split(",")) {
    const [name, value] = part.split("=").map((x) => x.trim());
    if (name && value) switches[name] = !["off", "0", "false"].includes(value);
  }
  writeFileSync(join(dataDir, "switches-cache.json"), JSON.stringify({ version: 1, switches }));
}

export async function launch(app, dataDir, port, instrumentation = {}) {
  const binary = binaryOf(realpathSync(app));
  writeSwitches(dataDir, process.env.SOLARA_SWITCHES);
  if (pidsOf(binary).length) throw new Error(`an instance of ${app} is already running`);
  const env = {
    ...instrumentation,
    SOLARA_REACT_NATIVE: "1", SOLARA_BACKGROUND: "1", SOLARA_DRAW_WINDOWS: "1", SOLARA_DATA_DIR: dataDir, SOLARA_REMOTE_DEBUGGING_PORT: String(port),
    SOLARA_JS_LOCATION: `localhost:${process.env.METRO_PORT ?? 8081}`,
    SOLARA_NATIVE_BOOKMARKS: process.env.SOLARA_NATIVE_BOOKMARKS ?? "1",
    ...(process.env.SOLARA_SWITCHES ? { SOLARA_SWITCHES: process.env.SOLARA_SWITCHES } : {}),
    ...Object.fromEntries(Object.entries(process.env).filter(([k]) => ["SOLARA_NATIVE_SHELL", "SOLARA_NATIVE_PAGES_POOL", "SOLARA_NATIVE_TOP_STRIP", "SOLARA_NATIVE_BOOKMARKS_BAR", "SOLARA_NATIVE_BOOKMARKS", "SOLARA_NATIVE_SERVICES", "SOLARA_NATIVE_SIDEBAR_ADDRESS"].includes(k))),
  };
  await uiGateLaunching(binary);
  const launchedAt = Date.now();
  execFileSync("open", ["-g", "-n", ...Object.entries(env).flatMap(([k, v]) => ["--env", `${k}=${v}`]), app, "--args",
    ...(process.env.BENCH_ALLOW_NETWORK ? [] : ["--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1, EXCLUDE localhost"]),
    ...(process.env.BENCH_ALLOW_APP_NAP ? [] : ["-NSAppSleepDisabled", "YES"])]);
  for (let i = 0; i < 200; i++) {
    const [pid] = pidsOf(binary);
    if (pid) {
      uiGateWatch(pid, dataDir);
      return { pid, launchedAt };
    }
    await sleep(50);
  }
  throw new Error("app did not start");
}

const UBO_ID = "fajbdaomknpkicfjcpipdmcpoamdmilh";

export async function blockerState(port) {
  let session;
  try {
    const list = await (await fetch(`http://127.0.0.1:${port}/json/list`, { signal: AbortSignal.timeout(3000) })).json();
    const target = list.find((t) => t.type === "background_page" && t.url.startsWith(`chrome-extension://${UBO_ID}/`));
    if (!target) return null;
    session = await devtools(target);
    return JSON.parse(await session.eval(`JSON.stringify({ allReadyAfter: self.µBlock?.supportStats?.allReadyAfter ?? null, urlhausEntries: self.µBlock?.availableFilterLists?.["urlhaus-1"]?.entryCount ?? null })`, { timeout: 5000 }));
  } catch {
    return null;
  } finally {
    session?.close();
  }
}

export async function quit(pid) {
  if (!alive(pid)) return;
  process.kill(pid, "SIGTERM");
  for (let i = 0; i < 150 && alive(pid); i++) await sleep(100);
  if (alive(pid)) process.kill(pid, "SIGKILL");
}

let evalSeq = 0;
export async function evaluate(dataDir, pid, body, timeoutMs = 120_000) {
  const id = `bench-${process.pid}-${++evalSeq}`;
  writeFileSync(join(dataDir, "dev-eval.js"), `// ${id}\n${body}`);
  const file = join(dataDir, "dev-eval-result.json");
  const end = Date.now() + timeoutMs;
  while (Date.now() < end) {
    if (!alive(pid)) throw new Error("app exited");
    if (existsSync(file)) {
      try {
        const out = JSON.parse(readFileSync(file, "utf8"));
        if (out.id === id) {
          if (out.error) throw new Error(`in app: ${out.error}`);
          return out.result;
        }
      } catch (error) {
        if (String(error).includes("in app:")) throw error;
      }
    }
    await sleep(50);
  }
  throw new Error(`timed out: ${body.slice(0, 80)}`);
}

function smallSession(dataDir) {
  const file = join(dataDir, "session.json");
  const session = JSON.parse(readFileSync(file, "utf8"));
  const win = session.windows[0];
  const keep = win.activeTabIds[win.profileId];
  session.tabs = session.tabs.filter((t) => t.id === keep);
  session.groups = [];
  session.profiles = { [win.profileId]: session.profiles[win.profileId] };
  session.profileOrder = [win.profileId];
  win.tabIds = [keep];
  win.activeTabIds = { [win.profileId]: keep };
  writeFileSync(file, JSON.stringify(session));
}

const ALL = ["startup", "persistence", "idle", "typing", "switchTabs", "openClose", "scroll", "pageLoad", "hover", "profileSwipe", "storeUpdate", "idleLate"];

async function run() {
  const { app, bundle: jsbundle, label, runs = "5", port = "47817", out = defaultOut } = flags;
  if (!app || !jsbundle || !label) throw new Error("run needs --app, --bundle and --label");
  const scenarios = flags.scenarios ? flags.scenarios.split(",") : ALL;
  const file = join(out, `${label}.json`);
  const previous = flags.append && existsSync(file) ? JSON.parse(readFileSync(file, "utf8")) : null;
  if (previous) validateNativeWorkAppend(previous, !!flags["native-work"]);
  const clone = join(out, "apps", label, "Solara.app");
  rmSync(dirname(clone), { recursive: true, force: true });
  mkdirSync(dirname(clone), { recursive: true });
  execFileSync("cp", ["-cR", app, clone]);
  const swapped = join(clone, "Contents/Resources/main.jsbundle");
  cpSync(jsbundle, swapped);
  resignForBench(app, clone, { extra: ["com.apple.security.cs.allow-dyld-environment-variables"] });
  const watchdog = stallLibrary(join(out, "tools"));
  const version = execFileSync("/usr/libexec/PlistBuddy", ["-c", "Print CFBundleShortVersionString", join(clone, "Contents/Info.plist")], { encoding: "utf8" }).trim();
  const origin = `http://127.0.0.1:${port}`;
  const server = await startServer(Number(port));
  const libs = (flags.lib ? flags.lib.split(",") : [join(here, "bench-app.js")]).map((file) => readFileSync(file, "utf8"));
  const results = [];
  try {
    for (let r = 0; r < Number(runs); r++) {
      const dataDir = join(out, "data", `${label}-${flags.append ? `${Date.now()}-` : ""}${r}`);
      rmSync(dataDir, { recursive: true, force: true });
      writeSeed(dataDir, origin, version);
      if (scenarios.includes("persistence")) cpSync(join(dataDir, "history.json"), join(dataDir, "bench-persistence-history.json"));
      writeFileSync(join(dataDir, ".solara-probe-scratch"), "", { flag: "wx", mode: 0o600 });
      if (flags.seed === "small") smallSession(dataDir);
      if (flags.probe) writeFileSync(join(dataDir, "perf-probe"), flags.probe);
      const cdpPort = 9500 + r + (label.length % 50) * 10;
      const lockedAtLaunch = screenLocked();
      const { pid, launchedAt } = await launch(clone, dataDir, cdpPort, { DYLD_INSERT_LIBRARIES: watchdog });
      const result = { run: r, launchedAt, stalls: {} };
      try {
        let ready = false;
        for (let i = 0; i < 30 && !ready; i++) ready = await evaluate(dataDir, pid, "return 1;", 2000).then(() => true, (e) => (String(e).includes("exited") ? Promise.reject(e) : false));
        if (!ready) throw new Error("dev harness never answered");
        await evaluate(dataDir, pid, `if (typeof nn !== "undefined" && typeof ac === "undefined") {
          globalThis.ac = nn; Object.defineProperty(globalThis, "acPerf", { get: () => globalThis.nnPerf, configurable: true }); } return 1;`);
        for (const lib of libs) await evaluate(dataDir, pid, lib, 60_000);
        for (const name of scenarios) {
          process.stderr.write(`[${label} ${r}] ${name}\n`);
          const options = JSON.stringify({ ...(flags.options ? JSON.parse(flags.options) : {}), origin, scenario: name });
          const entry = flags.trace && name !== "startup" ? "traced" : name;
          const lockedBefore = screenLocked();
          const cumulative = name === "startup" || name === "launch";
          const nativeWork = async (reset) => validateNativeWork(await evaluate(dataDir, pid, `const module = globalThis.expo.modules.SolaraWindowShell; if (!module || typeof module.nativeWork !== "function") throw new Error("native work counters unavailable in this build"); return module.nativeWork(${reset}).then(JSON.parse);`));
          if (flags["native-work"] && !cumulative) await nativeWork(true);
          const measured = await measureStalls({ checkpoint: () => stallCheckpoint(dataDir, pid, { timeoutMs: cumulative ? 20_000 : 3000, alive: () => alive(pid) }), locked: () => screenLocked() || (lockedAtLaunch && cumulative), cumulative }, () => evaluate(dataDir, pid, `return acBench.run(${JSON.stringify(entry)}, ${options});`));
          result[name] = measured.value;
          if (flags["native-work"]) result[name].nativeWork = await nativeWork(false);
          result.stalls[name] = measured.stalls;
          if (lockedBefore || screenLocked()) (result.screenLocked ??= []).push(name);
        }
        result.probeRevision = await evaluate(dataDir, pid, `return acPerf.revision ?? ("commitTasks" in acPerf.read() ? 2 : 1);`);
        result.blocker = await blockerState(cdpPort);
      } finally {
        await quit(pid);
      }
      results.push(result);
    }
  } finally {
    server.close();
  }
  const bundleSize = statSync(jsbundle).size;
  if (previous) results.unshift(...previous.results);
  const revisions = [...new Set(results.map(runRevision))];
  if (revisions.length > 1) console.log(`WARNING: these runs mix probe revisions ${revisions.join(", ")}; their numbers don't compare`);
  const report = {
    label, version, seed: flags.seed ?? "big", bundle: jsbundle, bundleSize, when: new Date().toISOString(),
    probeRevision: revisions.length > 1 ? revisions : revisions[0], benchRevision: BENCH_REVISION, stallRevision: 1,
    ...(flags["native-work"] ? { nativeWorkRevision: NATIVE_WORK_REVISION, nativeWorkWindow: "outerScenario" } : {}),
    results, summary: summarize(results, bundleSize),
  };
  writeFileSync(file, JSON.stringify(report, null, 2));
  printSummary(report.summary);
  console.log(`\nwrote ${file}`);
}

const HOST = /^(View|Text|Pressable|Image|ScrollView|TextInput|InternalTextInput|Animated\(.*\)|(Solara|Netnyahoo).*|Surface|Symbol|MouseArea|ContextMenuArea|FadeLabel|VirtualizedList.*|CellRenderer.*)$/;
const appOnly = (counter) => Object.fromEntries(Object.entries(counter ?? {}).filter(([k]) => !HOST.test(k)));

const top = (counter, n = 6) =>
  Object.entries(counter ?? {})
    .sort((a, b) => b[1] - a[1])
    .slice(0, n)
    .map(([k, v]) => `${k} ${Math.round(v)}`)
    .join(", ");

function statLine(stats) {
  return {
    commits: stats.commits,
    renders: sum(stats.renders),
    mounts: sum(stats.mounts),
    hostUpdates: stats.hostUpdates,
    storeUpdates: stats.storeUpdates?.browser ?? 0,
    listenerMs: sum(stats.listenerMs),
    listenerCalls: sum(stats.listenerCalls),
    taskMs: sum(stats.taskMs),
    tasks: sum(stats.tasks),
    writes: sum(stats.writes),
    writeKB: sum(stats.writeBytes) / 1024,
    writeMs: sum(stats.writeMs),
    walkMs: stats.walkMs,
  };
}

function summarize(results, bundleSize) {
  const pick = (fn) => results.map((r) => {
    try {
      return fn(r);
    } catch {
      return null;
    }
  });
  const m = (fn) => {
    const xs = pick(fn).filter((x) => x !== null && x !== undefined);
    return { median: median(xs), min: xs.length ? Math.min(...xs) : null, max: xs.length ? Math.max(...xs) : null, n: xs.length };
  };
  const lines = {};
  const add = (key, fn) => (lines[key] = m(fn));
  const statKeys = (key, fn) => {
    for (const k of ["commits", "renders", "hostUpdates", "storeUpdates", "listenerMs", "taskMs", "writes", "writeKB"]) add(`${key}.${k}`, (r) => statLine(fn(r))[k]);
  };
  lines["bundle.hbcKB"] = { median: bundleSize / 1024, min: bundleSize / 1024, max: bundleSize / 1024, n: 1 };
  for (const name of new Set(results.flatMap((r) => Object.keys(r.stalls ?? {})))) {
    for (const metric of ["count", "totalMs"]) add(`${name}.stalls.${metric}`, (r) => r.stalls?.[name]?.status === "ok" ? r.stalls[name][metric] : null);
  }
  add("startup.launchToBundleMs", (r) => r.startup.marks.bundleStart - r.launchedAt);
  add("startup.bundleEvalMs", (r) => r.startup.marks.bundleEnd - r.startup.marks.bundleStart);
  add("startup.bundleToFirstCommitMs", (r) => r.startup.marks.firstCommit - r.startup.marks.bundleStart);
  add("startup.bundleToFirstWindowMs", (r) => r.startup.marks.firstWindow - r.startup.marks.bundleStart);
  add("startup.launchToFirstWindowMs", (r) => r.startup.marks.firstWindow - r.launchedAt);
  statKeys("startup", (r) => r.startup.stats);
  add("persist.historyStringifyMs", (r) => r.persistence.history.ms);
  add("persist.historyKB", (r) => r.persistence.history.bytes / 1024);
  add("persist.sessionStringifyMs", (r) => r.persistence.session.ms);
  add("persist.bookmarksStringifyMs", (r) => r.persistence.bookmarks.ms);
  statKeys("idle10s", (r) => r.idle.stats);
  add("idle10s.timerCallbacks", (r) => sum(Object.fromEntries(Object.entries(r.idle.stats.timers).filter(([k]) => !k.includes("pollDevEval")))));
  add("typing.keyMedianMs", (r) => median(r.typing.keys));
  add("typing.keyP95Ms", (r) => pct(r.typing.keys, 0.95));
  add("typing.keyMaxMs", (r) => Math.max(...r.typing.keys));
  statKeys("typing30", (r) => r.typing.stats);
  const beyond = (stats, steps) => statLine(stats).taskMs - steps.reduce((a, b) => a + b, 0);
  add("typing30.otherJsMs", (r) => beyond(r.typing.stats, r.typing.keys));
  add("switch.medianMs", (r) => median(r.switchTabs.steps));
  add("switch12.otherJsMs", (r) => beyond(r.switchTabs.stats, r.switchTabs.steps));
  add("open20.otherJsMs", (r) => beyond(r.openClose.openStats, r.openClose.open));
  add("close20.otherJsMs", (r) => beyond(r.openClose.closeStats, r.openClose.close));
  add("hover24.otherJsMs", (r) => beyond(r.hover.stats, r.hover.steps));
  statKeys("switch12", (r) => r.switchTabs.stats);
  add("open.medianMs", (r) => median(r.openClose.open));
  add("close.medianMs", (r) => median(r.openClose.close));
  statKeys("open20", (r) => r.openClose.openStats);
  statKeys("close20", (r) => r.openClose.closeStats);
  statKeys("scroll", (r) => r.scroll.stats);
  add("pageLoad.loadMs", (r) => median(r.pageLoad.runs.map((x) => x.loadMs)));
  for (const k of ["commits", "renders", "hostUpdates", "storeUpdates", "listenerMs", "taskMs", "writes", "writeKB"])
    add(`pageLoad.${k}`, (r) => median(r.pageLoad.runs.map((x) => statLine(x.stats)[k])));
  add("hover.medianMs", (r) => median(r.hover.steps));
  statKeys("hover24", (r) => r.hover.stats);
  add("storeUpdate.medianMs", (r) => median(r.storeUpdate.steps));
  add("storeUpdate.p95Ms", (r) => pct(r.storeUpdate.steps, 0.95));
  statKeys("idleLate10s", (r) => r.idleLate.stats);
  add("idleLate10s.timerCallbacks", (r) => sum(Object.fromEntries(Object.entries(r.idleLate.stats.timers).filter(([k]) => !k.includes("pollDevEval")))));
  add("save.msPerCall", (r) => {
    const all = [r.idle, r.switchTabs, r.pageLoad?.runs?.at(-1), r.typing].filter(Boolean).map((x) => x.stats);
    const ms = all.reduce((a, st) => a + (st.timerMs["setTimeout:save"] ?? 0), 0);
    const n = all.reduce((a, st) => a + (st.timers["setTimeout:save"] ?? 0), 0);
    return n ? ms / n : null;
  });
  add("profileSwipe.commandMs", (r) => median(r.profileSwipe.runs.map((x) => x.ms)));
  for (const k of ["commits", "renders", "hostUpdates", "taskMs"])
    add(`profileSwipe.${k}`, (r) => median(r.profileSwipe.runs.map((x) => statLine(x.stats)[k])));

  for (const name of new Set(results.flatMap((r) => Object.keys(r).filter((key) => r[key]?.nativeWork)))) {
    for (const result of results) if (result[name]) validateNativeWork(result[name].nativeWork);
    const keys = Object.keys(nativeWorkCounts(results.find((r) => r[name]?.nativeWork)[name].nativeWork));
    for (const metric of keys) add(`${name}.nativeOuter.${metric}`, (r) => r[name]?.nativeWork ? nativeWorkCounts(r[name].nativeWork)[metric] : null);
  }
  const last = results.at(-1) ?? {};
  const detail = {};
  const put = (key, stats) => stats && (detail[key] = { renders: top(appOnly(stats.renders), 12), storeKeys: top(stats.storeKeys, 8), tasks: top(stats.tasks, 8), taskMs: top(stats.taskMs, 6), timers: top(stats.timers, 8), timerMs: top(stats.timerMs, 8), writes: top(stats.writeBytes, 5) });
  put("idle", last.idle?.stats);
  put("typing", last.typing?.stats);
  put("switchTabs", last.switchTabs?.stats);
  put("open", last.openClose?.openStats);
  put("close", last.openClose?.closeStats);
  put("scroll", last.scroll?.stats);
  put("pageLoad", last.pageLoad?.runs?.at(-1)?.stats);
  put("hover", last.hover?.stats);
  put("profileSwipe", last.profileSwipe?.runs?.[0]?.stats);
  put("startup", last.startup?.stats);
  put("storeUpdate", last.storeUpdate?.stats);
  put("idleLate", last.idleLate?.stats);
  return { lines, detail };
}

const fmt = (v) => (v === null || v === undefined ? "–" : Math.abs(v) >= 100 ? v.toFixed(0) : v.toFixed(1));

function printSummary(summary) {
  for (const [key, v] of Object.entries(summary.lines)) console.log(`${key.padEnd(36)} ${fmt(v.median).padStart(9)}   [${fmt(v.min)}–${fmt(v.max)}] n=${v.n}`);
  for (const [key, d] of Object.entries(summary.detail)) {
    console.log(`\n${key}`);
    for (const [k, v] of Object.entries(d)) if (v) console.log(`  ${k}: ${v}`);
  }
}

const runRevision = (r) => {
  if (r.probeRevision !== undefined) return r.probeRevision;
  const stats = Object.values(r).find((v) => v?.stats)?.stats;
  return stats ? ("commitTasks" in stats ? 2 : 1) : "unknown";
};
const reportRevisions = (report) => {
  const probe = [...new Set(report.results.map(runRevision))].join("+");
  return { probe: report.probeRevision === undefined ? `${probe} (inferred)` : probe, bench: report.benchRevision ?? "1 (unstamped)" };
};

function compare(a, b) {
  const reports = [a, b].map((file) => JSON.parse(readFileSync(file, "utf8")));
  const [ra, rb] = reports.map(reportRevisions);
  const strip = (v) => String(v).replace(/ \(.*\)$/, "");
  if (strip(ra.probe) !== strip(rb.probe))
    console.log(`WARNING: probe revisions differ (before ${ra.probe}, after ${rb.probe}): taskMs, otherJsMs and the other probe counts measure different things; compare builds on the same bundle or on bundles of one revision (perfProbe.ts PERF_PROBE_REVISION).\n`);
  if (strip(ra.bench) !== strip(rb.bench))
    console.log(`WARNING: bench revisions differ (before ${ra.bench}, after ${rb.bench}): the seed or scenarios changed between the two runs; rerun both with one js-bench.\n`);
  const [A, B] = reports.map((report) => summarize(report.results, report.bundleSize).lines);
  console.log(`| metric | before | after | change |\n|---|---:|---:|---:|`);
  for (const key of Object.keys(A)) {
    const x = A[key]?.median;
    const y = B[key]?.median;
    const change = x && y !== null && y !== undefined ? `${(((y - x) / x) * 100).toFixed(0)}%` : "";
    console.log(`| ${key} | ${fmt(x)} [${fmt(A[key].min)}–${fmt(A[key].max)}] | ${fmt(y)} [${fmt(B[key]?.min)}–${fmt(B[key]?.max)}] | ${change} |`);
  }
}

if (import.meta.url === `file://${process.argv[1]}`) {
  if (command === "help" || command === "--help" || command === "-h" || "help" in flags) {
    const lines = readFileSync(fileURLToPath(import.meta.url), "utf8").split("\n").slice(1);
    console.log(lines.slice(0, lines.findIndex((l) => !l.startsWith("//"))).map((l) => l.replace(/^\/\/ ?/, "")).join("\n"));
  } else if (command === "bundle") bundle(positional[0] ?? join(defaultOut, "bundle"), { profiling: !!flags.profiling });
  else if (command === "run") await run();
  else if (command === "compare") compare(positional[0], positional[1]);
  else if (command === "summary") {
    const report = JSON.parse(readFileSync(positional[0], "utf8"));
    report.summary = summarize(report.results, report.bundleSize);
    writeFileSync(positional[0], JSON.stringify(report, null, 2));
    printSummary(report.summary);
  } else {
    console.error("usage: js-bench.mjs bundle <outDir> [--profiling 1] | run --app … --bundle … --label … | compare <a.json> <b.json> | summary <a.json> (--help)");
    process.exit(64);
  }
}
