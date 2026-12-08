#!/usr/bin/env node

import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { identity } from "../../../../scripts/lib/identity.mjs";
import { NATIVE_WORK_REVISION, nativeWorkCounts } from "./native-work.mjs";

const here = dirname(fileURLToPath(import.meta.url));
const appDir = process.env.RATCHET_APP_DIR ? resolve(process.env.RATCHET_APP_DIR) : resolve(here, "../..");
const repo = resolve(appDir, "../..");
const ceilingsFile = join(here, "ratchet.json");

export const JOURNEYS = ["startup", "launch", "idle", "typing", "switchTabs", "scroll", "hover", "pageLoad", "openClose"];
const OPTIONS = '{"seconds":5}';

const EXACT_SHARE = 1;
const NOISY_SPREAD = 0.3;
const NOISY_MARGIN = 0.1;
const INSTR_TOLERANCE = 0.04;
const NAMED_ROOM = 2;
const MIN_RUNS = 6;

const POINTER_SCENARIOS = new Set(["hover"]);
const COUNTERS = ["renders", "mounts", "storeUpdates", "storeKeys", "listenerCalls", "tasks", "timers", "writes", "writeBytes", "commitTasks"];
const FAN_OUT = ["subNotified", "selectorCalls"];
const SCALARS = ["commits", "hostUpdates"];
const TOTALS = new Set([...COUNTERS, ...SCALARS, ...FAN_OUT, "firstCommitMounts"]);
const STALL_SCENARIOS = new Set([...JOURNEYS, "idleLate", "profileSwipe", "storeUpdate", "persistence"]);
const validStalls = (s) => s?.status === "ok" && Number.isSafeInteger(s.count) && s.count >= 0 && Number.isFinite(s.totalMs) && s.totalMs >= 0 && (s.count === 0 ? s.totalMs === 0 : s.totalMs > s.count * 8);
const isStallKey = (key) => /\.stall(Count|Ms)$/.test(key);

const add = (into, key, value) => {
  into[key] = (into[key] ?? 0) + value;
};

function flattenStats(into, prefix, stats) {
  if (!stats) return;
  for (const k of SCALARS) if (typeof stats[k] === "number") add(into, `${prefix}.${k}`, stats[k]);
  for (const k of COUNTERS) {
    const counter = stats[k];
    if (!counter) continue;
    let total = 0;
    for (const [name, value] of Object.entries(counter)) {
      if (name.includes("pollDevEval")) continue;
      add(into, `${prefix}.${k}.${name}`, value);
      total += value;
    }
    add(into, `${prefix}.${k}`, total);
  }
  for (const k of FAN_OUT) {
    const counter = stats[k];
    if (counter) add(into, `${prefix}.${k}`, Object.values(counter).reduce((a, b) => a + (typeof b === "number" ? b : 0), 0));
  }
}

export function flatten(result, prefix = "") {
  const out = {};
  const ran = new Set();
  const one = (scenario, stats) => {
    ran.add(prefix + scenario);
    flattenStats(out, prefix + scenario, stats);
  };
  const lockedOut = (name) => POINTER_SCENARIOS.has(name) && !!result.screenLocked?.includes(name);
  for (const name of ["launch", "typing", "switchTabs", "scroll", "hover", "storeUpdate", "idle"]) if (result[name]?.stats && !lockedOut(name)) one(name, result[name].stats);
  if (result.launch?.firstCommitMounts) {
    let total = 0;
    for (const [name, value] of Object.entries(result.launch.firstCommitMounts)) {
      out[`${prefix}launch.firstCommitMounts.${name}`] = value;
      total += value;
    }
    out[`${prefix}launch.firstCommitMounts`] = total;
  }
  for (const [name, stalls] of Object.entries(result.stalls ?? {})) {
    if (!STALL_SCENARIOS.has(name) || !result[name] || !validStalls(stalls) || result.screenLocked?.includes(name)) continue;
    out[`${prefix}${name}.stallCount`] = stalls.count;
    out[`${prefix}${name}.stallMs`] = stalls.totalMs;
  }
  if (prefix) return { counts: out, ran };
  if (result.openClose) {
    ran.add("openClose");
    flattenStats(out, "open", result.openClose.openStats);
    flattenStats(out, "close", result.openClose.closeStats);
  }
  if (result.pageLoad?.runs) {
    ran.add("pageLoad");
    for (const run of result.pageLoad.runs) flattenStats(out, "pageLoad", run.stats);
  }
  if (result.profileSwipe?.runs) {
    ran.add("profileSwipe");
    for (const run of result.profileSwipe.runs) flattenStats(out, `profileSwipe.${run.command}`, run.stats);
  }
  return { counts: out, ran };
}

const scenarioOf = (key) => {
  const [head, second] = key.split(".");
  if (head === "small") return `small.${second}`;
  return head === "open" || head === "close" ? "openClose" : head;
};
const isTotal = (key) => {
  const parts = key.replace(/^small\./, "").split(".");
  return TOTALS.has(parts.at(-1)) && parts.length === (key.includes("profileSwipe.") ? 3 : 2);
};

