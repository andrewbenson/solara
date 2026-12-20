#!/usr/bin/env node
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { copyFileSync, realpathSync, existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { historyProbe } from "../../../scripts/lib/history-probe.mjs";
import { launch, reporter, sleep } from "../../../scripts/lib/instance.mjs";

const [appPath, mode, sizeArgument = "50000"] = process.argv.slice(2);
assert.ok(appPath && ["reimport", "hooks", "large-import"].includes(mode) && !resolve(appPath).startsWith("/Applications/") &&
  ["50000", "150000"].includes(sizeArgument), "usage: history-clear-retry-test.mjs <Debug Solara.app> reimport|hooks|large-import [50000|150000]");

const scratch = mkdtempSync(join(tmpdir(), "ac-history-clear-retry-"));
const data = join(scratch, "data");
const config = join(scratch, "config");
mkdirSync(config);
writeFileSync(join(config, "hooks.json"), JSON.stringify({ version: 1, hooks: [] }));
const rep = reporter(join(scratch, "history-clear-retry-test.log"), { name: "history-clear-retry-test" });
const start = () => launch(resolve(appPath), { data, onboarded: true, keepData: true, env: { SOLARA_CONFIG_DIR: config } });
let app;
async function until(description, check) {
  const deadline = Date.now() + 18_000;
  while (Date.now() < deadline) {
    assert.ok(app.alive, "scratch instance exited");
    const result = await check();
    if (result) return result;
    await sleep(100);
  }
  assert.fail(description);
}

try {
  app = await start();
  let driver = await historyProbe(app);
  const profilesClear = async () => {
    await driver.settings.open("profiles", "default");
    await until("Profiles Settings did not open", async () => {
      const state = await driver.settings.ui("state");
      return state.window && state.pane === "profiles";
    });
    return driver.settings.write("clear", { id: "default", engine: "", kinds: ["history"] });
  };
  const archive = join(realpathSync(data), "Safari Export.zip");
  const beginImport = async () => {
    await driver.settings.write("openImport");
    await until("import window did not open", async () => (await driver.settings.imports("state")).step === "choose");
    await driver.settings.imports("target", "default");
  };

  if (mode === "large-import") {
    const folder = join(scratch, "Safari Export");
    mkdirSync(folder);
    const size = Number(sizeArgument);
    const label = size.toLocaleString("en-US");
    const origin = "https://large-safari.fixture.test/";
    const startTime = Date.now() - 3_600_000;
    const history = Array.from({ length: size }, (_, index) => ({
      url: origin + index,
      title: "Safari history fixture",
      time_usec: (startTime + (index < 120 ? 0 : index)) * 1000,
    }));
    const metadata = { browser_name: "Safari", browser_version: "26.0", data_type: "history", export_time_usec: Date.now() * 1000, schema_version: 1 };
    writeFileSync(join(folder, "History.json"), JSON.stringify({ metadata, history }));
    execFileSync("/usr/bin/zip", ["-q", "-0", archive, "Safari Export/History.json"], { cwd: scratch, timeout: 15_000 });
    await beginImport();
    assert.equal(await driver.ensure(""), true);
    const canonical = await driver.call("historyCanonical", { url: history[0].url });
    assert.equal(canonical.url, history[0].url);
    for (let start = 0; start < size; start += 400) {
      const rows = Array.from({ length: Math.min(400, size - start) }, (_, i) => ({
        u: "https://preexisting-safari.fixture.test/" + (start + i), t: "Existing visit", n: 1, l: startTime + start + i,
      }));
      assert.equal((await driver.seed(rows)).error, undefined);
    }
    assert.equal((await driver.page("", null, 1)).rows.length, 1);
    async function load(expected) {
      const started = Date.now();
      const receipt = await app.probe("settings.import", { action: "safariExport", argument: archive }, { timeout: 180_000 });
      const elapsed = Date.now() - started;
      rep.say(`Safari returned ${receipt.counts.history} in ${elapsed} ms at step ${receipt.step} with failures ${JSON.stringify(receipt.failures)} and trace ${JSON.stringify(receipt.trace)}.`);
      const engine = await driver.call("historyQuery", { payload: { maxUrls: size * 2 + 10, maxVisits: 2 }, countPrefix: origin });
      rep.say(`Engine has ${engine.count} URLs and ${engine.duplicates} duplicates.`);
      assert.deepEqual(engine, { count: size, duplicates: 0 });
      assert.equal(receipt.step, "done");
      assert.deepEqual(receipt.failures, []);
      assert.equal(receipt.counts.history, expected);
    }
    if (await rep.check(`Safari reports all ${label} imported history URLs`, () => load(size)) && size === 50_000) {
      await rep.check("repeating the 50,000-row import counts zero without adding visits", () => load(0));
    }
  } else if (mode === "reimport") {
    await rep.check("Safari import restores both engine URLs after Profiles All time clear and relaunch", async () => {
      copyFileSync(fileURLToPath(new URL("../../../packages/import/fixtures/safari/Safari Export.zip", import.meta.url)), archive);
      const load = async () => {
        await beginImport();
        const receipt = await driver.settings.imports("safariExport", archive);
        assert.equal(receipt.step, "done");
        return receipt.counts.history;
      };
      const imported = async () => {
        return (await driver.entries()).filter((row) => ["https://newest.safari.example/", "https://www.apple.example/maps/"].includes(row.u))
          .map((row) => [row.u, row.n, row.v]).sort();
      };
      assert.equal(await load(), 2);
      const original = await imported();
      assert.equal(original.length, 2);
      assert.equal((await profilesClear()).cleared, true);
      await until("Profiles All time did not clear the two visits", async () => (await imported()).length === 0);
      await app.quit();
      app = await start();
      driver = await historyProbe(app);
      const count = await load();
      assert.deepEqual(await imported(), original, `Safari import reported ${count} history items`);
      assert.equal(count, 2);
    });
  } else {
    const win = driver.windowId;
    await until("the hidden instance did not load its hooks config", async () => {
      const status = await driver.call("hooks", { operation: "status" });
      return status.present && status.path === join(config, "hooks.json") && status.error === null;
    });
    const seed = () => {
      const files = {
        "hooks.log": "current hook log fixture",
        "hooks.1.log": "rotated hook log fixture",
        [`launch-picture-${win}.png`]: "cleared profile picture",
        "launch-picture-other-profile.png": "other profile picture",
        "launch-look.json": "{}",
      };
      for (const [name, contents] of Object.entries(files)) writeFileSync(join(data, name), contents);
      return files;
    };
    const verify = async (files) => {
      const cleared = ["hooks.log", "hooks.1.log", `launch-picture-${win}.png`];
      await until("history clear left private artifacts", () => cleared.every((name) => !existsSync(join(data, name))));
      for (const name of ["launch-picture-other-profile.png", "launch-look.json"]) {
        assert.equal(readFileSync(join(data, name), "utf8"), files[name]);
      }
    };
    await rep.check("Profiles history clear purges both hook logs and the cleared profile picture", async () => {
      const files = seed();
      assert.equal((await profilesClear()).cleared, true);
      await verify(files);
    });
    await rep.check("History clear purges both hook logs and the cleared profile picture", async () => {
      await driver.open();
      await until("native History clear dialog did not open", () => driver.mutate("openClear"));
      const files = seed();
      assert.equal(await driver.mutate("clearHistory"), true);
      await verify(files);
    });
  }
} finally {
  if (app) await app.quit();
}
process.exitCode = rep.summary() ? 0 : 1;
