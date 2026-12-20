#!/usr/bin/env node
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { copyFileSync, realpathSync } from "node:fs";
import { pageProbe } from "../../../scripts/lib/page-probe.mjs";
import { historyProbe } from "../../../scripts/lib/history-probe.mjs";
import { launch, reporter, sleep } from "../../../scripts/lib/instance.mjs";

const [appPath] = process.argv.slice(2);
if (!appPath || resolve(appPath).startsWith("/Applications/")) {
  throw new Error("usage: history-mutations-test.mjs <Debug Solara.app>");
}

const scratch = mkdtempSync(join(tmpdir(), "ac-history-mutations-"));
const rep = reporter(join(scratch, "history-mutations-test.log"), { name: "history-mutations-test" });
const server = createServer((_, response) => {
  response.writeHead(200, { "Content-Type": "text/html", "Set-Cookie": "library_fixture=present; Path=/; Max-Age=3600" });
  response.end("<!doctype html><title>History mutation fixture</title>");
});
await new Promise((listen) => server.listen(0, "127.0.0.1", listen));
const origin = `http://127.0.0.1:${server.address().port}`;
const recent = "https://history-fixture.test/recent";
const selected = "https://history-fixture.test/selected";
const single = "https://history-fixture.test/single";
const older = "https://history-fixture.test/older";
const hasURL = (urls, expected) =>
  urls.some((url) => URL.canParse(url) && new URL(url).href === expected);
const now = Date.now();
let app;