const readJson = (file) => JSON.parse(readFileSync(file, "utf8"));

export function collectNativeWork(reports) {
  const samples = [];
  const names = new Set([...JOURNEYS, "idleLate", "profileSwipe", "storeUpdate", "persistence"]);
  for (const report of reports) {
    if (report.nativeWorkRevision === undefined) continue;
    if (report.nativeWorkRevision !== NATIVE_WORK_REVISION || report.nativeWorkWindow !== "outerScenario") throw new Error("native work: incompatible report revision or measurement window");
    for (const [run, result] of report.results.entries()) {
      for (const name of names) {
        if (!result[name]) continue;
        samples.push({ seed: report.seed ?? "big", run, scenario: name, counts: nativeWorkCounts(result[name].nativeWork) });
      }
    }
  }
  return samples;
}

function collectStalls(reports) {
  const values = {};
  const pending = [];
  const ran = new Set();
  const samples = {};
  for (const seed of ["big", "small"]) {
    const results = reports.filter((r) => (r.seed ?? "big") === seed).flatMap((r) => r.results);
    const prefix = seed === "small" ? "small." : "";
    const names = new Set(results.flatMap((r) => [...STALL_SCENARIOS].filter((name) => r[name])));
    for (const name of names) {
      const scenario = `${prefix}${name}`;
      ran.add(scenario);
      const bad = results.find((r) => !r[name] || !validStalls(r.stalls?.[name]) || r.screenLocked?.includes(name));
      if (bad) {
        pending.push(`pending: stalls ${scenario} (${bad.stalls?.[name]?.reason ?? "missing, invalid or locked-screen telemetry"})`);
        continue;
      }
      samples[scenario] = results.length;
      values[`${scenario}.stallCount`] = results.map((r) => r.stalls[name].count);
      values[`${scenario}.stallMs`] = results.map((r) => r.stalls[name].totalMs);
    }
  }
  return { values, pending, ran, samples };
}

function collect(reports) {
  const values = {};
  const ran = new Set();
  let runs = 0;
  for (const seed of ["big", "small"]) {
    const group = reports.filter((r) => (r.seed ?? "big") === seed);
    if (!group.length) continue;
    const prefix = seed === "small" ? "small." : "";
    const flat = group.flatMap((r) => r.results.map((x) => flatten(x, prefix)));
    const sharedRan = new Set(flat[0]?.ran);
    for (const r of flat) for (const s of [...sharedRan]) if (!r.ran.has(s)) sharedRan.delete(s);
    for (const s of sharedRan) ran.add(s);
    for (const key of new Set(flat.flatMap((r) => Object.keys(r.counts)))) values[key] = flat.map((r) => r.counts[key] ?? 0);
    if (seed === "big") runs = flat.length;
  }
  return { values, runs, ran };
}

const sorted = (xs) => [...xs].sort((a, b) => a - b);
const lowerMedian = (xs) => sorted(xs)[(xs.length - 1) >> 1];

function modeOf(xs) {
  const tally = new Map();
  for (const x of xs) tally.set(x, (tally.get(x) ?? 0) + 1);
  const [value, n] = [...tally.entries()].sort((a, b) => b[1] - a[1] || a[0] - b[0])[0];
  return { value, share: n / xs.length };
}

function readCeilings() {
  if (!existsSync(ceilingsFile)) throw new Error(`no ${ceilingsFile}: run \`ratchet.mjs init\` on js-bench reports of several runs`);
  return readJson(ceilingsFile);
}

function reportRevisions(reports) {
  const probe = new Set();
  let bench = "?";
  for (const r of reports) {
    for (const x of r.results) probe.add(x.probeRevision ?? "?");
    bench = r.benchRevision ?? "?";
  }
  return { probe: [...probe].join("+"), bench: String(bench) };
}

function judge(tier, ceilings, counts, ran) {
  const rows = [];
  for (const [key, ceiling] of Object.entries(ceilings)) {
    if (ran && !ran.has(scenarioOf(key))) continue;
    const value = counts[key] ?? 0;
    const limit = tier === "instr" ? Math.floor(ceiling * (1 + INSTR_TOLERANCE)) : tier === "exact" && !isTotal(key) ? ceiling + Math.max(NAMED_ROOM, Math.ceil(ceiling * 0.05)) : ceiling;
    rows.push({ tier, key, ceiling, value, kind: value > limit ? "over" : value < ceiling ? "under" : "same" });
  }
  return rows;
}

function table(rows) {
  const name = (r) => `${r.tier}: ${r.key}`;
  const w = Math.max(...rows.map((r) => name(r).length), 5);
  const line = (a, b, c, d) => `${a.padEnd(w)}  ${String(b).padStart(11)}  ${String(c).padStart(11)}  ${d}`;
  return [line("count", "ceiling", "now", ""), ...rows.map((r) => line(name(r), r.ceiling, r.value, `${r.value > r.ceiling ? "+" : ""}${r.value - r.ceiling}`))].join("\n");
}

