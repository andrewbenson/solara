#!/usr/bin/env node
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { jsLiteral } from "../../../scripts/lib/evalArgs.mjs";
import { launchWithReactNative as launch, reporter, sleep } from "../../../scripts/lib/instance.mjs";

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
const evaluate = (body, timeout = 12_000) => app.eval(body, { timeout });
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
  await app.ready({ test: "return !!globalThis.expo?.modules?.SolaraSettings?.devImport" });
  const native = await evaluate("return typeof expo.modules.SolaraPages.devHistoryMutation === 'function'");
  const profilesClear = async () => {
    await evaluate('ac.openSettings("profiles", "default"); return true;');
    await until("Profiles Settings did not open", async () => {
      const state = await evaluate('return expo.modules.SolaraSettings.devSettings("state", null).then(JSON.parse)');
      return state.window && state.pane === "profiles";
    });
    const args = JSON.stringify({ id: "default", engine: "", kinds: ["history"] });
    return evaluate(`return expo.modules.SolaraSettings.devSettingsWrites("clear", ${jsLiteral(args)}).then(JSON.parse)`);
  };

  if (mode === "large-import") {
    const archive = join(scratch, "Safari Export.zip");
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
    await evaluate('ac.runCommand({ command: "importBrowserData", arg: null, windowId: null }); return true;');
    await until("import window did not open", async () =>
      (await evaluate('return expo.modules.SolaraSettings.devImport("state", null)')).step === "choose");
    await evaluate('return expo.modules.SolaraSettings.devImport("target", "default")');
    assert.equal(await evaluate('return expo.modules.SolaraCEF.ensureProfile("")'), true);
    const canonical = await evaluate(`return expo.modules.SolaraCEF.devCanonicalBookmarkURL(${jsLiteral(JSON.stringify(history[0].url))})`);
    assert.equal(canonical.url, history[0].url);
    const seeded = await evaluate(`const rows = Array.from({ length: ${size} }, (_, index) => ({
      u: "https://preexisting-safari.fixture.test/" + index, t: "Existing visit", n: 1, l: ${startTime} + index,
    }));
      return expo.modules.SolaraCEF.engineCall("ac_history_import", "", JSON.stringify({ rows }))
        .then(written => {
          const result = JSON.parse(written);
          if (result.error) throw new Error(result.error);
          return expo.modules.SolaraPages.devHistoryPage("", "", null, 1);
        })
        .then(result => JSON.parse(result).rows.length);`, 60_000);
    assert.equal(seeded, 1);
    async function load(expected) {
      const started = Date.now();
      const receipt = await evaluate(`return expo.modules.SolaraSettings.devImport("safariExport", ${jsLiteral(archive)})`, 180_000);
      const elapsed = Date.now() - started;
      rep.say(`Safari returned ${receipt.counts.history} in ${elapsed} ms at step ${receipt.step} with failures ${JSON.stringify(receipt.failures)} and trace ${JSON.stringify(receipt.trace)}.`);
      const engine = await evaluate(`return expo.modules.SolaraCEF.engineCall("ac_history_query", "",
        JSON.stringify({ maxUrls: ${size * 2 + 10}, maxVisits: 2 })).then(result => {
          const rows = JSON.parse(result).entries.filter(row => row.u.startsWith(${jsLiteral(origin)}));
          return { count: rows.length, duplicates: rows.filter(row => row.v.length > 1).length };
        });`, 60_000);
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
      const archive = fileURLToPath(new URL("../../../packages/import/fixtures/safari/Safari Export.zip", import.meta.url));
      const load = async () => {
        await evaluate('ac.runCommand({ command: "importBrowserData", arg: null, windowId: null }); return true;');
        await until("import window did not open", async () =>
          (await evaluate('return expo.modules.SolaraSettings.devImport("state", null)')).step === "choose");
        await evaluate('return expo.modules.SolaraSettings.devImport("target", "default")');
        const receipt = await evaluate(`return expo.modules.SolaraSettings.devImport("safariExport", ${jsLiteral(archive)})`, 25_000);
        assert.equal(receipt.step, "done");
        return receipt.counts.history;
      };
      const imported = async () => {
        const result = await evaluate('return expo.modules.SolaraCEF.engineCall("ac_history_query", "", "{}")');
        return JSON.parse(result).entries.filter((row) => ["https://newest.safari.example/", "https://www.apple.example/maps/"].includes(row.u))
          .map((row) => [row.u, row.n, row.v]).sort();
      };
      assert.equal(await load(), 2);
      const original = await imported();
      assert.equal(original.length, 2);
      assert.equal((await profilesClear()).cleared, true);
      await until("Profiles All time did not clear the two visits", async () => (await imported()).length === 0);
      await app.quit();
      app = await start();
      await app.ready({ test: "return !!globalThis.expo?.modules?.SolaraSettings?.devImport" });
      const count = await load();
      assert.deepEqual(await imported(), original, `Safari import reported ${count} history items`);
      assert.equal(count, 2);
    });
  } else {
    const win = await evaluate("return Object.keys(ac.store.getState().windows)[0]");
    await until("the hidden instance did not load its hooks config", async () => {
      const status = await evaluate('return expo.modules.SolaraSettings.devHooks("status", null).then(JSON.parse)');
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
      if (native) for (const name of ["launch-picture-other-profile.png", "launch-look.json"]) {
        assert.equal(readFileSync(join(data, name), "utf8"), files[name]);
      }
    };
    await rep.check("Profiles history clear purges both hook logs and the cleared profile picture", async () => {
      const files = seed();
      assert.equal((await profilesClear()).cleared, true);
      await verify(files);
    });
    await rep.check("History clear purges both hook logs and the cleared profile picture", async () => {
      await evaluate(`ac.store.getState().setFocusedWindow(${jsLiteral(win)}); ac.pages.openInternalPage("history", ${jsLiteral(win)}); return true;`);
      const action = (name) => evaluate(`return expo.modules.SolaraPages.devHistoryMutation(${jsLiteral(win)}, ${jsLiteral(name)}, null)`);
      const dev = (command) => evaluate(`const cef = expo.modules.SolaraCEF;
        return cef.chromeWindows().then((windows) => cef.devWindow(windows.find((window) => window.hasRoot).window, ${jsLiteral(command)}));`);
      const frame = (label) => evaluate(`return expo.modules.SolaraPages.devPages().then(JSON.parse)
        .then(({ pages }) => pages.find((page) => page.kind === "history")?.frames.find((frame) => frame.label === ${jsLiteral(label)}));`);
      const click = ({ x, y, width, height }) => dev(`click:${x + width / 2},${y + height / 2}`);
      if (native) {
        await until("native History clear dialog did not open", () => action("openClear"));
      } else {
        await dev("fakeActiveClicks");
        await click(await until("History clear button did not appear", () => frame("Clear Browsing Data…")));
      }
      const files = seed();
      if (native) assert.equal(await action("clearHistory"), true);
      else await click(await until("Clear Data did not appear", () => frame("Clear Data")));
      await verify(files);
    });
  }
} finally {
  if (app) await app.quit();
}
process.exitCode = rep.summary() ? 0 : 1;