try {
  app = await launch(resolve(appPath), { data: join(scratch, "data"), onboarded: true, keepData: true });
  let driver = await historyProbe(app);
  const until = async (description, check) => {
    const end = Date.now() + 25_000;
    while (Date.now() < end) {
      assert.ok(app.alive, "the scratch app exited");
      const result = await check();
      if (result) return result;
      await sleep(75);
    }
    throw new Error(description);
  };
  const { windowId } = driver;
  assert.equal((await app.probe("window.fixture", { windowId, action: "enableSheets" })).enabled, true);
  const { id: other } = await driver.settings.write("create", { name: "History fixture" });
  const otherEngine = (await driver.settings.workspace()).profiles[other].dataId ?? other;
  const move = (profileId) => driver.settings.workspace("switchProfile", { windowId, profileId });
  const openHistory = () => driver.open();
  const action = (name, url = null) => driver.mutate(name, url);
  const page = async () => {
    const w = (await driver.settings.workspace()).windows[windowId];
    return (await driver.pages()).find((row) => row.kind === "history" && row.tabId === w.activeTabIds[w.profileId]);
  };
  const rows = async (engine) => (await driver.page("", null, 100, engine)).rows.map((row) => row.url);
  const seed = async (engine, urls) => {
    const result = await driver.seed(urls.map((u) => ({ u, t: "Fixture", n: 1, l: u === older ? now - 7200_000 : now })), engine);
    assert.equal(result.error, undefined);
  };
  const select = async (url, refocus = null) => {
    const shown = await until("History rows did not appear", async () => {
      const history = await page();
      return history && hasURL(history.shown, url) && history;
    });
    assert.equal(await driver.select(shown.tabId, url), true);
    if (!refocus) assert.equal(await action("deleteSelected"), true);
    await until("native confirmation did not open", async () => {
      if (await action("confirmationOpen")) return true;
      if (refocus) {
        await refocus();
        await action("deleteSelected");
      }
      return false;
    });
  };
  await seed(otherEngine, [recent, selected, single, older]);
  await seed("", [recent, selected, single, older]);
  const web = await pageProbe(app).openTab(windowId, origin + "/cookie");
  await pageProbe(app).activate(windowId, web);
  const hasCookie = async () => {
    const target = await app.page(origin + "/cookie");
    try { return await target.eval("document.title === 'History mutation fixture' && document.cookie.includes('library_fixture=')"); }
    finally { await target.close(); }
  };
  await until("cookie fixture did not load", hasCookie);
  await openHistory();

  await rep.check("switching profiles during the native confirmation leaves both profiles intact", async () => {
    await select(selected);
    assert.deepEqual((await page()).selected, [selected]);
    assert.ok(hasURL(await rows(""), selected));
    await move(other);
    await until("profile did not switch", async () => (await driver.settings.workspace()).windows[windowId].profileId === other);
    assert.equal(await action("confirm"), true);
    await until("stale confirmation did not close", async () => !await action("confirmationOpen"));
    await sleep(250);
    for (const engine of ["", otherEngine]) assert.ok(hasURL(await rows(engine), selected));
    await move("default");
    await openHistory();
  });

  await rep.check("switching away and back retires the original confirmation", async () => {
    await driver.call("historyWindow");
    const second = await until("second window", async () => Object.keys((await driver.settings.workspace()).windows).find((id) => id !== windowId));
    const focus = (id) => driver.call("historyFocus", { windowId: id });
    await until("two Chrome windows", async () => (await app.snapshot()).chromeWindows.filter((w) => w.hasRoot).length >= 2);
    await focus(windowId);
    await select(selected, () => focus(windowId));
    await focus(second);
    await until("focus did not switch", async () => (await app.snapshot()).focusedWindowId === second);
    await focus(windowId);
    assert.equal(await action("confirm"), true);
    await until("confirmation did not close", async () => !await action("confirmationOpen"));
    await sleep(350);
    assert.ok(hasURL(await rows(""), selected));
    assert.ok(hasURL(await rows(otherEngine), selected));
    assert.equal(await action("openClear"), true);
    await focus(second);
    await focus(windowId);
    assert.equal(await action("clearHistory"), false);
    assert.ok(hasURL(await rows(""), recent));
    assert.ok(hasURL(await rows(otherEngine), recent));
  });

  await rep.check("current selected and single removal wait for the original profile's deletion", async () => {
    await select(selected);
    assert.ok(hasURL(await rows(""), selected));
    assert.equal(await action("confirm"), true);
    await until("selected delete did not finish", async () => {
      const shown = await page();
      return shown?.selected.length === 0 && !hasURL(shown.shown, selected) && !hasURL(await rows(""), selected);
    });
    assert.equal(await action("remove", single), true);
    await until("single delete did not finish", async () => !hasURL(await rows(""), single));
    const retained = await rows(otherEngine);
    assert.ok(hasURL(retained, selected));
    assert.ok(hasURL(retained, single));
  });

  await rep.check("the current last-hour history clear retains older visits, cookies and the other profile", async () => {
    const untouched = ["launch-picture-other-profile.png"].map((file) => join(scratch, "data", file));
    for (const path of untouched) writeFileSync(path, "other profile fixture");
    assert.equal(await action("openClear"), true);
    assert.ok((await page()).clearOpen);
    assert.equal(await action("clearHistory"), true);
    await until("the acknowledged clear did not close and refresh", async () => {
      const shown = await page();
      return shown?.clearOpen === false && hasURL(shown.shown, older) && !hasURL(shown.shown, recent);
    });
    assert.ok(hasURL(await rows(""), older));
    assert.ok(hasURL(await rows(otherEngine), recent));
    for (const path of untouched) assert.equal(readFileSync(path, "utf8"), "other profile fixture");
    await pageProbe(app).activate(windowId, web);
    assert.equal(await hasCookie(), true);
  });

  await rep.check("Profiles clears only the profile displayed in Settings", async () => {
    await driver.settings.open("profiles", other);
    await until("the selected profile did not open in Settings", async () => {
      const state = await driver.settings.ui("state");
      return state.window && state.pane === "profiles";
    });
    const result = await driver.settings.write("clear", { id: other, kinds: ["history"], since: now - 3_600_000 });
    assert.equal(result.cleared, true);
    assert.ok(!hasURL(await rows(otherEngine), recent));
    assert.ok(hasURL(await rows(otherEngine), older));
    assert.ok(hasURL(await rows(""), older));
  });

  await rep.check("quit begins before confirmation and leaves both profiles intact on relaunch", async () => {
    await driver.call("historyFocus");
    await openHistory();
    await select(older);
    const started = await action("confirmOnQuit").catch((error) => {
      if (app.alive) throw error;
      return true;
    });
    assert.equal(started, true);
    await app.quit();
    app = await launch(resolve(appPath), { data: join(scratch, "data"), keepData: true });
    driver = await historyProbe(app);
    assert.equal(await driver.ensure(""), true);
    assert.equal(await driver.ensure(otherEngine), true);
    assert.ok(hasURL(await rows(""), older));
    assert.ok(hasURL(await rows(otherEngine), older));
  });


  await rep.check("repeating the same Safari history import after relaunch preserves the original visits", async () => {
    const archive = join(realpathSync(app.data), "Safari Export.zip");
    copyFileSync(fileURLToPath(new URL("../../../packages/import/fixtures/safari/Safari Export.zip", import.meta.url)), archive);
    const load = async () => {
      await driver.settings.write("openImport");
      await until("import window did not open", async () => (await driver.settings.imports("state")).step === "choose");
      await driver.settings.imports("target", "default");
      const receipt = await driver.settings.imports("safariExport", archive);
      assert.equal(receipt.step, "done");
      return receipt.counts.history;
    };
    const imported = async () => {
      return (await driver.entries()).filter((row) => row.u === "https://newest.safari.example/" || row.u === "https://www.apple.example/maps/")
        .map((row) => [row.u, row.n, row.v]).sort();
    };
    assert.equal(await load(), 2);
    const original = await imported();
    assert.equal(original.length, 2);
    assert.ok(original.every((row) => row[2].length === 1));
    await app.quit();
    app = await launch(resolve(appPath), { data: join(scratch, "data"), keepData: true });
    driver = await historyProbe(app);
    const repeated = await load();
    assert.deepEqual(await imported(), original);
    assert.equal(repeated, 0);
  });

  await rep.check("M2 cannot replay a visit deleted while its old source survives", async () => {
    await app.quit();
    const data = join(scratch, "legacy-replay");
    const source = join(data, "history.json");
    const removed = "https://history-fixture.test/migration-replay";
    const retained = "https://history-fixture.test/migration-retained";
    const visitTimes = [now - 180_000, now - 60_000];
    const fixture = JSON.stringify({ history: { default: [removed, retained].map((url) => ({
      url, title: "Legacy replay", visitTimes, lastVisit: visitTimes[1], visits: visitTimes.length,
    })) } });
    const open = (files) => launch(resolve(appPath), { data, onboarded: true, keepData: true, files });
    const migrationReady = async () => {
      driver = await historyProbe(app);
      await until("Default did not finish evaluating legacy history", async () => (await driver.call("historyMigration")).ready.includes(""));
    };
    const visits = async (url) => {
      const row = (await driver.entries()).find((entry) => entry.u === url);
      return row ? [row.n, [...row.v].sort((a, b) => a - b)] : null;
    };
    const expected = [visitTimes.length, visitTimes];

    app = await open({ "history.json": fixture });
    await migrationReady();
    assert.deepEqual(await visits(removed), expected);
    assert.deepEqual(await visits(retained), expected);
    assert.equal(readFileSync(source, "utf8"), fixture);

    await driver.open();
    await until("migrated row did not appear in History", async () =>
      (await driver.pages()).some((page) => page.kind === "history" && hasURL(page.shown, removed)));
    assert.equal(await driver.mutate("remove", removed), true);
    await until("native removal did not finish", async () => (await visits(removed)) === null);
    await app.quit();
    assert.equal(readFileSync(source, "utf8"), fixture, "the legacy source must survive the deletion and quit");

    app = await open();
    await migrationReady();
    assert.deepEqual(await visits(removed), null, "the deleted legacy visits replayed after relaunch");
    assert.deepEqual(await visits(retained), expected, "relaunch must preserve each retained visit exactly once");
  });

} finally {
  if (app) await app.quit();
  server.close();
}
process.exitCode = rep.summary() ? 0 : 1;
