#!/usr/bin/env node
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { jsLiteral } from "../../../scripts/lib/evalArgs.mjs";
import { launchWithReactNative as launch, reporter, sleep } from "../../../scripts/lib/instance.mjs";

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
  await app.ready({ test: "return !!globalThis.expo?.modules?.SolaraPages?.devPages" });
  const evaluate = (body) => app.eval(body, { timeout: 12_000 });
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
  const windowId = await evaluate("return Object.keys(ac.store.getState().windows)[0]");
  const sheets = await evaluate(`const cef = expo.modules.SolaraCEF;
    return cef.chromeWindows().then((windows) => cef.devWindow(windows.find((window) => window.hasRoot).window, "alertSheets:1"));`);
  assert.equal(sheets, "1");
  const other = await evaluate('return ac.store.getState().createProfile({ name: "History fixture" })');
  const otherEngine = await evaluate(`return ac.store.getState().profiles[${jsLiteral(other)}].dataId ?? ${jsLiteral(other)}`);
  const move = (profile) => evaluate(`ac.store.getState().switchProfile(${jsLiteral(windowId)}, ${jsLiteral(profile)}); return true`);
  const openHistory = () => evaluate(`const id = ${jsLiteral(windowId)}; ac.store.getState().setFocusedWindow(id);
    ac.pages.openInternalPage("history", id); return true`);
  const action = (name, url = null) =>
    evaluate(`return expo.modules.SolaraPages.devHistoryMutation(${jsLiteral(windowId)}, ${jsLiteral(name)}, ${jsLiteral(url)})`);
  const page = async () => {
    const tabId = await evaluate(`const w = ac.store.getState().windows[${jsLiteral(windowId)}]; return w?.activeTabIds?.[w.profileId] ?? null`);
    const json = await evaluate("return expo.modules.SolaraPages.devPages()");
    return JSON.parse(json).pages.find((row) => row.kind === "history" && row.tabId === tabId);
  };
  const rows = async (engine) => {
    const json = await evaluate(`return expo.modules.SolaraPages.devHistoryPage(${jsLiteral(engine)}, "", null, 100)`);
    return JSON.parse(json).rows.map((row) => row.url);
  };
  const seed = async (engine, urls) => {
    const payload = JSON.stringify({ rows: urls.map((url) => ({ u: url, t: "Fixture", n: 1, l: url === older ? now - 7200_000 : now })) });
    const result = await evaluate(`return expo.modules.SolaraCEF.engineCall("ac_history_import", ${jsLiteral(engine)}, ${jsLiteral(payload)})`);
    assert.equal(JSON.parse(result).error, undefined);
  };
  const select = async (url, refocus = null) => {
    const shown = await until("History rows did not appear", async () => {
      const history = await page();
      return history && hasURL(history.shown, url) && history;
    });
    assert.equal(await evaluate(`return expo.modules.SolaraPages.devHistorySelect(${jsLiteral(shown.tabId)}, ${jsLiteral(url)})`), true);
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
  const web = await evaluate(`const s = ac.store.getState(); const tab = s.newTab(${jsLiteral(windowId)}, { url: ${jsLiteral(origin + "/cookie")} }); s.activate(tab); return tab`);
  const hasCookie = () => evaluate(`const view = ac.webviews.get(${jsLiteral(web)});
    return view ? view.evaluate("post('result', JSON.stringify(document.cookie.includes('library_fixture=')))") : false;`);
  await until("cookie fixture did not load", hasCookie);
  await openHistory();

  await rep.check("switching profiles during the native confirmation leaves both profiles intact", async () => {
    await select(selected);
    assert.deepEqual((await page()).selected, [selected]);
    assert.ok(hasURL(await rows(""), selected));
    await move(other);
    await until("profile did not switch", () => evaluate(`return ac.store.getState().windows[${jsLiteral(windowId)}].profileId === ${jsLiteral(other)}`));
    assert.equal(await action("confirm"), true);
    await until("stale confirmation did not close", async () => !await action("confirmationOpen"));
    await sleep(250);
    for (const engine of ["", otherEngine]) assert.ok(hasURL(await rows(engine), selected));
    await move("default");
    await openHistory();
  });

  await rep.check("switching away and back retires the original confirmation", async () => {
    await evaluate(`ac.runCommand({ command: "newWindow", arg: null, windowId: ${jsLiteral(windowId)} }); return true`);
    const second = await until("second window did not open", () =>
      evaluate(`return Object.keys(ac.store.getState().windows).find((id) => id !== ${jsLiteral(windowId)})`));
    const focus = (id) => evaluate(`ac.store.getState().setFocusedWindow(${jsLiteral(id)}); return true`);
    await until("second native window did not attach", () =>
      evaluate("return expo.modules.SolaraCEF.chromeWindows().then((windows) => windows.filter((window) => window.hasRoot).length >= 2)"));
    await focus(windowId);
    await select(selected, () => focus(windowId));
    await focus(second);
    await until("focus did not switch", () =>
      evaluate(`return ac.store.getState().ui.focusedWindowId === ${jsLiteral(second)}`));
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
    await evaluate(`ac.store.getState().activate(${jsLiteral(web)}); return true`);
    assert.equal(await hasCookie(), true);
  });

  await rep.check("Profiles clears only the profile displayed in Settings", async () => {
    await evaluate(`ac.openSettings("profiles", ${jsLiteral(other)}); return true`);
    await until("the selected profile did not open in Settings", async () => {
      const state = await evaluate('return expo.modules.SolaraSettings.devSettings("state", null).then(JSON.parse)');
      return state.window && state.pane === "profiles";
    });
    const args = JSON.stringify({ id: other, kinds: ["history"], since: now - 3_600_000 });
    const result = await evaluate(`return expo.modules.SolaraSettings.devSettingsWrites("clear", ${jsLiteral(args)}).then(JSON.parse)`);
    assert.equal(result.cleared, true);
    assert.ok(!hasURL(await rows(otherEngine), recent));
    assert.ok(hasURL(await rows(otherEngine), older));
    assert.ok(hasURL(await rows(""), older));
  });

  await rep.check("quit begins before confirmation and leaves both profiles intact on relaunch", async () => {
    await evaluate(`ac.store.getState().setFocusedWindow(${jsLiteral(windowId)}); return true`);
    await openHistory();
    await select(older);
    const started = await action("confirmOnQuit").catch((error) => {
      if (app.alive) throw error;
      return true;
    });
    assert.equal(started, true);
    await app.quit();
    app = await launch(resolve(appPath), { data: join(scratch, "data"), keepData: true });
    await app.ready({ test: "return !!globalThis.expo?.modules?.SolaraPages?.devPages" });
    assert.equal(await evaluate('return expo.modules.SolaraCEF.ensureProfile("")'), true);
    assert.equal(await evaluate('return expo.modules.SolaraCEF.ensureProfile(' + jsLiteral(otherEngine) + ')'), true);
    assert.ok(hasURL(await rows(""), older));
    assert.ok(hasURL(await rows(otherEngine), older));
  });


  await rep.check("repeating the same Safari history import after relaunch preserves the original visits", async () => {
    const archive = fileURLToPath(new URL("../../../packages/import/fixtures/safari/Safari Export.zip", import.meta.url));
    const drive = (name, arg = null) =>
      evaluate(`return expo.modules.SolaraSettings.devImport(${jsLiteral(name)}, ${jsLiteral(arg)})`);
    const load = async () => {
      await evaluate('ac.runCommand({ command: "importBrowserData", arg: null, windowId: null }); return true;');
      await until("import window did not open", async () => (await drive("state")).step === "choose");
      await drive("target", "default");
      const receipt = await app.eval(`return expo.modules.SolaraSettings.devImport("safariExport", ${jsLiteral(archive)})`, { timeout: 25_000 });
      assert.equal(receipt.step, "done");
      return receipt.counts.history;
    };
    const imported = async () => {
      const result = await evaluate('return expo.modules.SolaraCEF.engineCall("ac_history_query", "", "{}")');
      return JSON.parse(result).entries.filter((row) => row.u === "https://newest.safari.example/" || row.u === "https://www.apple.example/maps/")
        .map((row) => [row.u, row.n, row.v]).sort();
    };
    assert.equal(await load(), 2);
    const original = await imported();
    assert.equal(original.length, 2);
    assert.ok(original.every((row) => row[2].length === 1));
    await app.quit();
    app = await launch(resolve(appPath), { data: join(scratch, "data"), keepData: true });
    await app.ready({ test: "return !!globalThis.expo?.modules?.SolaraSettings?.devImport" });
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
    const migrationReady = () => until("Default did not finish evaluating legacy history", () =>
      evaluate('return expo.modules.SolaraSettings.historyMigrationStatus().then(({ ready }) => ready.includes(""))'));
    const visits = async (url) => {
      const result = await evaluate('return expo.modules.SolaraCEF.engineCall("ac_history_query", "", "{}")');
      const row = JSON.parse(result).entries.find((entry) => entry.u === url);
      return row ? [row.n, [...row.v].sort((a, b) => a - b)] : null;
    };
    const expected = [visitTimes.length, visitTimes];

    app = await open({ "history.json": fixture });
    await migrationReady();
    assert.deepEqual(await visits(removed), expected);
    assert.deepEqual(await visits(retained), expected);
    assert.equal(readFileSync(source, "utf8"), fixture);

    const id = await evaluate("return Object.keys(ac.store.getState().windows)[0]");
    await evaluate(`const id = ${jsLiteral(id)}; ac.store.getState().setFocusedWindow(id);
      ac.pages.openInternalPage("history", id); return true`);
    await until("migrated row did not appear in History", async () => {
      const result = await evaluate("return expo.modules.SolaraPages.devPages()");
      return JSON.parse(result).pages.some((page) => page.kind === "history" && hasURL(page.shown, removed));
    });
    assert.equal(await evaluate(`return expo.modules.SolaraPages.devHistoryMutation(${jsLiteral(id)}, "remove", ${jsLiteral(removed)})`), true);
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