function parseArgs(argv) {
  const positional = [];
  const flags = {};
  const multi = new Set(["micro"]);
  for (let i = 0; i < argv.length; i++) {
    if (argv[i].startsWith("--")) {
      const name = argv[i].slice(2);
      const value = argv[i + 1] === undefined || argv[i + 1].startsWith("--") ? "1" : argv[++i];
      if (multi.has(name)) (flags[name] ??= []).push(value);
      else flags[name] = value;
    } else positional.push(argv[i]);
  }
  return { positional, flags };
}

function evaluate(ceilings, { files = [], micro = null, instr = null }) {
  const rows = [];
  const notes = [];
  let ran = null;
  let counts = null;
  let runs = 0;
  let stallPending = false;
  if (files.length) {
    const reports = files.map(readJson);
    const native = collectNativeWork(reports);
    if (native.length) notes.push(`native work revision ${NATIVE_WORK_REVISION}: ${native.length} validated scenario samples (allocation baseline only; no eager-row ceilings)`);
    const rev = reportRevisions(reports);
    if (String(ceilings.revisions.probe) !== rev.probe || String(ceilings.revisions.bench) !== rev.bench)
      notes.push(`WARNING: ratchet.json is for probe revision ${ceilings.revisions.probe}, bench revision ${ceilings.revisions.bench}; this report has probe ${rev.probe}, bench ${rev.bench}. If a counter was redefined (not just added), the ceilings mean something else now: rebuild them with \`ratchet.mjs init\` on a fresh census.`);
    const results = reports.flatMap((r) => r.results);
    for (const name of POINTER_SCENARIOS) {
      const ranIt = results.filter((x) => x[name]);
      const locked = ranIt.filter((x) => x.screenLocked?.includes(name)).length;
      if (locked) notes.push(`pending: ${name} (the screen was locked during ${locked} of ${ranIt.length} runs, so the window shell's display link doesn't resolve the pointer; check it on an unlocked screen)`);
    }
    const c = collect(reports);
    ran = c.ran;
    runs = c.runs;
    counts = Object.fromEntries(Object.entries(c.values).map(([k, v]) => [k, lowerMedian(v)]));
    rows.push(...judge("exact", ceilings.exact, counts, ran), ...judge("noisy", ceilings.noisy, counts, ran));
    const stalls = collectStalls(reports);
    notes.push(...stalls.pending);
    stallPending = stalls.pending.length > 0;
    if (!stalls.ran.size) {
      notes.push("pending: stalls (no scenarios in the reports)");
      stallPending = true;
    }
    if (stalls.ran.size && ceilings.stallBaseline?.status !== "measured") {
      notes.push("pending: stalls baseline (no native census has commissioned these ceilings)");
      stallPending = true;
    }
    for (const scenario of stalls.ran) {
      for (const metric of ["stallCount", "stallMs"]) {
        const key = `${scenario}.${metric}`;
        const values = stalls.values[key];
        const ceiling = ceilings.stalls?.[key];
        if (!values) continue;
        if (!Number.isFinite(ceiling) || ceiling < 0) {
          notes.push(`pending: stalls ${scenario} (no ceiling for ${metric})`);
          stallPending = true;
          continue;
        }
        const value = lowerMedian(values);
        rows.push({ tier: "stalls", key, ceiling, value, kind: value > ceiling ? "over" : value < ceiling ? "under" : "same" });
      }
    }
  }
  if (micro) rows.push(...judge("micro", ceilings.micro, micro, null));
  if (instr !== null) rows.push(...judge("instr", ceilings.instr, { "micro.instrPerRound": instr }, null));
  return { rows, notes, ran, counts, runs, stallPending };
}

function printCheck({ rows, notes, ran, counts, runs, stallPending }, ceilings, { quiet = false } = {}) {
  const lines = [...notes];
  const over = rows.filter((r) => r.kind === "over");
  const under = rows.filter((r) => r.kind === "under");
  const tiers = ["exact", "noisy", "micro", "instr", "stalls"].map((t) => [t, rows.filter((r) => r.tier === t)]).filter(([, rs]) => rs.length);
  lines.push(`checked ${tiers.map(([t, rs]) => `${rs.length} ${t}`).join(", ")}${ran ? ` (${[...ran].join(", ")}; ${runs} run${runs === 1 ? "" : "s"})` : ""}: ${over.length} over, ${under.length} below their ceiling`);
  if (over.length) lines.push("", "OVER THE CEILING", table(over));
  if (under.length && !quiet) lines.push("", "below the ceiling (`ratchet.mjs lower` locks the exact ones in)", table(under.slice(0, 30)), under.length > 30 ? `… and ${under.length - 30} more` : "");
  if (counts && !quiet) {
    const known = new Set([...Object.keys(ceilings.exact), ...Object.keys(ceilings.noisy)]);
    const fresh = Object.entries(counts).filter(([k, v]) => !known.has(k) && !isStallKey(k) && v > 0 && ran.has(scenarioOf(k)) && !isTotal(k));
    const named = fresh.filter(([k]) => !/\.(storeKeys|listenerCalls)\./.test(k)).sort((a, b) => b[1] - a[1]).slice(0, 10);
    if (named.length) lines.push("", `${fresh.length} counts have no ceiling (a new component, task or timer, or one that wobbles); the biggest:`, ...named.map(([k, v]) => `  ${k}  ${v}`));
  }
  const failed = over.length > 0 || stallPending;
  lines.push("", failed ? "ratchet: FAIL" : "ratchet: ok");
  console.log(lines.join("\n"));
  return !failed;
}

