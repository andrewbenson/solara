import assert from "node:assert/strict";
import { createServer } from "node:http";
import { execFileSync } from "node:child_process";
import { fileURLToPath } from "node:url";
import { setTimeout as sleep } from "node:timers/promises";
import { escapeHtml } from "../../../scripts/lib/fixture-html.mjs";

const [data, mode] = process.argv.slice(2);
assert.ok(data && ["safe", "normal"].includes(mode), "usage: draft-sleep-probe.mjs <data> <safe|normal>");
const ac = fileURLToPath(new URL("../../../scripts/agent/ac", import.meta.url));
const evaluate = (body) => JSON.parse(execFileSync(ac, ["eval", data, body, "--timeout", "6000"], { encoding: "utf8", timeout: 9500 }));
const server = createServer((request, response) => {
  response.writeHead(200, { "Content-Type": "text/html", "Cache-Control": "no-store" });
  response.end(`<!doctype html><title>${escapeHtml(request.url)}</title><input id="draft" value="old">`);
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const base = `http://127.0.0.1:${server.address().port}`;
try {
  const capture = (label, expr) => {
    const value = evaluate(expr);
    console.log(JSON.stringify({ label, value }));
    return value;
  };
  const waitFor = async (label, expr, max = 14000) => {
    const until = Date.now() + max;
    let current;
    while (Date.now() < until) {
      current = evaluate(expr);
      if (current) return current;
      await sleep(150);
    }
    throw new Error(`${label}: ${JSON.stringify(current)}`);
  };
  await waitFor("a workspace window exists", "return Object.keys(ac.store.getState().windows).length > 0");
  const ownership = capture("sleep runner and mode", `
    const dev = expo.modules.SolaraStoreAdapter;
    return dev.devTabSleep("status").then(raw => ({
      safeMode: dev.status().safeMode ?? null, native: JSON.parse(raw).running,
      fallback: !!globalThis.acLifecycle
    }));
  `);
  assert.equal(ownership.safeMode, mode === "safe" ? "option" : null);
  assert.equal(ownership.native || ownership.fallback, true, "a sleep runner must be available");
  if (mode === "normal") assert.equal(ownership.native, true);
  const add = (suffix) => evaluate(`const s = ac.store.getState(); const w = s.ui.focusedWindowId ?? Object.keys(s.windows)[0]; return { id: s.newTab(w, { url: ${JSON.stringify(base + suffix)} }) };`).id;
  const q = JSON.stringify;
  const ready = (id) => waitFor("fixture page ready", `const s = ac.store.getState(); return !!ac.webviews.get(${q(id)}) && !!s.live[${q(id)}] && s.live[${q(id)}].isLoading === false;`);
  const auto = await add("/auto-dirty");
  await ready(auto);
  const manual = await add("/manual-dirty");
  await ready(manual);
  const clean = await add("/clean");
  await ready(clean);
  await ready(await add("/shown"));
  for (const suffix of ["/auto-dirty", "/manual-dirty"]) {
    const result = execFileSync(ac, ["page", data, base + suffix, 'document.querySelector("#draft").value = "fixture draft"; document.querySelector("#draft").value !== document.querySelector("#draft").defaultValue'], { encoding: "utf8", timeout: 9500 });
    assert.equal(result.trim(), "true");
  }
  await sleep(900);
  await waitFor("engine considers the hidden fixture eligible", `
    return Promise.all([${q(auto)}, ${q(manual)}, ${q(clean)}].map(id => ac.webviews.get(id)?.reasonsNotToSleep()))
      .then(observations => observations.every(reasons => reasons?.length === 0));
  `);
  const manualResult = capture("manual sleep with a scripted input value", `
    const runner = globalThis.acLifecycle;
    const dev = expo.modules.SolaraStoreAdapter;
    const result = runner && !dev.status().nativeTabSleep ? runner.sleepTab(${q(manual)}) : dev.sleepTab(${q(manual)});
    return result.then(slept => ({ slept }));
  `);
  const sweepResult = capture("critical sweep with a scripted input value", `
    const runner = globalThis.acLifecycle;
    const dev = expo.modules.SolaraStoreAdapter;
    const result = slept => ({ plainSlept: slept.includes(${q(clean)}), draftSlept: slept.includes(${q(auto)}), slept });
    if (runner && !dev.status().nativeTabSleep) {
      runner.simulate({ memoryPressure: "critical" });
      return runner.sweep().then(result).finally(() => runner.simulate(null));
    }
    return dev.devTabSleep("pressure:critical").then(() => dev.devTabSleep("sweep")).then(raw => result(JSON.parse(raw).slept)).finally(() => dev.devTabSleep("pressure:normal"));
  `);
  assert.equal(sweepResult.plainSlept, true, "the clean control should sleep");
  assert.deepEqual(
    { manualSlept: manualResult.slept, automaticSlept: sweepResult.draftSlept },
    { manualSlept: false, automaticSlept: false },
    "both draft tabs should stay awake",
  );
  console.log(`PASS ${mode} mode preserves both drafts and sleeps the clean control`);
} finally {
  server.closeAllConnections();
  await new Promise((done) => server.close(done));
}
