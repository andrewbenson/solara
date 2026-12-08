#!/usr/bin/env node
// Native performance benchmark: launch, idle cost, memory, tab/window latency and background throttling of a
// Release build, driven in hidden instances (SOLARA_BACKGROUND=1, a throwaway SOLARA_DATA_DIR each run).
//
// Gate recipe, what each row means and which rows don't compare across engines: docs/perf/README.md.
//
//   node apps/browser/scripts/perf/native-bench.mjs --app <Solara.app> --out <dir> [options]
//     --label <name>          name of this set of results (default: the folder two levels above the app, so
//                             dist/0.2.22/export/Solara.app is "0.2.22")
//     --react-native         use the fallback JS channel for React-specific instrumentation phases.
//     --bundle <file>         Hermes bundle of scripts/perf/bench-entry.js to run (built from the working tree when
//                             omitted). Pass the same file to a before and an after run so only native code differs.
//                             It must match the app's NATIVE_API_VERSION, or every command fails with the skew.
//     --control <app>         a baseline app, run in the same process interleaved run by run with --app (control first
//                             on even runs, candidate first on odd ones), so both see the same machine. Prints control →
//                             candidate; each side's results land in <out>/<its label>/results.json.
//     --control-bundle <file> the control's bundle (default: --app's bundle); --control-label <name> (default as --label)
//     --prepared              --app (and --control) are copies this script already prepared (<out>/<label>/app/
//                             Solara.app, signed for the marker): run them in place, without
//                             building a bundle, copying or signing. `--only prepare` makes those copies and exits.
//     --runs <n>              session and windows runs (default 3); --launch-runs <n> cold launches (default 5)
//     --idle <secs>           each idle window (default 60)
//     --only <a,b>            phases (default launch,session,throttle,sample):
//                               launch     cold launches
//                               session    one instance per run with all of: idle, memory, switch, newtab, newwindow
//                               idle, memory, switch, newtab, newwindow
//                                          only those parts of a session run (still with the 20 tabs they're measured
//                                          with; the settling waits only the chosen parts need). Compare runs made
//                                          with the same --only.
//                               newtabkey  React Native fallback instrumentation for J2: a real ⌘T key event into the app → its command bar committed, on screen and
//                                          typeable; a keystroke → its suggestions on screen (one instance per run), and →
//                                          the Core Animation commit (keyShown) and display frame (keyFrame) that show it,
//                                          marked the same way for the RN and the native bar
//                               navigate   native navigation of an existing tab → local page paint and first frame.
//                                          With --react-native, run the J4 Enter journey from ⌘T and ⌘L instead.
//                               frames     the React Native fallback frame rig (frames-phase.mjs, acframes.m): per interaction of the four journeys
//                                          (command bar, tab switch, sidebar collapse/expand/scroll/hover, profile swipe, new
//                                          window) on the big seed, display-link frames over 8.33/16.7 ms, worst frame, main
//                                          and JS thread busy time. --frames-n repetitions (default 8). Needs the display on.
//                               framecounts the same interactions with the JS perf probe on: commits, host updates, layout
//                                          passes, mount batches (counts, no timing; the ratchet's numbers)
//                               windows    8 new windows per run, alone
//                               memslope   memory per window: after 30 s settled, phys_footprint of the browser process and
//                                          of the whole tree, then --mem-windows more windows (default 4), each holding a New
//                                          Tab, 10 s apart; the deltas and a least-squares slope (MB per window). Works with
//                                          --seed big
//                               throttle   hidden animating tabs' rAF and timer rates
//                               churn      leak check: open and close 10 tabs 5 times
//                               sample     main-thread `sample`s, idle and while switching and scrolling
//                               prepare    prepare the app copies and exit (see --prepared)
//                               prepare-fixture with --react-native, migrate and verify a big fixture once, quit, save --fixture-out
//     --candidate-env K=V     repeatable: extra environment for the candidate's instances only
//     --control-env K=V       repeatable: extra environment for the control's instances only; with the same app as
//                             --app and --control, this compares two switches of one build
//     --env K=V               repeatable: extra environment for every instance (DYLD_INSERT_LIBRARIES is appended to
//                             the marker library). Instances stay muted; don't pass SOLARA_ALLOW_AUDIO.
//     --frames-n <n>          repetitions of each interaction per run in frames (default 8; framecounts uses at most 3)
//     --frames-only <regex>   frames, framecounts: only the interactions whose name matches (case-insensitive)
//     --frames-stalls         frames, framecounts: the main and JS threads' run-loop iterations bucketed by length
//                             (acframes.m AC_BENCH_STALLS: 8–16, 16–33, 33–50, 50–100, 100–250, ≥250 ms) in a 60 s idle
//                             window first, then per interaction, which adds typing in the command bar and a page load.
//                             With --env AC_SAMPLE_SCENARIO=1 and acsample.dylib inserted, acframes arms acsample.c for
//                             each window, so stall-samples.mjs can attribute the long iterations
//     --mem-windows <n>       memslope: windows to add (default 4)
//     --frames-sample         frames: `sample` the app over the first repetition of each interaction (<out>/frames-sample/*.txt)
//     --journey-n <n>         iterations of each journey per run in newtabkey and navigate (default 10)
//     --page-port <n>         the test pages' server port (default: any free port)
//     --seed big              launch, prepare-fixture, frames and memslope: start from seed.mjs's big saved session (200 tabs in two
//                             profiles, 5000 history entries, 1000 bookmarks) instead of one tab, to time what a
//                             long-time user's launch does. Its active tab is the bench's id=seed page, so the launch
//                             rows mean the same; the other 199 tabs point at the bench server's /static?id=p-…
//     --fixture-template <dir> clone a migrated big data template from --only prepare-fixture; requires its fixed
//                             --page-port and explicit --source-mode (and --control-source-mode with --control).
//     --fixture-out <dir>     --only prepare-fixture --seed big: migrate once, verify, quit, save a new template here.
//     --source-mode <mode>    expected actual omnibox tab route: js-feed or native-store (candidate); not store ownership.
//     --control-source-mode <mode> expected actual omnibox tab route for --control.
//     --fresh-copy            launch phase only: every launch runs from its own APFS clone of the app (same signature,
//                             a new path and inodes), removed after, as the first launch after an install or update
//                             is. Without it only the first launch of a prepared copy is cold; the rest are warm.
//     --layout-trace         record per-action native layout signposts and correlated page timestamps; requires a
//                             Debug or SOLARA_PERF_TRACE build, and enables SOLARA_LAYOUT_TRACE=1 on both sides
//     --trace-startup <cats>  launch phase only: each launch records Chrome's startup trace of those categories
//                             (`--trace-startup`, 4 s, JSON) into <out>/<label>/traces/launch-<i>.json, named in its
//                             result's `trace`; launch-trace.mjs compares two sides'. Tracing slows the launch:
//                             compare traced launches with traced launches only.
//     --hold <secs>           keep each measured instance alive that long before it quits, its pid and data dir logged
//                             (lldb -p <pid>, heap <pid>, vmmap --summary <pid>). Ctrl-C quits it and stops.
//     --port <n>              the instances' CDP port (default: a free one per launch); refused while anything listens on it
//     --compare <a.json>      print a before/after table against another run's results.json
//     --report <b.json>       print the table for saved results (with --compare, before/after) without running
//     Environment: BENCH_MAX_LOAD=<n> waits up to 20 minutes before each launch for the 1-minute load to fall below n.
//                  BENCH_ALLOW_APP_NAP=1 leaves App Nap on (the control for the App Nap row); BENCH_ALLOW_NETWORK=1 lets
//                  instances resolve hosts other than 127.0.0.1 and localhost (off by default: uBlock Origin's list mirrors
//                  differ, so its memory depended on which one it drew); BENCH_DEBUG=1 logs switches;
//     BENCH_CMD_TIMEOUT_MS=<ms> how long a command to the app may take to answer (default 30000; raise it for a dry run
//     on a loaded Mac where scripts/agent/cpu-cap pauses the instance. Timings taken meanwhile are invalid).
//
// Results: <out>/<label>/results.json (every sample, rewritten after each run; a run that throws is logged, kept in
// `errors`, and the next run goes on; the exit status is then 3. A native API skew or a
// still-running instance stops the bench) and a summary table (median, min–max over runs) on stdout.
// Needs: Node 22+, swiftc (builds scripts/perf/acperf.swift), clang (builds scripts/perf/acmark.m, loaded into the copy
// of the app to mark when a window's chrome commits), and a local app bundle to copy and sign.
//
// Sections (MARK:)
//   Probes          acperf() runs acperf.swift (rusage, waitwindow, newwindow, quit); markerLibrary() builds acmark.m;
//                   usage(), usageDelta(), footprint(): CPU, wakeups and phys_footprint per process kind
//   Test pages      PAGE_SCRIPT (window.__ac: fcp, frame, visibility, shown), staticPage, animPage, the local server
//   CDP             Cdp: page targets and their window.__ac
//   App instances   prepareApp (copy, bundle, marker entitlements, re-sign), buildBundle, Instance (hidden `open -g -n`
//                   launch, native JSON command channel or the React Native fallback, marks(), quit)
//   Phases          makeTemplate (the seeded data folder each run copies), launchRun, sessionRun, windowsRun, newWindow,
//                   idleWindow, throttled, throttleRun, churnRun, sampleRun
//   Report          summary() builds every row below; printTable
//   Main            options, the candidate and control sides, interleaved()
//
// Rows: the function that measures each, and what it waits on. Launch rows count from just before `open`; command rows
// from an in-process timestamp immediately before the native workspace command or React Native fallback call.
//   launch → window shown                   launchRun   acperf waitwindow: the pid's first on-screen window ≥ 300×200
//                                                        with alpha > 0 (CEF builds show it empty, SolaraCore with content)
//   launch → window shown with its content  launchRun   the later of that and acmark's commit of the Core Animation
//                                                        transaction for native chrome or the React Native root
//   launch → JS running                     launchRun   bench-boot.json, written as bench-channel.js loads (after the
//                                                        app's index.js and its imports)
//   launch → first page painted             launchRun   the seed tab's first-contentful-paint (PerformanceObserver)
//   launch → first page's first frame       launchRun   the seed tab's first requestAnimationFrame callback
//   idle CPU / idle wakeups/s (…)           sessionRun  idle: idleWindow(), acperf rusage over the process tree --idle
//                                                        secs apart at 1 tab and at 20. The native channel is event driven.
//   memory (phys_footprint), …              sessionRun  memory: footprint() of the tree at 1 tab (30 s after launch,
//                                                        after the idle window), 10 tabs (+10 s), 20 tabs (+15 s), and
//                                                        closed back to 1 (+30 s); "browser process" rows: that process
//   after an idle minute: command answered  sessionRun  idle: the first command after the 1-tab idle (App Nap check)
//   idle windows: someone used the Mac      sessionRun  idle: acperf input over each idle window: seconds of mouse,
//                                                        trackpad or keyboard input (HIDIdleTime), and of the pointer
//                                                        moving over the instance's window. Nonzero means the idle rows
//                                                        of that run measured the owner's input too
//   samples left out: page couldn't paint   sessionRun  switch/newtab: throttled(), < 5 rAF frames in 250 ms just before
//   tab switch → shown                      sessionRun  switch: ac.actions.switchToTab → the page's visibilitychange to
//                                                        visible + 2 rAFs (16 per run, among 20 tabs)
//   new tab → first paint / first frame     sessionRun  newtab: store newTab → the new page's FCP / first rAF (5 per run)
//                                                        Every row that waits on a page's paint or frame (these three, the
//                                                        two launch → first page rows and the two new window → first
//                                                        paint / first frame rows) uses only runs whose display (acperf
//                                                        display, before and after the run) was awake and unlocked; with
//                                                        none, it reads "pending: the screen was locked ..." and gates
//                                                        nothing
//   tab switch → visible (informational)    sessionRun  switch: the same switch → the page's visibilitychange to visible
//   new tab → DOM ready (informational)     sessionRun  newtab: the same newTab → the page's DOMContentLoaded
//                                                        Neither waits on a frame, so both stand on a locked screen; they
//                                                        gate nothing until an unlocked run gives them a baseline
//   new window → on screen                  newWindow   ac.actions.openWindow → acperf newwindow (2 ms polls; ≥ 300×200,
//                                                        alpha > 0). 3 per session run (newwindow), 8 per windows run
//   new window → on screen with its content newWindow   the later of that and acmark's commit for that window
//   new window → first paint / first frame  newWindow   the window's page's FCP / first rAF
//   ⌘T → …, keystroke → suggestions         journeyRun  newtabkey: posted keys → in-memory perf marks
//   Enter → engine asked / started / committed / first contentful paint
//                                           journeyRun  navigate: posted Enter, in-memory marks and page FCP over CDP
//                                                        The rows that wait on a display frame or a paint (J2 keystroke →
//                                                        its suggestions on screen, and J4's three first contentful paint
//                                                        rows) pool only journey runs whose display was awake and
//                                                        unlocked, and read "pending: the screen was locked ..." with none;
//                                                        the Core Animation commit rows (J2's committed, on screen and
//                                                        typeable) don't wait on a frame and pool every run
// Also printed: "Hidden tabs" (throttleRun), the browser process after each churn round, main-thread sample summaries.
import { execFileSync, spawn, spawnSync } from "node:child_process";
import { chmodSync, cpSync, existsSync, mkdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { loadavg, tmpdir } from "node:os";
import { basename, dirname, join, relative, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { launch as launchInstance, uiGateLaunching } from "../../../../scripts/lib/instance.mjs";
import { buildSeed } from "./seed.mjs";
import { awaitQuiet, NativeChannel, nativeChannelLibrary } from "./native-channel.mjs";
import { isolateBenchCopy, resignForBench } from "./bench-signing.mjs";
import { fixtureReady, querySample, validateFixtureManifest } from "./omnibox-gate.mjs";
import { writeSwitches } from "./js-bench.mjs";
import { frameRows, frameTable, framesLibrary, framesRun, stallTable } from "./frames-phase.mjs";
import { measureStalls, stallCheckpoint, stallLibrary } from "./stall-watchdog.mjs";

const here = dirname(fileURLToPath(import.meta.url));
const appRoot = resolve(here, "../..");
const repoRoot = resolve(appRoot, "../..");
const { values: opt } = parseArgs({
  options: {
    app: { type: "string" },
    out: { type: "string", default: join(tmpdir(), "ac-native-bench") },
    label: { type: "string" },
    bundle: { type: "string" },
    "react-native": { type: "boolean" },
    runs: { type: "string", default: "3" },
    "launch-runs": { type: "string", default: "5" },
    idle: { type: "string", default: "60" },
    only: { type: "string", default: "launch,session,throttle,sample" },
    compare: { type: "string" },
    report: { type: "string" },
    port: { type: "string" },
    control: { type: "string" },
    "control-bundle": { type: "string" },
    "control-label": { type: "string" },
    prepared: { type: "boolean" },
    env: { type: "string", multiple: true, default: [] },
    "candidate-env": { type: "string", multiple: true, default: [] },
    "control-env": { type: "string", multiple: true, default: [] },
    seed: { type: "string" },
    "fixture-template": { type: "string" },
    "fixture-out": { type: "string" },
    "source-mode": { type: "string" },
    "control-source-mode": { type: "string" },
    "fresh-copy": { type: "boolean" },
    "trace-startup": { type: "string" },
    "layout-trace": { type: "boolean" },
    "page-port": { type: "string", default: "0" },
    "journey-n": { type: "string", default: "10" },
    "frames-n": { type: "string", default: "8" },
    "frames-only": { type: "string" },
    "frames-sample": { type: "boolean" },
    "frames-stalls": { type: "boolean" },
    "mem-windows": { type: "string", default: "4" },
    hold: { type: "string", default: "0" },
    help: { type: "boolean", short: "h" },
  },
});
if (opt.help) {
  const lines = readFileSync(fileURLToPath(import.meta.url), "utf8").split("\n").slice(1);
  console.log(lines.slice(0, lines.findIndex((l) => !l.startsWith("//"))).map((l) => l.replace(/^\/\/ ?/, "")).join("\n"));
  process.exit(0);
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const UBO_ID = "fajbdaomknpkicfjcpipdmcpoamdmilh";
const BLOCKER_SETTLE_MS = 150_000;
const BLOCKER_STORAGE = [`Local Extension Settings/${UBO_ID}`, `IndexedDB/chrome-extension_${UBO_ID}_0.indexeddb.leveldb`, `IndexedDB/chrome-extension_${UBO_ID}_0.indexeddb.blob`];
const log = (...a) => console.error(`[bench ${new Date().toISOString().slice(11, 19)}]`, ...a);
const median = (xs) => {
  const s = xs.filter((x) => Number.isFinite(x)).sort((a, b) => a - b);
  if (!s.length) return NaN;
  const m = s.length >> 1;
  return s.length % 2 ? s[m] : (s[m - 1] + s[m]) / 2;
};

const darkRun = (r) => [r.display?.before, r.display?.after].some((d) => d?.locked || d?.asleep);

const SCREEN_LOCKED_PENDING = "pending: the screen was locked or the display asleep in every run (no display-link frames)";

function framedRow(name, runs, get, unit) {
  const lit = runs.filter((r) => !darkRun(r));
  const v = lit.map(get).filter(Number.isFinite);
  if (runs.length && !lit.length) return { name, median: NaN, min: NaN, max: NaN, n: 0, unit, digits: 0, pending: SCREEN_LOCKED_PENDING };
  return { name, median: median(v), min: Math.min(...v), max: Math.max(...v), n: v.length, unit, digits: 0, ...(lit.length < runs.length ? { leftOut: runs.length - lit.length } : {}) };
}

const toolDir = join(opt.out, ".tools");
const preparedChannel = opt.prepared && opt.app && existsSync(join(dirname(resolve(opt.app)), "prepared.json"))
  ? JSON.parse(readFileSync(join(dirname(resolve(opt.app)), "prepared.json"), "utf8")).channel : null;
const native = !opt["react-native"] && !opt.bundle && !opt["control-bundle"] && (!opt.prepared || preparedChannel === "native");
function acperf(...args) {
  const bin = join(toolDir, "acperf");
  const src = join(here, "acperf.swift");
  if (!existsSync(bin) || readFileSync(src, "utf8") !== (existsSync(bin + ".src") ? readFileSync(bin + ".src", "utf8") : "")) {
    mkdirSync(toolDir, { recursive: true });
    execFileSync("swiftc", ["-O", src, "-o", bin], { stdio: "inherit" });
    writeFileSync(bin + ".src", readFileSync(src, "utf8"));
  }
  const r = spawnSync(bin, args, { encoding: "utf8", timeout: 120_000 });
  return { code: r.status, out: r.stdout.trim(), err: r.stderr.trim() };
}

function displayState() {
  try {
    return JSON.parse(acperf("display").out || "{}");
  } catch {
    return {};
  }
}

function markerLibrary() {
  const lib = join(toolDir, "acmark.dylib");
  const src = join(here, "acmark.m");
  if (!existsSync(lib) || readFileSync(src, "utf8") !== (existsSync(lib + ".src") ? readFileSync(lib + ".src", "utf8") : "")) {
    mkdirSync(toolDir, { recursive: true });
    execFileSync("clang", ["-dynamiclib", "-fobjc-arc", "-framework", "AppKit", "-framework", "QuartzCore", "-arch", "arm64", src, "-o", lib], { stdio: "inherit" });
    execFileSync("codesign", ["--force", "--sign", "-", lib]);
    writeFileSync(lib + ".src", readFileSync(src, "utf8"));
  }
  return lib;
}

function processTree(root) {
  const rows = execFileSync("ps", ["-axo", "pid=,ppid=,command="], { encoding: "utf8", maxBuffer: 64 << 20 })
    .split("\n")
    .map((l) => l.trim().match(/^(\d+)\s+(\d+)\s+(.*)$/))
    .filter(Boolean)
    .map(([, pid, ppid, command]) => ({ pid: +pid, ppid: +ppid, command }));
  const tree = [];
  const walk = (pid) => {
    for (const row of rows) if (row.ppid === pid) tree.push(row), walk(row.pid);
  };
  const self = rows.find((r) => r.pid === root);
  if (!self) return [];
  tree.push(self);
  walk(root);
  return tree.map((r) => ({ pid: r.pid, kind: kindOf(r.command) }));
}

function kindOf(command) {
  const type = command.match(/--type=(\S+)/)?.[1];
  if (!type) return "browser";
  if (type === "utility") return `utility:${command.match(/--utility-sub-type=([\w.]+)/)?.[1]?.split(".")[0] ?? "?"}`;
  if (type === "renderer" && command.includes("--extension-process")) return "extension";
  return type;
}

function usage(root) {
  const procs = processTree(root);
  const byPid = new Map(procs.map((p) => [p.pid, p.kind]));
  const lines = procs.length ? acperf("rusage", ...procs.map((p) => String(p.pid))).out.split("\n").filter(Boolean) : [];
  return lines.map((l) => JSON.parse(l)).map((u) => ({ ...u, kind: byPid.get(u.pid) }));
}

function usageDelta(a, b) {
  const before = new Map(a.map((u) => [u.pid, u]));
  const kinds = {};
  let total = { cpu: 0, wakeups: 0 };
  for (const u of b) {
    const p = before.get(u.pid);
    if (!p) continue;
    const secs = (u.at - p.at) / 1000;
    const cpu = ((u.cpuNs - p.cpuNs) / 1e9 / secs) * 100;
    const wakeups = (u.idleWakeups + u.interruptWakeups - p.idleWakeups - p.interruptWakeups) / secs;
    const k = (kinds[u.kind] ??= { cpu: 0, wakeups: 0, count: 0 });
    k.cpu += cpu;
    k.wakeups += wakeups;
    k.count++;
    total.cpu += cpu;
    total.wakeups += wakeups;
  }
  return { total, kinds };
}

const footprint = (snap, field = "footprint") => {
  const kinds = {};
  let total = 0;
  for (const u of snap) {
    const mib = u[field] / 1048576;
    kinds[u.kind] = (kinds[u.kind] ?? 0) + mib;
    total += mib;
  }
  return { totalMB: total, processes: snap.length, kinds };
};

const PAGE_SCRIPT = `
window.__ac = { vis: [[Date.now(), document.visibilityState]], shown: [], fcp: null, frame: null, dom: null, ticks: 0, raf: 0, fast: 0 };
document.addEventListener("DOMContentLoaded", () => (__ac.dom = Date.now()));
// The page's first frame (its first animation frame starts): the same event in every build. First contentful paint
// isn't: CEF (0.2.21) stamps it with that frame's start, Chrome (SolaraCore) with the frame on screen, ~a frame later.
requestAnimationFrame(() => (__ac.frame = Date.now()));
new PerformanceObserver((list) => {
  for (const e of list.getEntries()) if (e.name === "first-contentful-paint") __ac.fcp = performance.timeOrigin + e.startTime;
}).observe({ type: "paint", buffered: true });
document.addEventListener("visibilitychange", () => {
  const t = Date.now();
  __ac.vis.push([t, document.visibilityState]);
  if (document.visibilityState === "visible")
    requestAnimationFrame(() => requestAnimationFrame(() => __ac.shown.push([t, Date.now()])));
});
setInterval(() => __ac.ticks++, 1000);
`;

function staticPage(id) {
  const paras = Array.from({ length: 120 }, (_, i) =>
    `<p>Paragraph ${i} of page ${id}. The quick brown fox jumps over the lazy dog; pack my box with five dozen liquor jugs. ` +
    `Sphinx of black quartz, judge my vow. <a href="#p${i}">anchor ${i}</a></p>`).join("");
  const boxes = Array.from({ length: 60 }, (_, i) =>
    `<div class=b style="background:hsl(${(i * 37 + Number(id.replace(/\D/g, "") || 0) * 11) % 360} 60% 70%)">${i}</div>`).join("");
  return `<!doctype html><meta charset=utf-8><title>Bench ${id}</title>
<style>body{font:15px/1.5 -apple-system,sans-serif;margin:0;padding:24px 48px;background:#fbfaf8;color:#222}
.g{display:grid;grid-template-columns:repeat(10,1fr);gap:8px;margin:16px 0}.b{height:48px;border-radius:10px;display:grid;place-items:center}
h1{font-size:32px}</style><h1>Bench page ${id}</h1><div class=g>${boxes}</div>${paras}<script>${PAGE_SCRIPT}</script>`;
}

function animPage(id) {
  return `<!doctype html><meta charset=utf-8><title>Anim ${id}</title>
<style>@keyframes s{to{transform:rotate(360deg)}}.s{width:80px;height:80px;background:#c35;animation:s 1s linear infinite;margin:40px}</style>
<h1>Anim ${id}</h1><div class=s></div><script>${PAGE_SCRIPT}
(function f(){ __ac.raf++; requestAnimationFrame(f); })();
setInterval(() => __ac.fast++, 16);</script>`;
}

function startServer() {
  return new Promise((resolveServer) => {
    const server = createServer((req, res) => {
      const url = new URL(req.url, "http://x");
      const id = url.searchParams.get("id") ?? "0";
      const html = url.pathname === "/anim" ? animPage(id) : url.pathname === "/static" ? staticPage(id) : null;
      if (!html) return res.writeHead(404).end();
      res.writeHead(200, { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store" }).end(html);
    });
    server.listen(+opt["page-port"], "127.0.0.1", () => resolveServer(server));
  });
}

class Cdp {
  constructor(port) {
    this.port = port;
    this.sockets = new Map();
    this.seq = 0;
  }
  async targets() {
    try {
      const r = await fetch(`http://127.0.0.1:${this.port}/json/list`, { signal: AbortSignal.timeout(3000) });
      return (await r.json()).filter((t) => t.type === "page");
    } catch {
      return [];
    }
  }
  async socket(target) {
    let s = this.sockets.get(target.id);
    if (s && s.readyState === 1) return s;
    s = new WebSocket(target.webSocketDebuggerUrl);
    s.pending = new Map();
    s.onmessage = (m) => {
      const msg = JSON.parse(m.data);
      s.pending.get(msg.id)?.(msg);
      s.pending.delete(msg.id);
    };
    await new Promise((ok, fail) => ((s.onopen = ok), (s.onerror = fail), setTimeout(fail, 3000)));
    this.sockets.set(target.id, s);
    return s;
  }
  async send(target, method, params = {}, timeout = 4000) {
    const s = await this.socket(target);
    const id = ++this.seq;
    return new Promise((ok) => {
      const timer = setTimeout(() => (s.pending.delete(id), ok(null)), timeout);
      s.pending.set(id, (msg) => (clearTimeout(timer), ok(msg.result ?? null)));
      s.send(JSON.stringify({ id, method, params }));
    });
  }
  async state(target) {
    const r = await this.send(target, "Runtime.evaluate", {
      expression: "JSON.stringify(Object.assign({}, window.__ac, { visibility: document.visibilityState }))",
      returnByValue: true,
    }).catch(() => null);
    try {
      return JSON.parse(r?.result?.value ?? "null");
    } catch {
      return null;
    }
  }
  async find(substring) {
    return (await this.targets()).find((t) => t.url.endsWith(substring) || t.url.includes(substring + "&"));
  }
  async blockerTarget() {
    try {
      const list = await (await fetch(`http://127.0.0.1:${this.port}/json/list`, { signal: AbortSignal.timeout(3000) })).json();
      return list.find((t) => t.type === "background_page" && t.url.startsWith(`chrome-extension://${UBO_ID}/`)) ?? null;
    } catch {
      return null;
    }
  }
  async blockerEval(expression) {
    const target = await this.blockerTarget();
    if (!target) return null;
    const r = await this.send(target, "Runtime.evaluate", { expression, returnByValue: true, awaitPromise: true }).catch(() => null);
    return r?.result?.value ?? null;
  }
  async blocker() {
    let list;
    try {
      list = await (await fetch(`http://127.0.0.1:${this.port}/json/list`, { signal: AbortSignal.timeout(3000) })).json();
    } catch {
      return null;
    }
    const target = list.find((t) => t.type === "background_page" && t.url.startsWith(`chrome-extension://${UBO_ID}/`));
    if (!target) return null;
    const r = await this.send(target, "Runtime.evaluate", {
      expression: "JSON.stringify({ ready: self.µBlock?.readyToFilter === true, selfieInvalid: self.µBlock?.selfieIsInvalid, allReadyAfter: self.µBlock?.supportStats?.allReadyAfter ?? null, autoUpdate: self.µBlock?.userSettings?.autoUpdate ?? null, urlhausEntries: self.µBlock?.availableFilterLists?.[\"urlhaus-1\"]?.entryCount ?? null })",
      returnByValue: true,
    }).catch(() => null);
    try {
      return JSON.parse(r?.result?.value ?? "null");
    } catch {
      return null;
    }
  }
  close() {
    for (const s of this.sockets.values()) s.close();
    this.sockets.clear();
  }
}

function withoutEntitlements(xml, keys) {
  return keys.reduce((out, key) => {
    const tag = `<key>${key}</key>`;
    const start = out.indexOf(tag);
    if (start < 0) return out;
    const rest = out.slice(start + tag.length).trimStart();
    const valueStart = out.length - rest.length;
    const close = rest.startsWith("<array>") ? "</array>" : rest.startsWith("<string>") ? "</string>" : "/>";
    return out.slice(0, start) + out.slice(valueStart + rest.indexOf(close) + close.length);
  }, xml);
}

function prepareApp(app, out, bundle) {
  const copy = join(out, "Solara.app");
  rmSync(copy, { recursive: true, force: true });
  mkdirSync(out, { recursive: true });
  execFileSync("cp", ["-Rc", app, copy]);
  isolateBenchCopy(copy);
  if (!bundle) {
    resignForBench(app, copy, { extra: ["com.apple.security.cs.allow-dyld-environment-variables"] });
    writeFileSync(join(out, "prepared.json"), JSON.stringify({ app, channel: "native" }));
    return copy;
  }
  cpSync(bundle, join(copy, "Contents/Resources/main.jsbundle"));
  const info = spawnSync("codesign", ["-dvv", app], { encoding: "utf8" }).stderr;
  const identity = process.env.BENCH_SIGN_IDENTITY ?? info.match(/^Authority=(.+)$/m)?.[1] ?? "-";
  const entitlements = join(out, "entitlements.plist");
  const granted = execFileSync("codesign", ["-d", "--entitlements", "-", "--xml", app], { encoding: "utf8" });
  const marker = ["com.apple.security.cs.allow-dyld-environment-variables", "com.apple.security.cs.disable-library-validation"]
    .filter((key) => !granted.includes(`<key>${key}</key>`)).map((key) => `<key>${key}</key><true/>`).join("");
  const signable = identity === "-" ? withoutEntitlements(granted, ["com.apple.application-identifier", "com.apple.developer.team-identifier", "keychain-access-groups"]) : granted;
  writeFileSync(entitlements, signable.replace(/<\/dict>\s*<\/plist>\s*$/, `${marker}</dict></plist>`));
  execFileSync("codesign", ["--force", "--sign", identity, "--timestamp=none", "--options", "runtime", "--entitlements", entitlements, copy], { stdio: "inherit" });
  writeFileSync(join(out, "prepared.json"), JSON.stringify({ app, bundle, date: new Date().toISOString() }));
  return copy;
}

function checkPrepared(copy) {
  if (copy.startsWith("/Applications/")) throw new Error(`--prepared runs the app in place; ${copy} is the owner's`);
  const granted = spawnSync("codesign", ["-d", "--entitlements", "-", "--xml", copy], { encoding: "utf8" }).stdout ?? "";
  if (!granted.includes("<key>com.apple.security.cs.allow-dyld-environment-variables</key>"))
    throw new Error(`${copy} isn't a copy native-bench prepared (run once without --prepared, or with --only prepare)`);
  try {
    return JSON.parse(readFileSync(join(dirname(copy), "prepared.json"), "utf8"));
  } catch {
    return { app: copy, bundle: join(copy, "Contents/Resources/main.jsbundle") };
  }
}

function buildBundle(out) {
  const js = join(out, "bench.js"), hbc = join(out, "main.jsbundle");
  const node = process.execPath;
  log("bundling scripts/perf/bench-entry.js (production)");
  execFileSync(node, [join(repoRoot, "node_modules/react-native-macos/scripts/bundle.js"), "bundle", "--entry-file", "scripts/perf/bench-entry.js",
    "--platform", "macos", "--dev", "false", "--minify", "false", "--bundle-output", js, "--assets-dest", join(out, "assets"),
    "--config-cmd", `'${node}' '${join(repoRoot, "node_modules/react-native-macos/cli.js")}' config`], { cwd: appRoot, stdio: "inherit" });
  execFileSync(join(appRoot, "macos/Pods/hermes-engine/destroot/bin/hermesc"), ["-emit-binary", "-O", "-out", hbc, js], { stdio: "inherit" });
  return hbc;
}

const live = new Set();
let stopping = false;

class Instance {
  constructor(side, dataDir) {
    this.side = side;
    this.app = side.app;
    this.dataDir = dataDir;
    this.port = opt.port ? +opt.port : 0;
    this.feed = `${base()}/appcast.xml`;
    this.cdp = new Cdp(this.port);
    this.seq = 0;
    this.env = [];
    this.stalls = {};
    if (native) {
      rmSync(join(dataDir, "app.out.log"), { force: true });
      rmSync(join(dataDir, "native-bench"), { recursive: true, force: true });
      this.channel = new NativeChannel(dataDir, () => this.alive());
    }
  }
  async launch() {
    if (stopping) throw new Error("the bench is stopping");
    live.add(this);
    this.stallLockedAtLaunch = this.stallLocked();
    this.starting = this.acquire();
    try {
      await this.starting;
      if (stopping) throw new Error("the bench is stopping");
      const w = acperf("waitwindow", String(this.pid), "60");
      this.windowAt = w.code === 0 ? +w.out : NaN;
      if (native) {
        if (!this.instance.output().includes("[launch] React Native is off"))
          throw new Error(`React Native off launch was not confirmed (log: ${this.instance.log})`);
        await this.channel.send("ping");
      } else {
        const boot = await this.waitFile("bench-boot.json", 60_000);
        if (stopping) throw new Error("the bench is stopping");
        this.jsStart = boot?.jsStart ?? NaN;
      }
      await this.measureStalls("startup", async () => {}, { cumulative: true });
      return this;
    } catch (error) {
      await this.quit();
      throw error;
    }
  }
  async acquire() {
    const exe = join(realpathSync(this.app), "Contents/MacOS", execFileSync("plutil", ["-extract", "CFBundleExecutable", "raw", join(this.app, "Contents/Info.plist")], { encoding: "utf8" }).trim());
    const main = `^${exe.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}( |$)`;
    if (spawnSync("pgrep", ["-f", main]).status === 0) throw new Error("a bench instance is still running");
    const extra = [...opt.env, ...this.side.env, ...this.env].filter((e) => !e.startsWith("DYLD_INSERT_LIBRARIES="));
    writeSwitches(this.dataDir, extra.find((e) => e.startsWith("SOLARA_SWITCHES="))?.slice(19));
    const dyld = [markerLibrary(), stallLibrary(toolDir), ...(native ? [nativeChannelLibrary(toolDir)] : []), ...(this.frames ? [framesLibrary(toolDir, here)] : []), ...opt.env.filter((e) => e.startsWith("DYLD_INSERT_LIBRARIES=")).map((e) => e.slice(22))].join(":");
    if (process.env.BENCH_MAX_LOAD) await awaitQuiet(() => stopping);
    if (stopping) throw new Error("the bench is stopping");
    this.instance = await launchInstance(this.app, {
      data: this.dataDir, port: this.port || undefined, js: "none", ready: false, scratchMarker: false, keepData: true,
      env: {
        SOLARA_DRAW_WINDOWS: "1", SOLARA_UPDATE_FEED_URL: this.feed, DYLD_INSERT_LIBRARIES: dyld,
        SOLARA_CLI_HOME: join(this.dataDir, "cli"),
        ...Object.fromEntries(extra.map((e) => [e.slice(0, e.indexOf("=")), e.slice(e.indexOf("=") + 1)])),
        SOLARA_REACT_NATIVE: native ? "0" : "1", SOLARA_NATIVE_BENCH: native ? "1" : null,
        ...(native ? { SOLARA_RELEASE_LAUNCH: "1" } : {}),
      },
      args: ["--mute-audio", ...(process.env.BENCH_ALLOW_NETWORK ? [] : ["--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1, EXCLUDE localhost"]), ...(process.env.BENCH_ALLOW_APP_NAP ? [] : ["-NSAppSleepDisabled", "YES"])],
    });
    this.pid = this.instance.pid;
    this.port = this.cdp.port = this.instance.port;
    this.t0 = this.instance.launchedAt;
  }
  marks() {
    try {
      return readFileSync(join(this.dataDir, "bench-marks.jsonl"), "utf8").split("\n").filter(Boolean).flatMap((l) => {
        try {
          return [JSON.parse(l)];
        } catch {
          return [];
        }
      });
    } catch {
      return [];
    }
  }
  alive() {
    try {
      process.kill(this.pid, 0);
      return true;
    } catch {
      return false;
    }
  }
  async waitFile(name, timeout, accept = () => true) {
    const file = join(this.dataDir, name);
    const end = Date.now() + timeout;
    while (Date.now() < end) {
      if (!this.alive()) throw new Error(`the app (pid ${this.pid}) died`);
      try {
        const v = JSON.parse(readFileSync(file, "utf8"));
        if (accept(v)) return v;
      } catch {}
      await sleep(20);
    }
    return null;
  }
  command(action, args) {
    return this.channel.send(action, args);
  }
  async run(body, timeout = +(process.env.BENCH_CMD_TIMEOUT_MS ?? 30_000)) {
    if (native) throw new Error("this phase requires --react-native");
    const id = `b${process.pid}-${++this.seq}-${Date.now()}`;
    writeFileSync(join(this.dataDir, "bench-cmd.js"), `// ${id}\nvar ac = typeof ac === "undefined" ? nn : ac;\n${body}`);
    const r = await this.waitFile("bench-result.json", timeout, (v) => v.id === id);
    if (!r) throw new Error(`no result for: ${body.slice(0, 80)}`);
    if (r.error) throw new Error(`${r.error} in: ${body.slice(0, 80)}`);
    return r.result;
  }
  async pageState(substring, timeout = 20_000, accept = (s) => s) {
    const end = Date.now() + timeout;
    while (Date.now() < end) {
      const t = await this.cdp.find(substring);
      const s = t && (await this.cdp.state(t));
      if (s && accept(s)) return s;
      await sleep(15);
    }
    return null;
  }
  stallLocked() {
    const state = displayState();
    return !!(state.locked || state.asleep);
  }
  async measureStalls(name, run, { cumulative = false } = {}) {
    try {
      const { value, stalls } = await measureStalls({
        checkpoint: () => stallCheckpoint(this.dataDir, this.pid, { alive: () => this.alive() }),
        locked: () => this.stallLocked() || (cumulative && this.stallLockedAtLaunch),
        cumulative,
      }, run);
      const old = this.stalls[name];
      this.stalls[name] = old && !cumulative ? {
        ...stalls,
        status: old.status === "ok" && stalls.status === "ok" ? "ok" : "pending",
        ...(old.reason || stalls.reason ? { reason: old.reason ?? stalls.reason } : {}),
        count: Number.isFinite(old.count) && Number.isFinite(stalls.count) ? old.count + stalls.count : undefined,
        totalMs: Number.isFinite(old.totalMs) && Number.isFinite(stalls.totalMs) ? old.totalMs + stalls.totalMs : undefined,
        fromMs: old.fromMs,
      } : stalls;
      return value;
    } catch (error) {
      this.stalls[name] = { status: "pending", reason: String(error?.message ?? error) };
      throw error;
    }
  }
  async done() {
    if (!this.stallsRecorded && this.pid) {
      this.stallsRecorded = true;
      if (!stopping && this.alive()) await this.measureStalls("instance", async () => {}, { cumulative: true });
      else this.stalls.instance = { status: "pending", reason: "instance exited before final checkpoint" };
      if (this.side.results) (this.side.results.stalls ??= []).push({ scenario: basename(this.dataDir), metrics: this.stalls });
    }
    const secs = +opt.hold;
    if (!stopping && secs > 0 && this.pid && this.alive()) {
      log(`holding ${this.side.label} pid ${this.pid} for ${secs} s (data ${this.dataDir}): lldb -p ${this.pid}, heap ${this.pid}, vmmap --summary ${this.pid}`);
      for (const end = Date.now() + secs * 1000; Date.now() < end && !stopping && this.alive(); ) await sleep(200);
    }
    await this.quit();
  }
  quit() {
    this.quitting ??= (async () => {
      await this.starting?.catch(() => {});
      this.cdp.close();
      if (this.instance) {
        await this.instance.quit({ graceful: !stopping });
        if (this.instance.alive) throw new FatalError(`the bench instance (pid ${this.pid}) is still running`);
      }
      live.delete(this);
    })();
    return this.quitting;
  }
}

const base = () => `http://127.0.0.1:${server.address().port}`;
let server;

const WINDOW = `(() => { const s = ac.store.getState(); return s.ui.focusedWindowId && s.windows[s.ui.focusedWindowId] ? s.ui.focusedWindowId : s.windowOrder.find((id) => s.windows[id] && !s.windows[id].kind); })()`;

function writeBigSeed(side) {
  const dir = side.template;
  const version = execFileSync("plutil", ["-extract", "CFBundleShortVersionString", "raw", join(side.src, "Contents/Info.plist")], { encoding: "utf8" }).trim();
  const files = buildSeed(base(), version);
  delete files["perf-probe"];
  const session = files["session.json"];
  const win = session.windows[0];
  for (const t of session.tabs) {
    const id = t.id === win.activeTabIds.default ? "seed" : `p-${t.id}`;
    t.url = `${base()}/static?id=${id}`;
    if (t.pinnedUrl) t.pinnedUrl = t.url;
  }
  for (const [name, value] of Object.entries(files)) writeFileSync(join(dir, name), JSON.stringify(value));
  const roots = files["bookmarks.json"].bookmarks.roots.default;
  const nodes = files["bookmarks.json"].bookmarks.nodes;
  const urls = new Set();
  const walk = (id) => {
    const node = nodes[id];
    if (node.kind === "folder") node.children.forEach(walk);
    else urls.add(node.url);
  };
  walk(roots.bar);
  walk(roots.other);
  if (opt["fixture-out"]) side.fixture = { version: 1, seed: "big", migrated: true, offline: true, origin: base(), tabs: 200,
    source: { tabs: 158, bookmarks: urls.size },
    catalogs: { "": { history: 5000, bookmarks: 900 }, work: { history: 800, bookmarks: 100 } } };
  if (opt["fixture-out"]) writeFileSync(join(dir, "bench-offline"), "1");
  log(`seeded the big session (${side.label}): ${session.tabs.length} tabs, ${files["history.json"].history.default.length} history entries`);
}

async function awaitBlockerSelfie(app, side) {
  const start = Date.now();
  let state = null;
  for (const end = start + BLOCKER_SETTLE_MS; Date.now() < end; await sleep(1000)) {
    if (!app.alive()) throw new Error(`the template instance (${side.label}) exited while uBlock Origin settled`);
    state = await app.cdp.blocker();
    if (state?.ready && state.selfieInvalid === false) {
      const autoUpdate = await app.cdp.blockerEval("(async () => { self.µBlock.userSettings.autoUpdate = false; await self.µBlock.saveUserSettings(); return self.µBlock.userSettings.autoUpdate; })()");
      if (autoUpdate !== false) throw new Error(`template (${side.label}): couldn't turn uBlock Origin's list updates off (${JSON.stringify(autoUpdate)})`);
      state = await app.cdp.blocker();
      await sleep(2000);
      log(`template (${side.label}): uBlock Origin's selfie is on disk after ${Math.round((Date.now() - start) / 1000)} s (${state.allReadyAfter})`);
      side.results.meta.templateBlocker = { ...state, settledMs: Date.now() - start };
      return;
    }
    if (!state && Date.now() - start > 20_000) {
      log(`template (${side.label}): no uBlock Origin background page after 20 s; not waiting for its selfie`);
      side.results.meta.templateBlocker = null;
      return;
    }
  }
  throw new Error(`template (${side.label}): uBlock Origin's selfie wasn't written within ${BLOCKER_SETTLE_MS / 1000} s (last: ${JSON.stringify(state)})`);
}

function shareBlockerStorage(sides) {
  const [first, ...others] = sides;
  const fingerprints = sides.map((side) => {
    try { return readFileSync(join(side.app, "Contents/Resources/Extensions/ublock.fingerprint"), "utf8").trim(); }
    catch { return ""; }
  });
  if (!fingerprints[0] || fingerprints.some((fingerprint) => fingerprint !== fingerprints[0])) {
    for (const side of sides) side.results.meta.blockerStorageFrom = side.label;
    log("uBlock Origin fingerprints differ or are missing: each side keeps its own storage");
    return;
  }
  const root = (side) => join(side.template, "Chromium/Default");
  const present = BLOCKER_STORAGE.filter((part) => existsSync(join(root(first), part)));
  if (!present.length) {
    log(`no uBlock Origin storage in ${first.label}'s template: each side keeps its own`);
    return;
  }
  for (const other of others) for (const part of BLOCKER_STORAGE) {
    rmSync(join(root(other), part), { recursive: true, force: true });
    if (present.includes(part)) cpSync(join(root(first), part), join(root(other), part), { recursive: true });
  }
  for (const side of sides) side.results.meta.blockerStorageFrom = first.label;
  log(`uBlock Origin's storage (lists, selfie, settings) copied from ${first.label}'s template into ${others.map((o) => o.label).join(", ")}`);
}

async function makeTemplate(side) {
  const dir = side.template;
  if (opt["fixture-template"]) {
    const source = resolve(opt["fixture-template"]);
    const nested = (a, b) => relative(a, b) === "" || (!relative(a, b).startsWith("../") && relative(a, b) !== "..");
    if (nested(source, resolve(dir)) || nested(resolve(dir), source)) throw new Error("fixture input must be outside the benchmark template directory");
  }
  rmSync(dir, { recursive: true, force: true });
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  chmodSync(dir, 0o700);
  if (opt["fixture-template"]) {
    const source = resolve(opt["fixture-template"]);
    const manifest = validateFixtureManifest(JSON.parse(readFileSync(join(source, "fixture.json"), "utf8")), base());
    assertMigrated(source);
    execFileSync("cp", ["-Rc", `${source}/.`, dir]);
    side.fixture = manifest;
    side.results.meta.fixture = { path: source, ...manifest, sourceMode: side.sourceMode };
    return;
  }
  if (opt.seed) return writeBigSeed(side);
  log(`seeding a session (${side.label})`);
  writeFileSync(join(dir, "onboarding.json"), JSON.stringify({ version: 1, completedAt: 1 }));
  writeFileSync(join(dir, "bench-offline"), "1");
  const app = await new Instance(side, dir).launch();
  try {
    const url = `${base()}/static?id=seed`;
    if (native) await app.command("newTab", { url });
    else await app.run(`const w = ${WINDOW}; ac.store.getState().newTab(w, { url: ${JSON.stringify(url)} }); return w;`);
    if (!(await app.pageState("id=seed", 30_000, (s) => s.fcp))) throw new Error("seed page never painted");
    if (native) {
      const { windows } = await app.command("snapshot");
      const keep = windows.find((w) => w.tabs.some((t) => t.url === url));
      if (!keep) throw new Error("seed tab is missing from the native workspace");
      await keepSeedTab(app, keep);
      for (const window of windows) if (window.id !== keep.id) await app.command("closeWindow", { window: window.id });
    } else await app.run(`const s = ac.store.getState(); const w = ${WINDOW};
      const keep = s.windows[w].tabIds.find((id) => s.tabs[id].url.includes("id=seed"));
      for (const id of s.windows[w].tabIds) if (id !== keep) ac.store.getState().closeTab(id);
      for (const id of s.windowOrder) if (id !== w) ac.store.getState().closeWindow(id);
      ac.store.getState().activate(keep); return keep;`);
    await sleep(4000);
    await awaitBlockerSelfie(app, side);
  } finally {
    await app.quit();
  }
  for (const f of ["bench-cmd.js", "bench-result.json", "bench-boot.json", "native-bench"])
    rmSync(join(dir, f), { force: true, recursive: f === "native-bench" });
}

function assertMigrated(dir) {
  if (!existsSync(join(dir, "bench-offline"))) throw new Error(`missing offline omnibox marker in ${dir}`);
  for (const name of ["history.json", "bookmarks.json"]) if (existsSync(join(dir, name))) throw new Error(`legacy ${name} remains in ${dir}; prepare a migrated fixture first`);
}

async function awaitFixture(app, side, extraTabs = 0) {
  let snapshot;
  for (const end = Date.now() + 60_000; Date.now() < end; ) {
    snapshot = await app.run("return ac.omniboxFixture();");
    if (fixtureReady(snapshot, side.fixture, side.sourceMode, extraTabs)) return snapshot;
    await sleep(100);
  }
  throw new Error(`omnibox fixture not ready for ${side.sourceMode}: ${JSON.stringify(snapshot)}`);
}

async function prepareFixture(side) {
  const app = new Instance(side, side.template);
  try {
    await app.launch();
    if (!(await app.pageState("id=seed", 30_000, (state) => state.fcp))) throw new Error("fixture seed page never painted");
    const warm = await app.run(`return ac.store.getState().newTab(${WINDOW});`);
    await awaitFixture(app, side, 1);
    await app.run(`ac.store.getState().closeTab(${JSON.stringify(warm)}); return true;`);
    const snapshot = await awaitFixture(app, side);
    for (const end = Date.now() + 60_000; Date.now() < end && ["history.json", "bookmarks.json"].some((name) => existsSync(join(side.template, name))); ) {
      if (!app.alive()) throw new Error("fixture preparation instance died");
      await sleep(100);
    }
    assertMigrated(side.template);
    side.fixture.preparedSourceMode = side.sourceMode;
    side.fixture.preparedSnapshot = snapshot;
  } finally {
    await app.quit();
  }
  for (const name of ["bench-cmd.js", "bench-result.json", "bench-boot.json", "bench-marks.jsonl", "bench-perf"]) rmSync(join(side.template, name), { force: true });
  writeFileSync(join(side.template, "fixture.json"), JSON.stringify(side.fixture, null, 2));
  const target = resolve(opt["fixture-out"]);
  const child = relative(resolve(side.template), target);
  if (child === "" || (!child.startsWith("../") && child !== "..")) throw new Error("fixture output must be outside the benchmark template directory");
  if (existsSync(target)) throw new Error(`fixture output appeared during preparation: ${target}`);
  mkdirSync(dirname(target), { recursive: true });
  execFileSync("cp", ["-Rc", side.template, target]);
  console.log(`migrated fixture ${target}; --fixture-template ${target} --page-port ${server.address().port}`);
}

function freshDir(side, name) {
  const dir = join(side.dir, "data", name);
  rmSync(dir, { recursive: true, force: true });
  mkdirSync(dirname(dir), { recursive: true });
  execFileSync("cp", ["-Rc", side.template, dir]);
  return dir;
}

async function launchRun(side, i) {
  const copy = opt["fresh-copy"] ? join(side.dir, "fresh", `app-${i}`) : null;
  if (copy) {
    rmSync(copy, { recursive: true, force: true });
    mkdirSync(copy, { recursive: true });
    execFileSync("cp", ["-Rc", side.app, join(copy, "Solara.app")]);
  }
  const app = new Instance(copy ? { ...side, app: join(copy, "Solara.app") } : side, freshDir(side, `launch-${i}`));
  const traceFile = join(app.dataDir, "startup-trace.json");
  const display = { before: displayState() };
  if (opt["trace-startup"]) {
    app.env.push(`SOLARA_CHROMIUM_SWITCHES=--trace-startup=${opt["trace-startup"]} --trace-startup-file=${traceFile} --trace-startup-duration=4 --trace-startup-format=json`);
  }
  try {
    await app.launch();
    const page = await app.pageState("id=seed", 30_000, (s) => s.fcp);
    const contentMarks = () => {
      const marks = app.marks();
      const content = marks.find((m) => m.content >= app.t0);
      return { content, committed: content && marks.find((m) => m.committed >= content.content && m.window === content.window) };
    };
    let { content, committed } = contentMarks();
    for (const end = Date.now() + 5000; !native && !committed && Date.now() < end; await sleep(20)) ({ content, committed } = contentMarks());
    const chromeCommittedAt = native ? app.marks().find((m) => m.chromeCommitted >= app.t0)?.chromeCommitted : null;
    const nativeWork = native ? null : await app.run(`const module = globalThis.expo?.modules?.SolaraWindowShell;
      return typeof module?.nativeWork === "function" ? module.nativeWork(false).then(JSON.parse) : null;`);
    const r = {
      window: app.windowAt - app.t0,
      withContent: windowWithContent(app, app.windowAt, app.t0, committed),
      js: app.jsStart - app.t0,
      firstPaint: (page?.fcp ?? NaN) - app.t0,
      firstFrame: (page?.frame ?? NaN) - app.t0,
      load: Math.round(loadavg()[0] * 10) / 10,
      stalls: app.stalls,
      display,
      nativeWork,
      nativeChromeCommit: (chromeCommittedAt ?? nativeWork?.launchWork?.chromeCommittedAt ?? NaN) - app.t0,
    };
    await sleep(3000);
    r.nativeWorkSettled = native ? null : await app.run(`const module = globalThis.expo?.modules?.SolaraWindowShell;
      return typeof module?.nativeWork === "function" ? module.nativeWork(false).then(JSON.parse) : null;`);
    if (r.nativeWorkSettled?.launchWork) {
      for (const end = Date.now() + 5000; !Number.isFinite(r.nativeWorkSettled.launchWork.chromeCommittedAt) && Date.now() < end;) {
        await sleep(50);
        r.nativeWorkSettled = await app.run(`return globalThis.expo.modules.SolaraWindowShell.nativeWork(false).then(JSON.parse);`);
      }
      if (!Number.isFinite(r.nativeWorkSettled.launchWork.chromeCommittedAt)) {
        throw new Error(`native chrome did not commit: ${JSON.stringify(r.nativeWorkSettled.launchWork)}`);
      }
      r.nativeChromeCommit = r.nativeWorkSettled.launchWork.chromeCommittedAt - app.t0;
    }
    await app.measureStalls("launch", async () => {}, { cumulative: true });
    if (opt.seed) r.pageTargets = (await app.cdp.targets()).length;
    if (opt["trace-startup"]) {
      const trace = await app.waitFile("startup-trace.json", 15_000, (v) => Array.isArray(v.traceEvents));
      if (trace) {
        mkdirSync(join(side.dir, "traces"), { recursive: true });
        r.trace = join(side.dir, "traces", `launch-${i}.json`);
        execFileSync("cp", [traceFile, r.trace]);
      }
    }
    log(`${side.tag}launch ${i}:`, JSON.stringify(r));
    side.results.launch.push(r);
  } finally {
    await app.done();
    display.after = displayState();
    if (copy) rmSync(copy, { recursive: true, force: true });
  }
  await sleep(3000);
}

async function idleWindow(app, secs) {
  if (!native) await app.run(`ac.pause(${secs * 1000 + 1500}); return true;`);
  const probe = spawn(join(toolDir, "acperf"), ["input", String(app.pid), String(secs)], { stdio: ["ignore", "pipe", "ignore"] });
  let said = "";
  probe.stdout.on("data", (d) => (said += d));
  const probed = new Promise((done) => (probe.on("close", done), probe.on("error", done)));
  const a = usage(app.pid);
  await sleep(secs * 1000);
  const b = usage(app.pid);
  if ((await Promise.race([probed.then(() => true), sleep(2000)])) !== true) probe.kill();
  let input = null;
  try {
    input = JSON.parse(said.trim());
  } catch {}
  if (!Number.isFinite(input?.inputSecs)) input = null;
  await sleep(2000);
  const asked = Date.now();
  const late = native ? (await app.command("ping"), null) : await app.run(`return new Promise((r) => { const t = Date.now(); setTimeout(() => r(Date.now() - t - 100), 100); });`);
  return { ...usageDelta(a, b), input, afterIdle: { commandMs: Date.now() - asked, timerLateMs: late } };
}

async function throttled(app) {
  for (const t of await app.cdp.targets()) {
    const r = await app.cdp.send(t, "Runtime.evaluate", {
      expression: `document.visibilityState !== "visible" ? -1 : new Promise((done) => { let n = 0; const t0 = performance.now();
        (function f() { n++; if (performance.now() - t0 < 250) requestAnimationFrame(f); else done(n); })(); })`,
      awaitPromise: true, returnByValue: true,
    }, 3000).catch(() => null);
    const frames = r?.result?.value;
    if (typeof frames === "number" && frames >= 0) return frames < 5;
  }
  return null;
}

async function openTabs(app, from, to, kind = "static") {
  for (let i = from; i < to; i++) {
    const url = `${base()}/${kind}?id=t${i}`;
    if (native) await app.command("newTab", { url });
    else await app.run(`ac.store.getState().newTab(${WINDOW}, { url: ${JSON.stringify(url)} }); return true;`);
    if (!(await app.pageState(`id=t${i}`, 30_000, (s) => s.fcp))) throw new Error(`tab t${i} never painted`);
  }
}

async function nativeWindow(app) {
  const { windows } = await app.command("snapshot");
  if (!windows.length) throw new Error("native workspace has no window");
  return windows[0];
}

async function keepSeedTab(app, window) {
  window ??= await nativeWindow(app);
  const keep = window.tabs.find((t) => t.url.includes("id=seed"));
  if (!keep) throw new Error("native workspace lost its seed tab");
  await app.command("activate", { window: window.id, tab: keep.id });
  for (const tab of window.tabs) if (tab.id !== keep.id) await app.command("closeTab", { window: window.id, tab: tab.id });
}

async function tabIds(app) {
  if (native) {
    const window = await nativeWindow(app);
    return window.tabs.map(({ id, url }) => [id, url, window.id]);
  }
  return app.run(`const s = ac.store.getState(); return s.windows[${WINDOW}].tabIds.map((id) => [id, s.tabs[id].url]);`);
}

function layoutTraceCommand(action, detail) {
  if (!opt["layout-trace"]) return "const t = ac.now();";
  return `const trace = globalThis.expo.modules.SolaraWindowShell;
    if (typeof trace.layoutTrace !== "function" || typeof trace.layoutTraceMark !== "function") throw new Error("layout trace requires Debug or SOLARA_PERF_TRACE");
    trace.layoutTrace(true);
    const t = ac.now(); trace.layoutTraceMark("command", ${JSON.stringify(`${action}:${detail}`)});`;
}

async function readLayoutTrace(app, sample) {
  if (!opt["layout-trace"]) return null;
  if (native) {
    const command = { stage: "command", phase: "event", detail: sample.action, at: sample.commandAt };
    const marks = app.marks().filter((mark) => mark.at >= sample.commandAt && mark.at <= Date.now());
    return { ...sample, events: [command], marks };
  }
  const observed = await app.run(`const s = ac.store.getState();
    const tab = Object.values(s.tabs).find(tab => tab.url === ${JSON.stringify(sample.url)});
    return { events: JSON.parse(globalThis.expo.modules.SolaraWindowShell.layoutTrace(true)), tabId: tab?.id ?? null, windowId: tab?.windowId ?? null };`);
  if (!Array.isArray(observed.events) || !observed.events.some(event => event.stage === "command")) throw new Error("layout trace did not record the command");
  return { ...observed, ...sample, marks: app.marks().filter(mark => Object.values(mark).some(value => typeof value === "number" && value >= sample.commandAt && value <= Date.now())) };
}

function windowWithContent(app, shownAt, commandAt, committed, number) {
  const chrome = native && app.marks().find((m) => m.chromeCommitted >= commandAt && (number == null || m.window === number));
  const at = native ? chrome?.chromeCommitted : committed?.committed;
  return Number.isFinite(at) ? Math.max(shownAt, at) - commandAt : NaN;
}

async function newWindow(app, id, layoutTrace) {
  const watcher = spawn(join(toolDir, "acperf"), ["newwindow", String(app.pid), "20"], { stdio: ["ignore", "pipe", "ignore"] });
  let said = "";
  watcher.stdout.on("data", (d) => (said += d));
  const exited = new Promise((done) => watcher.on("exit", done));
  for (const end = Date.now() + 10_000; !said.includes("ready") && Date.now() < end; ) await Promise.race([exited, sleep(5)]);
  const url = `${base()}/static?id=${id}`;
  const created = native ? await app.command("newWindow", { url }) : null;
  const at = native ? created.at : await app.run(`${layoutTraceCommand("newwindow", id)} ac.actions.openWindow({ url: ${JSON.stringify(url)} }); return t;`);
  await exited;
  const shown = JSON.parse(said.split("\n").find((l) => l.startsWith("{")) ?? "null");
  const s = await app.pageState(`id=${id}`, 20_000, (st) => st.fcp);
  const marks = app.marks();
  const content = marks.find((m) => m.content >= at && (!shown || m.window === shown.id));
  const committed = content && marks.find((m) => m.committed >= content.content && m.window === content.window);
  if (layoutTrace) layoutTrace.push(await readLayoutTrace(app, { action: "newwindow", commandAt: at, url: `${base()}/static?id=${id}`, shownAt: shown?.at ?? null, paintAt: s?.fcp ?? null, frameAt: s?.frame ?? null, domAt: s?.dom ?? null }));
  if (native) {
    const { windows } = await app.command("snapshot");
    const window = windows.find((w) => w.tabs.some((t) => t.url === url));
    if (!window) throw new Error("new native window is missing");
    await app.command("closeWindow", { window: window.id });
  } else await app.run(`const s = ac.store.getState(); const t = Object.values(s.tabs).find((t) => t.url.includes("id=${id}"));
    if (t) ac.store.getState().closeWindow(t.windowId); return true;`);
  await sleep(1500);
  return {
    window: shown ? shown.at - at : NaN,
    withContent: shown ? windowWithContent(app, shown.at, at, committed, shown.id) : NaN,
    firstPaint: s ? s.fcp - at : NaN,
    firstFrame: s?.frame ? s.frame - at : NaN,
  };
}

async function windowsRun(side, i) {
  const app = new Instance(side, freshDir(side, `windows-${i}`));
  const r = { newWindow: [], stalls: app.stalls, display: { before: displayState() } };
  if (opt["layout-trace"]) r.layoutTrace = [];
  try {
    await app.launch();
    await app.pageState("id=seed", 30_000, (s) => s.fcp);
    await sleep(10_000);
    for (let k = 0; k < 8; k++) r.newWindow.push(await app.measureStalls("newwindow", () => newWindow(app, `w${k}`, r.layoutTrace)));
    log(`${side.tag}windows ${i}:`, JSON.stringify(r.newWindow));
    side.results.windows.push(r);
  } finally {
    await app.done();
    r.display.after = displayState();
  }
}


async function recover(app) {
  await app.run(`const s = ac.store.getState(); const w = ${WINDOW};
    if (s.windowUi[w]?.panel.open) s.closePanel(w);
    for (const id of s.windows[w].tabIds) if (!s.tabs[id].url && s.windows[w].tabIds.length > 1) ac.store.getState().closeTab(id);
    return true;`);
  await sleep(1500);
}

function postKeys(app, gap, ...specs) {
  const r = acperf("postkeys", String(app.pid), String(gap), ...specs);
  if (r.code === 77) throw new FatalError(r.err || "acperf postkeys: macOS event-posting access denied");
  if (r.code !== 0) throw new Error(`acperf postkeys ${specs.join(" ")} failed (${r.code}): ${r.out}`);
  return r.out.split("\n").filter(Boolean).map((l) => JSON.parse(l));
}

async function postSeen(app, spec) {
  for (let attempt = 0; attempt < 4; attempt++) {
    const [press] = postKeys(app, 0, spec);
    for (const end = Date.now() + 1500; Date.now() < end; await sleep(15)) {
      const seen = app.marks().find((m) => m.keydown !== undefined && m.made >= press.at - 5 && m.made < press.at + 400);
      if (seen) return { posted: press.at, at: seen.made, attempts: attempt + 1 };
    }
  }
  return null;
}

const journeyState = (app) => app.run(`const j = ac.journeys();
  return { on: j.on, native: j.native, pending: j.pending, samples: j.samples, counts: j.counts, marks: j.marks,
    queries: j.queries };`);

async function waitFor(app, accept, timeout, every = 60) {
  for (const end = Date.now() + timeout; Date.now() < end; ) {
    const st = await journeyState(app);
    if (accept(st)) return st;
    await sleep(every);
  }
  return null;
}

const sampled = (st, step) => st.samples[step]?.length ?? 0;
function markAfter(st, kind, from) {
  let first = NaN;
  for (const list of Object.values(st.marks))
    for (const [k, at] of list) if (k === kind && at >= from - 1 && !(at >= first)) first = at;
  return first;
}
const markOf = (st, key, kind, from) => (st.marks[key] ?? []).filter(([k, at]) => k === kind && at >= from - 1).map(([, at]) => at).sort((a, b) => a - b)[0] ?? NaN;

const pad2 = (n) => String(n).padStart(2, "0");
const journeyWindow = (app) => app.run(`return ac.benchWindow ? ac.benchWindow().windowId : ${WINDOW};`);

function delivery(app, at) {
  const keys = app.marks().filter((m) => m.keydown !== undefined && Math.abs(m.made - at) < 100);
  keys.sort((a, b) => Math.abs(a.made - at) - Math.abs(b.made - at));
  return keys[0] ? keys[0].keydown - keys[0].made : NaN;
}

async function openNewTab(app) {
  let press, bar = null;
  for (let attempt = 0; attempt < 2 && !bar; attempt++) {
    press = await postSeen(app, "cmd+t");
    if (!press) {
      const sample = join(app.dataDir, "input-stopped-sample.txt");
      try { execFileSync("/usr/bin/sample", [String(app.pid), "2", "-file", sample], { stdio: "ignore", timeout: 20000 }); } catch {}
      throw new FatalError(`Cmd-T: input delivery stopped: no key down reached the app's key log after four posts (main thread sampled into ${sample}). Also running: ${inputContenders(app.pid)}`);
    }
    bar = await waitFor(app, (st) => st.pending.some((q) => q.journey === "j2" && q.bar !== undefined && q.t0 >= press.at - 5), 2500);
  }
  return { press, bar };
}

function inputContenders(ownPid) {
  const lines = spawnSync("ps", ["-axo", "pid=,command="], { encoding: "utf8" }).stdout.split("\n");
  const others = lines.map((l) => l.trim()).filter((l) => /MacOS\/Solara( |$)|swiftpm-testing-helper|\.xctest\/|acperf postkeys/.test(l) && !l.startsWith(`${ownPid} `) && !l.includes(resolve(opt.out)));
  let holder = "none";
  try { holder = readFileSync(join(process.env.AC_LOCK_ROOT || "/tmp", "ac-uitest.holder"), "utf8").trim(); } catch {}
  return `${others.length ? others.map((l) => l.slice(0, 160)).join("; ") : "no other Solara instance, test helper or key poster"}; uitest lock: ${holder.slice(0, 200)}`;
}

async function newTabKey(app, side, i, k) {
  const before = await journeyState(app);
  const { press, bar } = await openNewTab(app);
  const p = bar?.pending.filter((q) => q.journey === "j2" && q.bar !== undefined && q.t0 >= press.at - 5).at(-1);
  if (!p) return { lost: "no bar" };
  if (!(await waitFor(app, (st) => markOf(st, p.key, "typeable", press.at) >= 0, 5000, 150))) return { lost: "never typeable", tab: p.key };
  if (side.fixture) await awaitFixture(app, side, 1);
  await sleep(150);
  const key = await postSeen(app, "text:n");
  if (!key) return { lost: "key never arrived", tab: p.key };
  const done = await waitFor(app, (st) => !!querySample(st, p.key, "n", key.at, before.queries), 8000, 120);
  const barKey = `bar:${await journeyWindow(app)}`;
  const shown = done && (await waitFor(app, (st) => markOf(st, barKey, "keyShown", key.at) >= 0, 1500, 60));
  if (!done) {
    const now = await journeyState(app);
    const q = now.pending.find((x) => x.key === p.key);
    const d = (v) => (v === undefined ? "-" : Math.round(v - press.at));
    return { lost: `no suggestions (pending: ${q ? `bar ${d(q.bar)} keyAt ${d(q.keyAt)} suggested ${d(q.suggested)}` : "gone"}; typed at +${Math.round(key.at - press.at)} (seen by the app after ${Math.round(delivery(app, key.at))} ms); marks ${(now.marks[p.key] ?? []).map(([k]) => k).join()}${now.queries.some((x) => x.tabId === p.key && x.invalidated && x.keyAt >= key.at - 1) ? "; its query sample was invalidated by a later recompute" : ""})`, tab: p.key };
  }
  const correlated = querySample(done, p.key, "n", key.at, before.queries);
  const last = (step) => (sampled(done, step) > sampled(before, step) ? done.samples[step].at(-1) : NaN);
  return {
    tab: p.key, query: correlated.query, generation: correlated.generation, keyAt: correlated.keyAt,
    committedAt: correlated.committedAt, shownAt: correlated.shownAt,
    ...(p.source === "native" ? { nativeStore: p.heard - press.at } : { js: p.heard - press.at }),
    commit: p.bar - press.at,
    shown: markOf(done, p.key, "bar", press.at) - press.at,
    typeable: markOf(done, p.key, "typeable", press.at) - press.at,
    suggest: correlated.shownAt - key.at,
    keyShown: shown ? markOf(shown, barKey, "keyShown", key.at) - key.at : NaN,
    keyFrame: shown ? markOf(shown, barKey, "keyShownFrame", key.at) - key.at : NaN,
    appTypeable: last("j2_typeable"),
    appSuggest: correlated.shownAt - correlated.keyAt,
    t0Skew: p.t0 - press.at,
    delivery: delivery(app, press.at),
    suggestDelivery: delivery(app, key.at),
    postGap: press.at - press.posted,
  };
}

async function navigateByEnter(app, side, id, from) {
  const url = `127.0.0.1:${server.address().port}/static?id=${id}`;
  let tab = null;
  if (from === "newtab") {
    const { press, bar } = await openNewTab(app);
    tab = bar?.pending.filter((q) => q.journey === "j2" && q.bar !== undefined && q.t0 >= press.at - 5).at(-1)?.key;
    if (!tab) return { lost: "no bar" };
    if (!(await waitFor(app, (st) => markOf(st, tab, "typeable", press.at) >= 0, 5000, 150))) return { lost: "never typeable", tab };
  } else {
    const w = JSON.stringify(await journeyWindow(app));
    let open = false;
    for (let attempt = 0; attempt < 2 && !open; attempt++) {
      if (!(await postSeen(app, "cmd+l"))) continue;
      for (const end = Date.now() + 2500; !open && Date.now() < end; await sleep(60)) open = await app.run(`return ac.benchWindow ? ac.benchWindow(${w}).panelOpen : !!ac.store.getState().windowUi[${w}]?.panel.open;`);
    }
    if (!open) return { lost: "no panel" };
  }
  await sleep(from === "newtab" ? 150 : 900);
  const [typed] = postKeys(app, 25, `text:${url}`);
  const arrived = () => app.marks().filter((m) => m.keydown !== undefined && m.made >= typed.at - 5 && m.made < typed.at + url.length * 60).length;
  for (const end = Date.now() + 6000; arrived() < url.length && Date.now() < end; ) await sleep(30);
  if (arrived() < url.length) return { lost: "typed keys dropped", tab };
  await journeyState(app);
  await sleep(500);
  const before = await journeyState(app);
  const enter = await postSeen(app, "enter");
  if (!enter) return { lost: "enter never arrived", tab };
  const page = await app.pageState(`id=${id}`, 20_000, (s) => s.fcp);
  const done = await waitFor(app, (st) => sampled(st, "j4_fcp") > sampled(before, "j4_fcp") || (st.counts.j4_no_load ?? 0) > (before.counts.j4_no_load ?? 0), 8000, 120);
  if (!page || !done || sampled(done, "j4_fcp") <= sampled(before, "j4_fcp")) {
    const urls = await app.run(`const s = ac.store.getState(); return Object.values(s.tabs).map((t) => t.url);`);
    return { lost: `${!page ? "no page" : "no sample"} (tabs: ${urls.map((u) => u.slice(-24)).join(" ")})`, tab };
  }
  const at = (kind) => markAfter(done, kind, enter.at) - enter.at;
  const last = (step) => (sampled(done, step) > sampled(before, step) ? done.samples[step].at(-1) : NaN);
  return {
    tab,
    request: at("request"), start: at("start"), commit: at("commit"), fcp: at("fcp"),
    engine: markAfter(done, "fcp", enter.at) - markAfter(done, "request", enter.at),
    pageFcp: page.fcp - enter.at,
    appFcp: last("j4_fcp"),
    delivery: delivery(app, enter.at),
  };
}

function appUsesMetro(side) {
  return [...opt.env, ...side.env].some((entry) => entry.startsWith("SOLARA_JS_LOCATION="));
}

async function journeyRun(side, i, parts) {
  const dir = freshDir(side, `journeys-${i}`);
  writeFileSync(join(dir, "bench-perf"), "1");
  if (appUsesMetro(side)) writeFileSync(join(dir, ".solara-probe-scratch"), "", { mode: 0o600 });
  const n = +opt["journey-n"];
  const app = new Instance(side, dir);
  app.env.push("AC_BENCH_KEYLOG=1");
  const r = { stalls: app.stalls, j2: [], j4new: [], j4page: [], lost: { j2: [], j4new: [], j4page: [] }, load: [Math.round(loadavg()[0])], display: { before: displayState() } };
  const note = async (kind, x, k) => {
    if (!x.lost) return void r[kind].push(x);
    r.lost[kind].push(x.lost);
    log(`${side.tag}journeys ${i} ${kind} ${k}: lost (${x.lost})`);
    await recover(app);
  };
  try {
    await app.launch();
    await app.pageState("id=seed", 30_000, (s) => s.fcp);
    await sleep(6000);
    const timing = await app.run(`const j = ac.journeys(); return { on: j.on, native: j.native };`);
    if (!timing.on || !timing.native) throw new Error(`perf timing is unavailable: ${JSON.stringify(timing)}`);
    if (side.fixture) r.fixture = await awaitFixture(app, side);
    const closeTab = (tab) => tab && app.run(`ac.store.getState().closeTab(${JSON.stringify(tab)}); return true;`);
    if (parts.has("newtabkey")) {
      for (let k = 0; k < n; k++) {
        const x = await app.measureStalls("newtabkey", () => newTabKey(app, side, i, k));
        await note("j2", x, k);
        await sleep(1200);
        await closeTab(x.tab);
        await sleep(1000);
        if (side.fixture) await awaitFixture(app, side);
      }
      if (r.j2.length !== n) throw new Error(`J2 has ${r.j2.length}/${n} valid correlated samples: ${r.lost.j2.join("; ")}`);
      log(`${side.tag}journeys ${i} j2:`, JSON.stringify(r.j2.map((x) => Math.round(x.typeable))));
    }
    if (parts.has("navigate")) {
      for (let k = 0; k < n; k++) {
        const x = await app.measureStalls("navigate.newtab", () => navigateByEnter(app, side, `j${i}n${pad2(k)}`, "newtab"));
        await note("j4new", x, k);
        await sleep(1500);
        await closeTab(x.tab);
        await sleep(1000);
      }
      for (let k = 0; k < n; k++) {
        const x = await app.measureStalls("navigate.page", () => navigateByEnter(app, side, `j${i}p${pad2(k)}`, "page"));
        await note("j4page", x, k);
        await sleep(1800);
      }
      log(`${side.tag}journeys ${i} j4:`, JSON.stringify([r.j4new.map((x) => Math.round(x.fcp)), r.j4page.map((x) => Math.round(x.fcp))]));
    }
    r.load.push(Math.round(loadavg()[0]));
    side.results.journeys.push(r);
  } finally {
    await app.done();
    r.display.after = displayState();
  }
}

const SESSION_PARTS = ["idle", "memory", "switch", "newtab", "newwindow"];

function slope(points, key) {
  const xs = points.map((p) => p.k), ys = points.map((p) => p[key]);
  const n = xs.length, mx = xs.reduce((a, b) => a + b, 0) / n, my = ys.reduce((a, b) => a + b, 0) / n;
  const sxx = xs.reduce((a, x) => a + (x - mx) ** 2, 0);
  return sxx ? xs.reduce((a, x, i) => a + (x - mx) * (ys[i] - my), 0) / sxx : NaN;
}

async function memSlopeRun(side, i) {
  const app = new Instance(side, freshDir(side, `memslope-${i}`));
  const r = { points: [], load: [Math.round(loadavg()[0])] };
  try {
    await app.launch();
    await app.pageState("id=seed", 30_000, (s) => s.fcp);
    await sleep(30_000);
    const point = (k) => {
      const f = footprint(usage(app.pid));
      r.points.push({ k, totalMB: f.totalMB, browserMB: f.kinds.browser ?? NaN, processes: f.processes, kinds: f.kinds });
    };
    point(0);
    for (let k = 1; k <= +opt["mem-windows"]; k++) {
      if (native) await app.command("newWindow");
      else await app.run(`ac.actions.openWindow(); return 1;`);
      await sleep(10_000);
      point(k);
    }
    r.slopeTotalMB = slope(r.points, "totalMB");
    r.slopeBrowserMB = slope(r.points, "browserMB");
    r.load.push(Math.round(loadavg()[0]));
  } finally {
    await app.done();
  }
  log(`${side.tag}memslope ${i}: ${r.points.map((p) => Math.round(p.totalMB)).join(" → ")} MB total, slope ${r.slopeTotalMB.toFixed(1)} MB/window (browser ${r.slopeBrowserMB.toFixed(1)})`);
  side.results.memslope.push(r);
}

async function sessionRun(side, i, parts) {
  const has = (part) => parts.has(part);
  const secs = +opt.idle;
  const app = new Instance(side, freshDir(side, `session-${i}`));
  const r = { stalls: app.stalls, memory: {}, idle: {}, tabSwitch: [], tabVisible: [], newTab: [], newTabFrame: [], newTabDom: [], newWindow: [], processes: {}, throttled: { tabSwitch: 0, newTab: 0 } };
  if (opt["layout-trace"]) r.layoutTrace = [];
  if (parts.size < SESSION_PARTS.length) r.parts = [...parts];
  r.display = { before: displayState() };
  try {
    await app.launch();
    await app.pageState("id=seed", 30_000, (s) => s.fcp);
    if (has("idle") || has("memory")) await sleep(30_000);
    if (has("memory") && native) {
      const processes = usage(app.pid);
      r.rss = { ...footprint(processes, "resident"), perProcess: processes.map(({ pid, kind, resident }) => ({ pid, kind, resident })) };
    }
    if (has("idle")) r.idle.tabs1 = await app.measureStalls("idle.tabs1", () => idleWindow(app, secs));
    if (has("memory")) r.memory.tabs1 = await app.measureStalls("memory.tabs1", async () => footprint(usage(app.pid)));
    r.blocker = await app.cdp.blocker();
    if (r.blocker && !String(r.blocker.allReadyAfter ?? "").includes("(selfie)")) log(`${side.tag}session ${i}: uBlock Origin didn't start from its selfie (${r.blocker.allReadyAfter}); its memory and CPU rows aren't comparable`);
    await openTabs(app, 1, 10);
    if (has("memory")) {
      await sleep(10_000);
      r.memory.tabs10 = await app.measureStalls("memory.tabs10", async () => footprint(usage(app.pid)));
    }
    await openTabs(app, 10, 20);
    await sleep(15_000);
    if (has("memory")) r.memory.tabs20 = await app.measureStalls("memory.tabs20", async () => footprint(usage(app.pid)));
    if (has("idle")) r.idle.tabs20 = await app.measureStalls("idle.tabs20", () => idleWindow(app, secs));

    const tabs = has("switch") ? (await tabIds(app)).filter(([, url]) => url.includes("/static?id=t")) : [];
    if (has("switch")) await app.measureStalls("switch", async () => {
      for (let k = 0; k < 16; k++) {
        const [id, url, window] = tabs[(k * 7 + 3) % tabs.length];
        const marker = url.match(/id=(t\d+)/)[1];
        const target = await app.cdp.find(`id=${marker}`);
        const before = (await app.cdp.state(target))?.shown?.length ?? 0;
        const hidden = await throttled(app);
        const at = native ? (await app.command("activate", { tab: id, window })).at : await app.run(`${layoutTraceCommand("switch", id)} ac.actions.switchToTab(${JSON.stringify(id)}); return t;`);
        const s = await app.pageState(`id=${marker}`, 5000, (st) => (st.shown?.length ?? 0) > before);
        const shown = s?.shown.at(-1);
        if (hidden) r.throttled.tabSwitch++;
        r.tabSwitch.push(shown && !hidden ? shown[1] - at : NaN);
        const visible = (s ?? (await app.cdp.state(target)))?.vis?.findLast(([t, state]) => state === "visible" && t >= at);
        r.tabVisible.push(visible ? visible[0] - at : NaN);
        if (r.layoutTrace) r.layoutTrace.push(await readLayoutTrace(app, { action: "switch", commandAt: at, tabId: id, url, shownAt: shown?.[1] ?? null, visibleAt: visible?.[0] ?? null, excluded: !!hidden }));
        if (process.env.BENCH_DEBUG) log("switch", marker, "before", before, "at", at - Date.now(), "state", JSON.stringify((await app.cdp.state(target)) ?? null)?.slice(0, 300));
        await sleep(400);
      }

    });

    if (has("newtab")) await app.measureStalls("newtab", async () => {
      for (let k = 0; k < 5; k++) {
        const hidden = await throttled(app);
        const at = native ? (await app.command("newTab", { url: `${base()}/static?id=n${k}` })).at : await app.run(`${layoutTraceCommand("newtab", `n${k}`)} ac.store.getState().newTab(${WINDOW}, { url: "${base()}/static?id=n${k}" }); return t;`);
        const s = await app.pageState(`id=n${k}`, 20_000, (st) => st.fcp);
        if (hidden) r.throttled.newTab++;
        r.newTab.push(s && !hidden ? s.fcp - at : NaN);
        r.newTabFrame.push(s?.frame && !hidden ? s.frame - at : NaN);
        const loaded = s ?? (await app.pageState(`id=n${k}`, 2000, (st) => st.dom));
        r.newTabDom.push(loaded?.dom ? loaded.dom - at : NaN);
        if (r.layoutTrace) r.layoutTrace.push(await readLayoutTrace(app, { action: "newtab", commandAt: at, url: `${base()}/static?id=n${k}`, paintAt: s?.fcp ?? null, frameAt: s?.frame ?? null, domAt: loaded?.dom ?? null, excluded: !!hidden }));
        await sleep(800);
      }
    });
    if (has("newtab")) {
      if (native) {
        const window = await nativeWindow(app);
        for (const tab of window.tabs) if (tab.url.startsWith(`${base()}/static?id=n`))
          await app.command("closeTab", { window: window.id, tab: tab.id });
      } else await app.run(`const s = ac.store.getState(); for (const id of Object.keys(s.tabs)) if (s.tabs[id].url.includes("id=n")) ac.store.getState().closeTab(id); return true;`);
    }

    for (let k = 0; k < (has("newwindow") ? 3 : 0); k++) r.newWindow.push(await app.measureStalls("newwindow", () => newWindow(app, `w${k}`, r.layoutTrace)));

    if (has("memory")) {
      r.processes.tabs20 = usage(app.pid).length;
      if (native) await keepSeedTab(app);
      else await app.run(`const s = ac.store.getState(); const w = ${WINDOW}; const keep = s.windows[w].tabIds.find((id) => s.tabs[id].url.includes("id=seed"));
        ac.store.getState().activate(keep); for (const id of s.windows[w].tabIds) if (id !== keep) ac.store.getState().closeTab(id); return true;`);
      await sleep(30_000);
      r.memory.closed = await app.measureStalls("memory.closed", async () => footprint(usage(app.pid)));
      r.processes.closed = r.memory.closed.processes;
    }
  } finally {
    await app.done();
    r.display.after = displayState();
  }
  log(`${side.tag}session ${i}:`, JSON.stringify({ idle: r.idle, mem: Object.fromEntries(Object.entries(r.memory).map(([k, v]) => [k, Math.round(v.totalMB)])), sw: r.tabSwitch, nt: r.newTab, nw: r.newWindow }));
  side.results.session.push(r);
}

async function navigationRun(side, i) {
  const app = new Instance(side, freshDir(side, `navigation-${i}`));
  const r = { paint: [], frame: [], dom: [], display: { before: displayState() }, stalls: app.stalls };
  try {
    await app.launch();
    if (!(await app.pageState("id=seed", 30_000, (s) => s.fcp))) throw new Error("seed page never painted");
    const window = await nativeWindow(app);
    if (!window.active) throw new Error("native window has no selected tab");
    await app.measureStalls("navigate", async () => {
      for (let k = 0; k < +opt["journey-n"]; k++) {
        const marker = `nav${k}`;
        const url = `${base()}/static?id=${marker}`;
        const { at } = await app.command("navigate", { window: window.id, tab: window.active, url });
        const page = await app.pageState(`id=${marker}`, 20_000, (s) => s.fcp);
        if (!page) throw new Error(`navigation ${k + 1} never painted`);
        r.paint.push(page.fcp - at);
        if (page.frame) r.frame.push(page.frame - at);
        if (page.dom) r.dom.push(page.dom - at);
        await sleep(800);
      }
    });
  } finally {
    await app.done();
    r.display.after = displayState();
  }
  side.results.navigation.push(r);
}

async function throttleRun(side) {
  const app = new Instance(side, freshDir(side, "throttle"));
  try {
    await app.launch();
    await app.pageState("id=seed", 30_000, (s) => s.fcp);
    await openTabs(app, 0, 4, "anim");
    if (native) {
      const window = await nativeWindow(app);
      await app.command("activate", { window: window.id, tab: window.tabs.find((t) => t.url.includes("id=seed")).id });
    } else await app.run(`const s = ac.store.getState(); const w = ${WINDOW}; ac.store.getState().activate(s.windows[w].tabIds.find((id) => s.tabs[id].url.includes("id=seed"))); return true;`);
    await sleep(12_000);
    const read = async () => {
      const out = {};
      for (const t of await app.cdp.targets()) if (t.url.includes("/anim?") || t.url.includes("id=seed")) out[t.url.match(/id=(\w+)/)[1]] = await app.cdp.state(t);
      return out;
    };
    const a = await read();
    const t0 = Date.now();
    await sleep(10_000);
    const b = await read();
    const secs = (Date.now() - t0) / 1000;
    const tabs = {};
    for (const [id, s] of Object.entries(b)) {
      const p = a[id];
      if (!s || !p) continue;
      tabs[id] = { visibility: s.visibility, rafPerSec: (s.raf - p.raf) / secs, fastTimerPerSec: (s.fast - p.fast) / secs, secondTimerPerSec: (s.ticks - p.ticks) / secs };
    }
    const idle = await idleWindow(app, 20);
    side.results.throttle.push({ tabs, idle });
    log(`${side.tag}throttle:`, JSON.stringify(tabs), JSON.stringify(idle.total));
  } finally {
    await app.done();
  }
}

async function churnRun(side) {
  const app = new Instance(side, freshDir(side, "churn"));
  const rounds = [];
  try {
    await app.launch();
    await app.pageState("id=seed", 30_000, (s) => s.fcp);
    await sleep(10_000);
    const measure = () => {
      const f = footprint(usage(app.pid));
      return { browserMB: f.kinds.browser, totalMB: f.totalMB, processes: f.processes };
    };
    rounds.push(measure());
    for (let round = 0; round < 5; round++) {
      await openTabs(app, round * 10, round * 10 + 10);
      if (native) await keepSeedTab(app);
      else await app.run(`const s = ac.store.getState(); const w = ${WINDOW}; const keep = s.windows[w].tabIds.find((id) => s.tabs[id].url.includes("id=seed"));
        ac.store.getState().activate(keep); for (const id of s.windows[w].tabIds) if (id !== keep) ac.store.getState().closeTab(id); return true;`);
      await sleep(15_000);
      rounds.push(measure());
    }
    side.results.churn = rounds;
    log(`${side.tag}churn:`, JSON.stringify(rounds.map((r) => Math.round(r.browserMB))));
  } finally {
    await app.done();
  }
}

async function sampleRun(side) {
  const app = new Instance(side, freshDir(side, "sample"));
  const dir = join(side.dir, "samples");
  mkdirSync(dir, { recursive: true });
  try {
    await app.launch();
    await app.pageState("id=seed", 30_000, (s) => s.fcp);
    await openTabs(app, 1, 20);
    await sleep(15_000);
    if (!native) await app.run(`ac.pause(40000); return true;`);
    execFileSync("sample", [String(app.pid), "10", "-mayDie", "-file", join(dir, "idle.txt")], { stdio: "ignore" });
    const tabs = await tabIds(app);
    const sampler = spawn("sample", [String(app.pid), "12", "-mayDie", "-file", join(dir, "switch-scroll.txt")], { stdio: "ignore" });
    const end = Date.now() + 11_000;
    for (let k = 0; Date.now() < end; k++) {
      const [id, url, window] = tabs[(k * 7 + 3) % tabs.length];
      if (native) await app.command("activate", { window, tab: id });
      else await app.run(`ac.actions.switchToTab(${JSON.stringify(id)}); return true;`);
      const target = await app.cdp.find(url.match(/id=\w+/)[0]);
      if (target) for (let n = 0; n < 6; n++) await app.cdp.send(target, "Input.dispatchMouseEvent", { type: "mouseWheel", x: 400, y: 300, deltaX: 0, deltaY: 120 });
      await sleep(150);
    }
    await new Promise((ok) => sampler.on("exit", ok));
    side.results.sample.push({ idle: summarizeSample(join(dir, "idle.txt")), active: summarizeSample(join(dir, "switch-scroll.txt")) });
    log(`${side.tag}samples in`, dir);
  } finally {
    await app.done();
  }
}

function summarizeSample(file) {
  const text = readFileSync(file, "utf8");
  const thread = text.split(/\n(?=    \d+ Thread_)/).find((t) => /com\.apple\.main-thread|DispatchQueue_1:/.test(t.split("\n")[0])) ?? "";
  const total = +(thread.match(/^\s+(\d+) Thread_/)?.[1] ?? 0);
  const idleWait = [...thread.matchAll(/^\s*[+!:| ]*(\d+) mach_msg2_trap/gm)].reduce((n, m) => n + +m[1], 0);
  const count = (re) => [...thread.matchAll(new RegExp(`^\\s*[+!:| ]*(\\d+) [^\\n]*${re}`, "gm"))].reduce((n, m) => Math.max(n, +m[1]), 0);
  return {
    samples: total,
    waiting: idleWait,
    busy: total - idleWait,
    engineWork: count("CefDoMessageLoopWork|MessagePumpCFRunLoopBase::RunWorkSource"),
    metalDraw: count("MTKView draw|\\bdraw\\(in:"),
    caCommit: count("CA::Transaction::commit"),
    rnLayout: count("RCTUIManager|YGNodeCalculateLayout"),
    hermes: count("hermes::vm::"),
  };
}

function summary(res) {
  const rows = [];
  const add = (name, xs, unit, digits = 0) => {
    const v = xs.filter(Number.isFinite);
    rows.push({ name, median: median(v), min: Math.min(...v), max: Math.max(...v), n: v.length, unit, digits });
  };
  add("launch → window shown", res.launch.map((r) => r.window), "ms");
  add("launch → window shown with its content", res.launch.map((r) => r.withContent), "ms");
  if (res.meta?.commandChannel !== "native") add("launch → JS running", res.launch.map((r) => r.js), "ms");
  if (res.launch.some((r) => Number.isFinite(r.nativeChromeCommit)))
    add("launch → native chrome CA commit", res.launch.map((r) => r.nativeChromeCommit), "ms");
  if (res.launch.some((r) => r.nativeWork?.launchWork)) {
    add("launch optional chunks executed at settlement", res.launch.map((r) => r.nativeWorkSettled?.launchWork?.executed), "chunks");
    add("launch optional chunks pending at settlement", res.launch.map((r) => r.nativeWorkSettled?.launchWork?.pending), "chunks");
  }
  rows.push(framedRow("launch → first page painted", res.launch, (r) => r.firstPaint, "ms"));
  rows.push(framedRow("launch → first page's first frame", res.launch, (r) => r.firstFrame, "ms"));
  const S = res.session;
  for (const t of ["tabs1", "tabs20"]) {
    add(`idle CPU, ${t.slice(4)} tab(s) (all processes)`, S.map((r) => r.idle[t]?.total.cpu), "%", 2);
    add(`idle wakeups/s, ${t.slice(4)} tab(s) (all processes)`, S.map((r) => r.idle[t]?.total.wakeups), "/s", 1);
    add(`idle CPU, ${t.slice(4)} tab(s) (browser process)`, S.map((r) => r.idle[t]?.kinds.browser?.cpu), "%", 2);
    add(`idle wakeups/s, ${t.slice(4)} tab(s) (browser process)`, S.map((r) => r.idle[t]?.kinds.browser?.wakeups), "/s", 1);
    add(`idle wakeups/s, ${t.slice(4)} tab(s) (GPU process)`, S.map((r) => r.idle[t]?.kinds["gpu-process"]?.wakeups), "/s", 1);
    add(`idle wakeups/s, ${t.slice(4)} tab(s) (renderers)`, S.map((r) => r.idle[t]?.kinds.renderer?.wakeups), "/s", 1);
  }
  for (const m of ["tabs1", "tabs10", "tabs20", "closed"]) add(`memory (phys_footprint), ${m === "closed" ? "after closing back to 1 tab" : m.slice(4) + " tab(s)"}`, S.map((r) => r.memory[m]?.totalMB), "MB");
  for (const m of ["tabs1", "closed"]) {
    const label = m === "closed" ? "after closing back to 1 tab" : "1 tab";
    add(`memory, all but the GPU process, ${label}`, S.map((r) => r.memory[m] && r.memory[m].totalMB - (r.memory[m].kinds["gpu-process"] ?? 0)), "MB");
    add(`memory, GPU process, ${label}`, S.map((r) => r.memory[m]?.kinds["gpu-process"]), "MB");
  }
  add("memory, browser process, 20 tabs", S.map((r) => r.memory.tabs20?.kinds.browser), "MB");
  add("memory, browser process, after closing", S.map((r) => r.memory.closed?.kinds.browser), "MB");
  if (S.some((r) => r.rss)) {
    add("idle RSS (30 s, one tab), browser", S.map((r) => r.rss?.kinds.browser), "MiB", 1);
    add("idle RSS (30 s, one tab), helpers", S.map((r) => r.rss && r.rss.totalMB - (r.rss.kinds.browser ?? 0)), "MiB", 1);
    add("idle RSS (30 s, one tab), extension processes", S.map((r) => r.rss?.kinds.extension), "MiB", 1);
    add("idle RSS (30 s, one tab), total", S.map((r) => r.rss?.totalMB), "MiB", 1);
  }
  const M = res.memslope ?? [];
  if (M.length) {
    add("memory per window, slope (all processes)", M.map((r) => r.slopeTotalMB), "MB", 1);
    add("memory per window, slope (browser process)", M.map((r) => r.slopeBrowserMB), "MB", 1);
    for (let k = 1; k < Math.max(...M.map((r) => r.points.length)); k++) {
      add(`memory, window ${k} added (Δ all processes)`, M.map((r) => r.points[k] && r.points[k].totalMB - r.points[k - 1].totalMB), "MB", 1);
      add(`memory, window ${k} added (Δ browser process)`, M.map((r) => r.points[k] && r.points[k].browserMB - r.points[k - 1].browserMB), "MB", 1);
    }
  }
  const used = (r, k) => {
    const windows = [r.idle.tabs1, r.idle.tabs20].filter(Boolean);
    return windows.length ? windows.reduce((n, w) => n + (w.input?.[k] ?? NaN), 0) : NaN;
  };
  add("idle windows: someone used the Mac (s, per run)", S.map((r) => used(r, "inputSecs")), "s", 2);
  add("idle windows: …with the pointer moving over the window (s, per run)", S.map((r) => used(r, "overWindowSecs")), "s", 2);
  add("after an idle minute: command answered (App Nap check)", S.map((r) => r.idle.tabs1?.afterIdle?.commandMs), "ms");
  const timedSwitches = (r) => !r.parts || r.parts.includes("switch") || r.parts.includes("newtab");
  add("samples left out: page couldn't paint (switch + new tab, per run)", S.map((r) => r.throttled && timedSwitches(r) ? r.throttled.tabSwitch + r.throttled.newTab : NaN), "");
  const switched = S.filter((r) => r.tabSwitch.length);
  const opened = S.filter((r) => r.newTab.length);
  rows.push(framedRow("tab switch → shown (median of 16 per run)", switched, (r) => median(r.tabSwitch), "ms"));
  rows.push(framedRow("new tab → first paint (median of 5 per run)", opened, (r) => median(r.newTab), "ms"));
  rows.push(framedRow("new tab → its page's first frame (median of 5 per run)", opened, (r) => median(r.newTabFrame ?? []), "ms"));
  add("tab switch → visible, no frame needed (informational; median of 16 per run)", switched.map((r) => median(r.tabVisible ?? [])), "ms");
  add("new tab → DOM ready, no frame needed (informational; median of 5 per run)", opened.map((r) => median(r.newTabDom ?? [])), "ms");
  const W = [...S, ...(res.windows ?? [])];
  add("new window → on screen (median per run)", W.map((r) => median(r.newWindow.map((w) => w.window))), "ms");
  add("new window → on screen with its content (median per run)", W.map((r) => median(r.newWindow.map((w) => w.withContent))), "ms");
  if (res.windows?.length)
    add("standalone new window → on screen (median per run)", res.windows.map((r) => median(r.newWindow.map((w) => w.window))), "ms");
  if (S.some((r) => r.newWindow.length))
    rows.push(framedRow("session new window → first paint (median per run)", S.filter((r) => r.newWindow.length), (r) => median(r.newWindow.map((w) => w.firstPaint)), "ms"));
  const windowed = W.filter((r) => r.newWindow.length);
  rows.push(framedRow("new window → first paint (median per run)", windowed, (r) => median(r.newWindow.map((w) => w.firstPaint)), "ms"));
  rows.push(framedRow("new window → its page's first frame (median per run)", windowed, (r) => median(r.newWindow.map((w) => w.firstFrame)), "ms"));
  if (res.navigation?.length) {
    rows.push(framedRow("navigation → first paint (median per run)", res.navigation, (r) => median(r.paint), "ms"));
    rows.push(framedRow("navigation → first frame (median per run)", res.navigation, (r) => median(r.frame), "ms"));
    add("navigation → DOM ready (median per run)", res.navigation.map((r) => median(r.dom)), "ms");
  }
  const J = res.journeys ?? [];
  const pooledFrom = (runs, name, get, leftOut = 0) => {
    const v = runs.flatMap((r) => get(r)).filter(Number.isFinite).sort((a, b) => a - b);
    if (!v.length) return;
    rows.push({ name, median: median(v), p75: v[Math.min(v.length - 1, Math.ceil(v.length * 0.75) - 1)], p95: v[Math.min(v.length - 1, Math.floor(v.length * 0.95))], p99: v[Math.min(v.length - 1, Math.floor(v.length * 0.99))], min: v[0], max: v.at(-1), n: v.length, unit: "ms", digits: 0, ...(leftOut ? { leftOut } : {}) });
  };
  const pooled = (name, get) => pooledFrom(J, name, get);
  const pooledFramed = (name, get) => {
    const lit = J.filter((r) => !darkRun(r));
    if (lit.length) return pooledFrom(lit, name, get, J.length - lit.length);
    if (J.some((r) => get(r).some(Number.isFinite))) rows.push({ name, median: NaN, min: NaN, max: NaN, n: 0, unit: "ms", digits: 0, pending: SCREEN_LOCKED_PENDING });
  };
  const of = (kind, field) => (r) => r[kind].map((x) => x[field]);
  pooled("J2 ⌘T key → JS has the new tab", of("j2", "js"));
  pooled("J2 ⌘T key → native store has the new tab", of("j2", "nativeStore"));
  pooled("J2 ⌘T key → its command bar committed", of("j2", "commit"));
  pooled("J2 ⌘T key → that commit on screen", of("j2", "shown"));
  pooled("J2 ⌘T key → bar focused and on screen (typeable)", of("j2", "typeable"));
  pooledFramed("J2 keystroke → its suggestions on screen", of("j2", "suggest"));
  pooled("J2 the app's own ⌘T → typeable (its t0 is the event's timestamp)", of("j2", "appTypeable"));
  pooled("J2 the app's t0 minus the key's timestamp (should be 0)", of("j2", "t0Skew"));
  pooled("J2 acperf hands ⌘T over → the event's timestamp (not in the rows)", of("j2", "postGap"));
  pooled("J2 ⌘T key made → the app's event loop saw it", of("j2", "delivery"));
  pooled("J2 keystroke made → the app's event loop saw it", of("j2", "suggestDelivery"));
  for (const [kind, from] of [["j4new", "new tab's bar (⌘T)"], ["j4page", "page's panel (⌘L)"]]) {
    pooled(`J4 ${from}: Enter → engine asked to load (our side)`, of(kind, "request"));
    pooled(`J4 ${from}: Enter → Chrome started the navigation`, of(kind, "start"));
    pooled(`J4 ${from}: Enter → document committed`, of(kind, "commit"));
    pooledFramed(`J4 ${from}: Enter → first contentful paint (the app's mark)`, of(kind, "fcp"));
    pooledFramed(`J4 ${from}: Enter → first contentful paint (the page's own, CDP)`, of(kind, "pageFcp"));
    pooledFramed(`J4 ${from}: request → first contentful paint (engine and network)`, of(kind, "engine"));
    pooled(`J4 ${from}: Enter made → the app's event loop saw it`, of(kind, "delivery"));
  }
  if (J.length) {
    for (const kind of ["j2", "j4new", "j4page"]) {
      const lost = J.reduce((n, r) => n + r.lost[kind].length, 0);
      const kept = J.reduce((n, r) => n + r[kind].length, 0);
      if (lost || kept) rows.push({ name: `journeys ${kind}: iterations lost (no bar, panel, page or sample)`, median: lost, min: lost, max: lost, n: lost + kept, unit: "", digits: 0 });
    }
    const loads = J.flatMap((r) => r.load ?? []);
    if (loads.length) rows.push({ name: "journeys: 1-minute load average at each run's start and end", median: median(loads), min: Math.min(...loads), max: Math.max(...loads), n: loads.length, unit: "", digits: 0 });
  }
  rows.push(...frameRows(res));
  return rows;
}

function printTable(rows, other, names = ["Before", "After"]) {
  const fmt = (r) =>
    r?.pending ? r.pending : Number.isFinite(r?.median) ? `${r.median.toFixed(r.digits)} ${r.unit}${r.p75 === undefined ? "" : `, p75 ${r.p75.toFixed(r.digits)}, p95 ${r.p95.toFixed(r.digits)}, p99 ${r.p99.toFixed(r.digits)}`} (${r.min.toFixed(r.digits)}–${r.max.toFixed(r.digits)}, n=${r.n}${r.leftOut ? `; ${r.leftOut} locked run(s) left out` : ""})` : "—";
  const lines = other
    ? [`| Metric | ${names[0]} | ${names[1]} |`, "|---|---|---|", ...rows.map((r) => `| ${r.name} | ${fmt(other.find((o) => o.name === r.name))} | ${fmt(r)} |`)]
    : ["| Metric | Median (min–max, runs) |", "|---|---|", ...rows.map((r) => `| ${r.name} | ${fmt(r)} |`)];
  console.log(lines.join("\n"));
}

if (opt.report) {
  const other = opt.compare ? summary(JSON.parse(readFileSync(opt.compare, "utf8"))) : null;
  printTable(summary(JSON.parse(readFileSync(opt.report, "utf8"))), other);
  process.exit(0);
}
const fail = (message) => {
  console.error(message);
  process.exit(64);
};
if (!opt.app) fail("usage: native-bench.mjs --app <Solara.app> [--control <app>] [--out dir] [--only phases] … (--help)");
const JOURNEY_PHASES = ["newtabkey", "navigate"];
const FRAME_PHASES = ["frames", "framecounts"];
const PHASES = ["launch", "session", ...SESSION_PARTS, ...JOURNEY_PHASES, ...FRAME_PHASES, "windows", "memslope", "throttle", "churn", "sample", "prepare", "prepare-fixture"];
const only = new Set(opt.only.split(",").map((p) => p.trim()).filter(Boolean));
for (const p of only) if (!PHASES.includes(p)) fail(`--only: no phase "${p}"; phases: ${PHASES.join(", ")}`);
if (only.has("frames") || only.has("framecounts")) opt.seed ??= "big";
if (opt.seed && opt.seed !== "big") fail(`--seed: only "big" exists, got "${opt.seed}"`);
if (opt["fresh-copy"] && ![...only].every((p) => p === "launch" || p === "prepare")) fail("--fresh-copy works with --only launch");
if (opt["trace-startup"] && ![...only].every((p) => p === "launch")) fail("--trace-startup works with --only launch");
if (opt.seed && ![...only].every((p) => p === "launch" || p === "prepare" || p === "prepare-fixture" || p === "memslope" || JOURNEY_PHASES.includes(p) || FRAME_PHASES.includes(p))) fail("--seed big works with launch, prepare-fixture, frames, framecounts and memslope; journeys use --fixture-template");
if (only.has("prepare-fixture") && (only.size !== 1 || opt.control || opt.seed !== "big" || !opt["fixture-out"] || opt["fixture-template"])) fail("prepare-fixture requires --only prepare-fixture --seed big --fixture-out <new dir>, without --control or --fixture-template");
if (opt["fixture-out"] && (!only.has("prepare-fixture") || existsSync(resolve(opt["fixture-out"])))) fail("--fixture-out must be a new directory used with --only prepare-fixture");
if (opt.seed && [...only].some((phase) => JOURNEY_PHASES.includes(phase))) fail("--seed big repeats legacy import; use --only prepare-fixture --fixture-out first, then --fixture-template for journeys");
if (opt["fixture-template"] && (opt.seed || ![...only].every((phase) => JOURNEY_PHASES.includes(phase)))) fail("--fixture-template is for newtabkey,navigate; omit --seed");
if (opt["fixture-template"] || only.has("prepare-fixture")) {
  if (!Number.isInteger(+opt["page-port"]) || +opt["page-port"] < 1 || +opt["page-port"] > 65535) fail("migrated fixtures require a fixed integer --page-port in 1...65535");
  for (const name of opt.control ? ["source-mode", "control-source-mode"] : ["source-mode"]) if (!["js-feed", "native-store"].includes(opt[name])) fail(`--${name} must explicitly name js-feed or native-store`);
}
if (only.has("newtabkey") || only.has("navigate")) {
  for (const name of ["runs", "journey-n"]) if (!Number.isSafeInteger(+opt[name]) || +opt[name] < 1) fail(`--${name} requires a positive integer`);
}
if (only.has("newtabkey") || opt["fixture-template"] || only.has("prepare-fixture")) {
  if ([...opt.env, ...opt["candidate-env"], ...opt["control-env"]].some((entry) => entry.startsWith("AC_BENCH_OMNIBOX=") && entry !== "AC_BENCH_OMNIBOX=1")) fail("correlated omnibox timing requires AC_BENCH_OMNIBOX=1");
  opt.env.push("AC_BENCH_OMNIBOX=1");
}
if (native) {
  const legacyOnly = ["newtabkey", "frames", "framecounts", "prepare-fixture"];
  if (legacyOnly.some((phase) => only.has(phase)) || opt["fixture-template"])
    fail("React Native instrumentation phases require --react-native (or a benchmark bundle)");
}
if (opt["layout-trace"]) opt.env.push("SOLARA_LAYOUT_TRACE=1");
if (!(+opt["mem-windows"] >= 1)) fail(`--mem-windows wants a count, got "${opt["mem-windows"]}"`);
for (const e of [...opt.env, ...opt["candidate-env"], ...opt["control-env"]]) if (!/^[A-Za-z_]\w*=/.test(e)) fail(`--env wants K=V, got "${e}"`);
if (!(+opt.hold >= 0)) fail(`--hold wants seconds, got "${opt.hold}"`);
if (opt.control && opt.compare) log("--compare is ignored with --control: the control is the before column");

const labelOf = (app) => basename(dirname(dirname(resolve(app))));
function makeSide(app, label, role) {
  const dir = join(opt.out, label);
  mkdirSync(dir, { recursive: true });
  return { role, label, sourceMode: role === "control" ? opt["control-source-mode"] : opt["source-mode"], tag: "", src: resolve(app), dir, template: join(dir, "template"), app: null, bundle: null,
    env: role === "control" ? opt["control-env"] : opt["candidate-env"],
    results: { meta: { stallRevision: 1 }, stalls: [], launch: [], session: [], windows: [], memslope: [], journeys: [], navigation: [], frames: [], throttle: [], sample: [] } };
}
const candidate = makeSide(opt.app, opt.label ?? labelOf(opt.app), "candidate");
let control = null;
if (opt.control) {
  let label = opt["control-label"] ?? labelOf(opt.control);
  if (label === candidate.label) label += "-control";
  control = makeSide(opt.control, label, "control");
  candidate.tag = `${candidate.label} `;
  control.tag = `${control.label} `;
}
const sides = control ? [candidate, control] : [candidate];

class FatalError extends Error {}

async function interleaved(n, fn) {
  for (let i = 0; i < n; i++)
    for (const side of !control ? sides : i % 2 ? [candidate, control] : [control, candidate]) {
      try {
        await fn(side, i);
      } catch (error) {
        if (stopping || error instanceof FatalError || /Native API skew|a bench instance is still running/.test(String(error?.message ?? error))) throw error;
        log(`${side.tag}run ${i} failed: ${String(error?.message ?? error).slice(0, 300)}`);
        (side.results.errors ??= []).push({ run: i, phase: fn.name || "run", error: String(error?.message ?? error), at: new Date().toISOString() });
      }
      writeFileSync(join(side.dir, "results.json"), JSON.stringify(side.results, null, 1));
    }
}

let cleanupPromise;
const cleanup = () => {
  stopping = true;
  cleanupPromise ??= (async () => {
    const errors = [];
    for (const app of [...live]) {
      try { await app.quit(); } catch (error) { errors.push(error); }
    }
    server?.close();
    if (errors.length) throw new AggregateError(errors, "could not quit every bench instance");
  })();
  return cleanupPromise;
};
let signalExit;
const stop = (reason, code) => {
  signalExit ??= (async () => {
    log(reason);
    try {
      await cleanup();
    } catch (error) {
      log(error);
      process.exit(1);
      return;
    }
    process.exit(code);
  })();
};
for (const [signal, code] of [["SIGINT", 130], ["SIGTERM", 143]]) process.on(signal, () => stop(`${signal}: quitting the instance`, code));
process.on("uncaughtException", (error) => stop(error, 1));
process.on("unhandledRejection", (error) => stop(error, 1));

try {
  server = await startServer();
  for (const side of sides) {
    if (opt.prepared) {
      const from = checkPrepared(side.src);
      side.app = side.src;
      if ((from.channel === "native") !== native) throw new Error("prepared copy uses a different command channel");
      side.bundle = from.bundle ?? null;
      side.results.meta.preparedFrom = from;
    } else {
      const own = side === control ? opt["control-bundle"] : opt.bundle;
      side.bundle = native ? null : own ? resolve(own) : side === control ? candidate.bundle : buildBundle(join(side.dir, "bundle"));
      side.app = prepareApp(side.src, join(side.dir, "app"), side.bundle);
    }
    const other = sides.find((s) => s !== side);
    Object.assign(side.results.meta, { app: side.src, bundle: side.bundle, commandChannel: native ? "native" : "react-native", label: side.label, date: new Date().toISOString(),
      runs: +opt.runs, idleSecs: +opt.idle, only: [...only], env: opt.env, sideEnv: side.env, layoutTrace: !!opt["layout-trace"], seed: opt.seed ?? null, freshCopy: !!opt["fresh-copy"], ...(other ? { role: side.role, interleavedWith: other.label } : {}) });
  }
  if (only.has("prepare")) {
    for (const side of sides) console.log(`prepared ${side.app} (rerun with --app ${side.app} --prepared)`);
    process.exit(0);
  }
  if (!native && (only.has("newtabkey") || only.has("navigate"))) {
    await uiGateLaunching(sides[0].app);
    log("holding the uitest lock for the whole run: J2 and J4 post real keys, so no other agent's UI test runs alongside them");
  }
  for (const side of sides) await makeTemplate(side);
  if (sides.length > 1) shareBlockerStorage(sides);
  if (only.has("prepare-fixture")) {
    await prepareFixture(candidate);
    process.exitCode = 0;
  } else {
    if (only.has("launch")) await interleaved(+opt["launch-runs"], launchRun);
    const parts = new Set(SESSION_PARTS.filter((p) => only.has("session") || only.has(p)));
    if (parts.size) await interleaved(+opt.runs, (side, i) => sessionRun(side, i, parts));
    const framesCtx = { Instance, freshDir, acperf, sleep, log, WINDOW, base, opt, toolDir, loadavg, out: opt.out };
    if (only.has("frames")) await interleaved(+opt.runs, (side, i) => framesRun(framesCtx, side, i, { counts: false }));
    if (only.has("framecounts")) await interleaved(+opt.runs, (side, i) => framesRun(framesCtx, side, i, { counts: true }));
    const journeys = new Set(JOURNEY_PHASES.filter((p) => only.has(p)));
    if (native && only.has("navigate")) await interleaved(+opt.runs, navigationRun);
    if (!native && journeys.size) await interleaved(+opt.runs, (side, i) => journeyRun(side, i, journeys));
    if (only.has("windows")) await interleaved(+opt.runs, windowsRun);
    if (only.has("memslope")) await interleaved(+opt.runs, memSlopeRun);
    if (only.has("throttle")) await interleaved(1, throttleRun);
    if (only.has("churn")) await interleaved(1, churnRun);
    if (only.has("sample")) await interleaved(1, sampleRun);
    for (const side of sides) writeFileSync(join(side.dir, "results.json"), JSON.stringify(side.results, null, 1));
    const rows = summary(candidate.results);
    if (control) printTable(rows, summary(control.results), [`${control.label} (control)`, candidate.label]);
    else printTable(rows, opt.compare ? summary(JSON.parse(readFileSync(opt.compare, "utf8"))) : null);
    for (const { results, tag } of sides) {
      if (results.throttle.length) console.log(`\n${tag}Hidden tabs:`, JSON.stringify(results.throttle[0].tabs));
      if (results.churn) console.log(`\n${tag}Browser process after each open/close-10-tabs round (MB):`, results.churn.map((r) => Math.round(r.browserMB)).join(" → "));
      if (results.sample.length) console.log(`${tag}Main thread samples:`, JSON.stringify(results.sample[0]));
    }
    if (sides.some((x) => x.results.frames.length)) console.log(`\n${frameTable(Object.fromEntries(sides.map((x) => [x.label, x.results])))}`);
    if (opt["frames-stalls"]) for (const side of sides) console.log(`\n${stallTable(side.results, `Run-loop iterations by length, ${side.label}:`)}`);
    if (control) console.log(`\nresults: ${join(candidate.dir, "results.json")}, ${join(control.dir, "results.json")}`);
    const failedRuns = sides.reduce((n, x) => n + (x.results.errors?.length ?? 0), 0);
    if (failedRuns) {
      console.error(`${failedRuns} run(s) failed (see "errors" in results.json); exiting 3`);
      process.exitCode = 3;
    }
  }
} finally {
  await cleanup();
}