function check(files, micro, instr) {
  const ceilings = readCeilings();
  return printCheck(evaluate(ceilings, { files, micro, instr }), ceilings);
}

const serialize = (c) => {
  const section = (o = {}) => (Object.keys(o).length ? `{\n${Object.keys(o).sort().map((k) => `    ${JSON.stringify(k)}: ${o[k]}`).join(",\n")}\n  }` : "{}");
  return `{\n  "about": ${JSON.stringify(c.about)},\n  "baseline": ${JSON.stringify(c.baseline)},\n  "revisions": ${JSON.stringify(c.revisions)},\n  "exact": ${section(c.exact)},\n  "noisy": ${section(c.noisy)},\n  "micro": ${section(c.micro)},\n  "instr": ${section(c.instr)},\n  "stallBaseline": ${JSON.stringify(c.stallBaseline)},\n  "stalls": ${section(c.stalls)}\n}`;
};

function lower(files, micro, instr) {
  const ceilings = readCeilings();
  const diff = [];
  const set = (tier, key, ceiling, value) => {
    ceilings[tier][key] = value;
    diff.push({ tier, key, ceiling, value });
  };
  if (files.length) {
    const reports = files.map(readJson);
    collectNativeWork(reports);
    const { values, ran } = collect(reports);
    for (const [key, ceiling] of Object.entries(ceilings.exact)) {
      if (!ran.has(scenarioOf(key))) continue;
      const worst = Math.max(...(values[key] ?? [0]));
      if (worst < ceiling) set("exact", key, ceiling, worst);
    }
    const stalls = collectStalls(reports);
    for (const [key, ceiling] of Object.entries(ceilings.stalls ?? {})) {
      const values = stalls.values[key];
      if (ceilings.stallBaseline?.status !== "measured" || !values || values.length < MIN_RUNS) continue;
      const worst = Math.ceil(Math.max(...values) * (1 + NOISY_MARGIN));
      if (worst < ceiling) set("stalls", key, ceiling, worst);
    }
  }
  if (micro) for (const [key, ceiling] of Object.entries(ceilings.micro)) if ((micro[key] ?? 0) < ceiling) set("micro", key, ceiling, micro[key] ?? 0);
  if (instr !== null) for (const [key, ceiling] of Object.entries(ceilings.instr)) if (instr < ceiling * (1 - INSTR_TOLERANCE)) set("instr", key, ceiling, instr);
  if (!diff.length) return console.log("nothing to lower");
  writeFileSync(ceilingsFile, `${serialize(ceilings)}\n`);
  console.log(table(diff));
  console.log(`\nlowered ${diff.length} ceilings in ${ceilingsFile}`);
}

function init(files, microRuns, instr, { adopt = false } = {}) {
  const reports = files.map(readJson);
  collectNativeWork(reports);
  const { values, runs, ran } = collect(reports);
  if (runs < MIN_RUNS) throw new Error(`init needs at least ${MIN_RUNS} runs to tell a steady count from a wobbling one; got ${runs}`);
  const measuredStalls = collectStalls(reports);
  if (measuredStalls.pending.length) throw new Error(measuredStalls.pending.join("\n"));
  for (const [scenario, n] of Object.entries(measuredStalls.samples)) if (n < MIN_RUNS) throw new Error(`stalls ${scenario} needs at least ${MIN_RUNS} complete runs; got ${n}`);
  const stalls = Object.fromEntries(Object.entries(measuredStalls.values).map(([key, v]) => [key, Math.ceil(Math.max(...v) * (1 + NOISY_MARGIN))]));
  const rev = reportRevisions(reports);
  const exact = {};
  const noisy = {};
  const dropped = [];
  for (const [key, v] of Object.entries(values)) {
    if (isStallKey(key) || !ran.has(scenarioOf(key))) continue;
    const max = Math.max(...v);
    if (max === 0 && !isTotal(key)) continue;
    const mode = modeOf(v);
    if (mode.share >= EXACT_SHARE) {
      if (mode.value > 0 || isTotal(key)) exact[key] = mode.value;
    } else if (isTotal(key) && (max - lowerMedian(v)) / max <= NOISY_SPREAD) noisy[key] = Math.ceil(max * (1 + NOISY_MARGIN));
    else if (isTotal(key)) dropped.push({ key, v });
  }
  const micro = {};
  if (microRuns.length) {
    const runsM = microRuns;
    for (const key of Object.keys(runsM[0])) {
      const vs = runsM.map((r) => r[key]);
      if (new Set(vs).size === 1) micro[key] = vs[0];
      else dropped.push({ key: `micro:${key}`, v: vs });
    }
  }
  const commit = spawnSync("git", ["-C", repo, "rev-parse", "--short", "HEAD"], { encoding: "utf8" }).stdout.trim();
  const ceilings = {
    about: "Ceilings for apps/browser/scripts/perf/ratchet.mjs (policy in its header and docs/perf/README.md). Lower them with `ratchet.mjs lower`; raise one only by hand, with the reason in the commit.",
    baseline: { commit, runs, scenarios: [...ran].sort(), when: new Date().toISOString().slice(0, 10) },
    revisions: { probe: rev.probe, bench: rev.bench },
    exact,
    noisy,
    micro,
    instr: instr === null ? {} : { "micro.instrPerRound": instr },
    stalls,
    stallBaseline: { status: measuredStalls.ran.size ? "measured" : "pending", runs: measuredStalls.samples, when: new Date().toISOString().slice(0, 10), commit },
  };
  if (adopt) return adoptCeilings(ceilings, dropped);
  writeFileSync(ceilingsFile, `${serialize(ceilings)}\n`);
  console.log(`wrote ${ceilingsFile}: ${Object.keys(exact).length} exact, ${Object.keys(noisy).length} noisy, ${Object.keys(micro).length} micro, ${Object.keys(ceilings.instr).length} instr, over ${runs} runs`);
  if (dropped.length) console.log(`not gated (totals whose median is more than ${NOISY_SPREAD * 100}% below their largest value):\n${dropped.map((d) => `  ${d.key}  [${d.v.join(", ")}]`).join("\n")}`);
}

function adoptCeilings(next, dropped) {
  const old = readCeilings();
  if (old.stallBaseline?.status !== "measured") {
    for (const key of Object.keys(old.stalls ?? {})) if (next.stalls[key] === undefined) throw new Error(`cannot commission stalls without a census for ${key}`);
  }
  const merged = { ...next, exact: {}, noisy: {}, micro: {}, instr: {}, stalls: {} };
  if (old.stallBaseline?.status === "measured") merged.stallBaseline = { ...next.stallBaseline, status: "measured", runs: { ...old.stallBaseline.runs, ...next.stallBaseline.runs } };
  const report = { added: [], lowered: [], higher: [] };
  for (const tier of ["exact", "noisy", "micro", "instr", "stalls"]) {
    for (const key of new Set([...Object.keys(old[tier] ?? {}), ...Object.keys(next[tier] ?? {})])) {
      const was = tier === "stalls" && old.stallBaseline?.status !== "measured" ? undefined : old[tier]?.[key];
      const now = next[tier][key];
      if (was === undefined) {
        merged[tier][key] = now;
        report.added.push({ tier, key, ceiling: null, value: now });
      } else if (now === undefined || now >= was) {
        merged[tier][key] = was;
        if (now !== undefined && now > was) report.higher.push({ tier, key, ceiling: was, value: now });
      } else {
        merged[tier][key] = now;
        report.lowered.push({ tier, key, ceiling: was, value: now });
      }
    }
  }
  for (const key of Object.keys(merged.exact)) delete merged.noisy[key];
  writeFileSync(ceilingsFile, `${serialize(merged)}\n`);
  const counts = (tier, rows) => rows.filter((r) => r.tier === tier).length;
  console.log(`adopted into ${ceilingsFile}: ${report.added.length} added (${["exact", "noisy", "micro", "instr", "stalls"].map((t) => `${counts(t, report.added)} ${t}`).join(", ")}), ${report.lowered.length} lowered, ${report.higher.length} kept above what the baseline measured`);
  if (report.lowered.length) console.log(`\nLOWERED\n${table(report.lowered)}`);
  if (report.higher.length) console.log(`\nHIGHER IN THE BASELINE (ceiling kept; a regression or a change to accept by hand)\n${table(report.higher.map((r) => ({ ...r })))}`);
}

function census(files) {
  const reports = files.map(readJson);
  for (const sample of collectNativeWork(reports)) console.log(`native ${sample.seed} ${sample.run} ${sample.scenario}: ${JSON.stringify(sample.counts)}`);
  const { values, runs, ran } = collect(reports);
  console.log(`${runs} runs; scenarios ${[...ran].join(", ")}`);
  const rows = Object.entries(values).map(([key, v]) => ({ key, v, min: Math.min(...v), max: Math.max(...v), mode: modeOf(v) }));
  const steady = rows.filter((r) => r.mode.share >= EXACT_SHARE && r.max > 0);
  const wobbly = rows.filter((r) => r.mode.share < EXACT_SHARE);
  const identical = steady.filter((r) => r.min === r.max).length;
  console.log(`${steady.length} steady counts (${identical} identical in every run), ${wobbly.length} wobbling\n`);
  const line = (r) => `  ${r.key.padEnd(58)} ${String(r.min).padStart(9)} – ${String(r.max).padEnd(9)} [${r.v.join(", ")}]`;
  console.log("GROUP TOTALS");
  for (const r of rows.filter((r) => isTotal(r.key)).sort((a, b) => a.key.localeCompare(b.key))) console.log(`${line(r)}${r.mode.share >= EXACT_SHARE ? "" : "   wobbles"}`);
  console.log("\nWOBBLING NAMED COUNTS");
  for (const r of wobbly.filter((r) => !isTotal(r.key)).sort((a, b) => a.key.localeCompare(b.key))) console.log(line(r));
}

const sh = (cmd, args, options = {}) => execFileSync(cmd, args, { encoding: "utf8", stdio: ["ignore", "pipe", "inherit"], ...options });

function newestApp() {
  const dist = join(repo, "dist");
  const versions = readdirSync(dist)
    .filter((d) => /^\d+\.\d+\.\d+(-rc)?$/.test(d))
    .sort((a, b) => b.localeCompare(a, undefined, { numeric: true }));
  const names = [...new Set([identity("FULL_PRODUCT_NAME"), "Solara.app"])];
  for (const v of versions) {
    const app = names.map((name) => join(dist, v, "export", name)).find(existsSync);
    if (app) return app;
  }
  throw new Error(`no dist/<version>/export/${names.join(" or ")}: pass --app`);
}

function jsSetup(flags, out, mark) {
  const app = flags.app ? resolve(flags.app) : newestApp();
  let jsbundle = flags.bundle ? resolve(flags.bundle) : null;
  if (!flags.bundle) {
    const bundle = join(out, "bundle");
    mark("bundling the tree");
    sh(process.execPath, [join(here, "js-bench.mjs"), "bundle", bundle], { stdio: ["ignore", "ignore", "inherit"] });
    jsbundle = join(bundle, "main.jsbundle");
  }
  const scenarios = JOURNEYS.join(",");
  const libs = [flags.lib ? resolve(flags.lib) : join(here, "bench-app.js"), join(here, "ratchet-app.js")].join(",");
  const label = flags.label ?? "ratchet";
  const smallLabel = `s${label.slice(1)}`;
  const args = (runs, append, small = false) => {
    const a = [join(here, "js-bench.mjs"), "run", "--app", app, "--bundle", jsbundle, "--label", small ? smallLabel : label, "--runs", String(runs), "--port", flags.port ?? "47831", "--out", out, "--scenarios", small ? "startup,launch" : scenarios, "--options", OPTIONS];
    if (small) a.push("--seed", "small");
    else a.push("--probe", "selectors");
    if (flags["native-work"]) a.push("--native-work", "1");
    if (append) a.push("--append", "1");
    a.push("--lib", libs);
    return a;
  };
  return { app, scenarios, report: join(out, `${label}.json`), smallReport: join(out, `${smallLabel}.json`), args };
}

async function checkOwnBuild(flags, out, ceilings, mark) {
  if (flags.bundle || flags.lib || flags["native-work"])
    throw new Error("--own checks the shipped app without JS scenarios; omit --bundle, --lib and --native-work");
  const source = flags.app ? resolve(flags.app) : newestApp();
  const [{ launch, session, sleep }, { buildSeed }, { startServer }, { isolateBenchCopy, resignForBench }, { awaitQuiet, NativeChannel, nativeChannelLibrary }] = await Promise.all([
    import("../../../../scripts/lib/instance.mjs"),
    import("./seed.mjs"),
    import("./js-bench.mjs"),
    import("./bench-signing.mjs"),
    import("./native-channel.mjs"),
  ]);
  const work = mkdtempSync(join(out, "release-"));
  const app = join(work, "Solara.app");
  sh("cp", ["-cR", source, app]);
  isolateBenchCopy(app);
  resignForBench(source, app, { extra: ["com.apple.security.cs.allow-dyld-environment-variables"] });
  const library = nativeChannelLibrary(join(out, "tools"));
  const version = sh("/usr/libexec/PlistBuddy", ["-c", "Print CFBundleShortVersionString", join(app, "Contents/Info.plist")]).trim();
  const server = await startServer(Number(flags.port ?? 47831));
  const origin = `http://127.0.0.1:${server.address().port}`;
  try {
    for (const seed of ["small", "big"]) {
      const files = seed === "big" ? buildSeed(origin, version) : undefined;
      if (files) delete files["perf-probe"];
      const active = files?.["session.json"].windows[0].activeTabIds.default;
      const url = files?.["session.json"].tabs.find((tab) => tab.id === active)?.url ?? `${origin}/small`;
      const expected = `Page ${new URL(url).pathname.split("/").at(-1)}`;
      const fixture = seed === "small" ? session({ tabs: [{ id: "bench", url }] }) : undefined;
      const data = join(work, seed);
      mkdirSync(data, { mode: 0o700 });
      const channel = new NativeChannel(data, () => instance?.alive);
      await awaitQuiet();
      const instance = await launch(app, {
        data, files, session: fixture, onboarded: true, js: "none", ready: false, keepData: true,
        env: {
          SOLARA_REACT_NATIVE: null, SOLARA_RELEASE_LAUNCH: "1", SOLARA_DRAW_WINDOWS: "1", SOLARA_NATIVE_BENCH: "1",
          SOLARA_CLI_HOME: join(data, "cli"), DYLD_INSERT_LIBRARIES: library,
        },
        args: ["--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1, EXCLUDE localhost"],
      });
      const loaded = async (target, title) => {
        for (const end = Date.now() + 20000; instance.alive && Date.now() < end; await sleep(100)) {
          const page = await instance.page((item) => item.url === target, { timeout: 1000 }).catch(() => null);
          if (!page) continue;
          try {
            if (await page.eval(`document.readyState === "complete" && document.title === ${JSON.stringify(title)}`,
              { timeout: 1000 }).catch(() => false)) return;
          } finally {
            page.close();
          }
        }
        throw new Error(`${seed}: ${target} did not load (log: ${instance.log})`);
      };
      let quit;
      let quitMs;
      try {
        await loaded(url, expected);
        if (!instance.output().includes("[launch] React Native is off") || instance.output().includes("[launch] Starting React Native"))
          throw new Error(`${seed} seed did not launch with React Native off (log: ${instance.log})`);
        const snapshot = () => channel.send("snapshot").then(({ windows }) => windows);
        const windows = await snapshot();
        const window = windows.find((w) => w.tabs.some((t) => t.url === url));
        assert.ok(window?.active, "the restored native window has an active tab");
        await channel.send("newTab", { url: `${origin}/native-open` });
        await loaded(`${origin}/native-open`, "Page native-open");
        const tab = (await snapshot()).find((w) => w.id === window.id)?.active;
        assert.ok(tab && tab !== window.active, "the new tab is selected");
        await channel.send("navigate", { window: window.id, tab, url: `${origin}/native-nav` });
        await loaded(`${origin}/native-nav`, "Page native-nav");
        await channel.send("activate", { window: window.id, tab: window.active });
        assert.equal((await snapshot()).find((w) => w.id === window.id)?.active, window.active);
        await channel.send("closeTab", { window: window.id, tab });
        await channel.send("newWindow", { url: `${origin}/native-window` });
        await loaded(`${origin}/native-window`, "Page native-window");
        const opened = (await snapshot()).find((w) => w.tabs.some((t) => t.url === `${origin}/native-window`));
        assert.ok(opened && opened.id !== window.id, "the new page opened in a separate window");
        await channel.send("closeWindow", { window: opened.id });
        const restored = await snapshot();
        assert.ok(!restored.some((w) => w.id === opened.id || w.tabs.some((t) => t.id === tab)), "the native tab and window closed");
      } finally {
        const started = Date.now();
        quit = await instance.quit();
        quitMs = Date.now() - started;
      }
      if (quit.how !== "quit" || quitMs > 15000)
        throw new Error(`${seed} seed quit via ${quit.how} in ${quitMs} ms (log: ${instance.log})`);
      mark(`PASS ${seed} seed: restored, opened, navigated, switched and closed tabs and windows with React Native off; quit within 15 s`);
    }
  } finally {
    server.close();
    server.closeAllConnections();
  }
  const omitted = ["exact", "noisy", "stalls"].map((tier) => `${Object.keys(ceilings[tier] ?? {}).length} ${tier}`);
  mark(`Retired for the shipped mode: ${JOURNEYS.length + 2} seeded JS scenarios and ${omitted.join(", ")} ceilings measure React Native work or depend on its harness`);
  rmSync(work, { recursive: true, force: true });
}

async function run(flags) {
  const started = Date.now();
  const out = resolve(flags.out ?? join(process.env.TMPDIR ?? "/tmp", "ac-ratchet"));
  mkdirSync(out, { recursive: true });
  const mark = (what) => console.error(`[ratchet +${((Date.now() - started) / 1000).toFixed(0)}s] ${what}`);
  const ceilings = readCeilings();
  let setup = null;
  if (flags.own) {
    await checkOwnBuild(flags, out, ceilings, mark);
  } else if (!flags["skip-js"]) {
    setup = jsSetup(flags, out, mark);
    mark(`running React Native benchmark scenarios ${setup.scenarios} on ${setup.app}`);
    sh(process.execPath, setup.args(1, false), { stdio: ["ignore", "ignore", "inherit"] });
    sh(process.execPath, setup.args(1, false, true), { stdio: ["ignore", "ignore", "inherit"] });
  }
  let micro = null;
  let instr = null;
  if (!flags["skip-micro"]) {
    mark("counting the Node hot paths");
    micro = microCounts();
    if (flags.instr) instr = Math.max(instrPerRound(), instrPerRound());
  }
  mark("checking");
  const reports = () => (setup ? [setup.report, setup.smallReport] : []);
  let result = evaluate(ceilings, { files: reports(), micro, instr });
  if (setup && result.rows.some((r) => r.kind === "over" && ["exact", "noisy", "stalls"].includes(r.tier))) {
    mark("some counts are over: running the scenarios once more (only a count over in both runs fails)");
    sh(process.execPath, setup.args(1, true), { stdio: ["ignore", "ignore", "inherit"] });
    sh(process.execPath, setup.args(1, true, true), { stdio: ["ignore", "ignore", "inherit"] });
    result = evaluate(ceilings, { files: reports(), micro, instr });
  }
  const ok = printCheck(result, ceilings, { quiet: true });
  console.error(`[ratchet] ${((Date.now() - started) / 1000).toFixed(0)}s`);
  process.exit(ok ? 0 : 1);
}

async function baseline(flags) {
  if (flags.own) throw new Error("--own has no JS counters to baseline; use a benchmark bundle");
  const started = Date.now();
  const out = resolve(flags.out ?? join(process.env.TMPDIR ?? "/tmp", "ac-ratchet-baseline"));
  mkdirSync(out, { recursive: true });
  const mark = (what) => console.error(`[ratchet baseline +${((Date.now() - started) / 1000).toFixed(0)}s] ${what}`);
  const setup = jsSetup(flags, out, mark);
  mark(`running React Native benchmark scenarios ${setup.scenarios} ${flags.runs ?? 8} times on ${setup.app}`);
  sh(process.execPath, setup.args(flags.runs ?? 8, false), { stdio: ["ignore", "ignore", "inherit"] });
  sh(process.execPath, setup.args(flags.runs ?? 8, false, true), { stdio: ["ignore", "ignore", "inherit"] });
  if (flags["measure-only"]) return console.log(`${setup.report} ${setup.smallReport}`);
  mark("counting the Node hot paths and instructions");
  init([setup.report, setup.smallReport], [microCounts(), microCounts()], Math.max(instrPerRound(), instrPerRound(), instrPerRound()));
}

export function microCounts() {
  const text = sh(process.execPath, ["--no-warnings", "--import", "./src/test-loader.mjs", "scripts/perf/micro-bench.mjs", "counts"], { cwd: appDir });
  const line = text.split("\n").find((l) => l.startsWith("COUNTS "));
  if (!line) throw new Error("micro-bench counts printed no COUNTS line");
  return JSON.parse(line.slice("COUNTS ".length));
}

export function instrPerRound(rounds = 10) {
  const retired = (n) => {
    const r = spawnSync("/usr/bin/time", ["-l", process.execPath, "--no-warnings", "--predictable", "--import", "./src/test-loader.mjs", "scripts/perf/micro-bench.mjs", "instr"], {
      cwd: appDir, encoding: "utf8", env: { ...process.env, INSTR_ROUNDS: String(n) },
    });
    const m = /(\d+)\s+instructions retired/.exec(r.stderr);
    if (!m) throw new Error(`/usr/bin/time -l printed no "instructions retired": ${r.stderr.slice(-300)}`);
    return Number(m[1]);
  };
  return Math.round((retired(rounds) - retired(0)) / rounds);
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const [command, ...rest] = process.argv.slice(2);
  const { positional, flags } = parseArgs(rest);
  try {
    const micro = command !== "init" && flags.micro?.length ? readJson(flags.micro[0]) : null;
    const instr = flags.instr !== undefined && command !== "run" ? Number(flags.instr) : null;
    if (command === "run") await run(flags);
    else if (command === "baseline") await baseline(flags);
    else if (command === "check") process.exit(check(positional, micro, instr) ? 0 : 1);
    else if (command === "lower") lower(positional, micro, instr);
    else if (command === "init") {
      const microRuns = flags.micro ? flags.micro.map(readJson) : [microCounts(), microCounts()];
      init(positional, microRuns, flags["no-instr"] ? null : Math.max(instrPerRound(), instrPerRound(), instrPerRound()), { adopt: !!flags.adopt });
    }
    else if (command === "census") census(positional);
    else {
      console.error("usage: ratchet.mjs run | baseline | check <report.json> | lower <report.json> | init <report.json…> | census <report.json…>  (see the header)");
      process.exit(64);
    }
  } catch (error) {
    console.error(String(error?.message ?? error));
    process.exit(2);
  }
}
