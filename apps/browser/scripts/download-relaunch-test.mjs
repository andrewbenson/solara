import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { launchWithReactNative as launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const [appArg, mode] = process.argv.slice(2);
const clockRollback = mode === "--clock-rollback";
if (!appArg) throw new Error("usage: node download-relaunch-test.mjs <Debug Solara.app>");

const scratch = mkdtempSync(join(tmpdir(), "ac-download-relaunch-"));
const data = join(scratch, "data");
const downloads = join(scratch, "downloads");
mkdirSync(downloads);
const rep = reporter(join(scratch, "download-relaunch-test.log"), { name: "download-relaunch-test" });
const server = createServer((req, res) => {
  const name = req.url.slice(1);
  res.writeHead(200, {
    "content-type": "application/octet-stream",
    "content-disposition": `attachment; filename="${name}"`,
    "content-length": name === "interrupted.bin" ? 104857600 : 65536,
  });
  if (name === "interrupted.bin") {
    res.write(Buffer.alloc(65536, 7));
    const timer = setTimeout(() => res.destroy(), 1500);
    res.on("close", () => clearTimeout(timer));
  } else {
    res.end(Buffer.alloc(65536, 7));
  }
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const base = `http://127.0.0.1:${server.address().port}/`;
const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [{ id: "a", url: "about:blank", title: "BLANK" }],
});

let app;
const start = (first) => launch(resolve(appArg), {
  data, fresh: first, session: first ? fixture : undefined, onboarded: true, probe: true,
  env: { SOLARA_DOWNLOADS_DIR: downloads },
  ready: "return !!ac.store.getState().windows.w1",
});
const ac = fileURLToPath(new URL("../../../scripts/agent/ac", import.meta.url));
const quit = () => {
  const result = execFileSync(process.execPath, [ac, "quit", data], {
    env: { ...process.env, AC_KEEP_DATA: "1" }, encoding: "utf8", timeout: 40000,
  });
  app = null;
  return JSON.parse(result).how;
};
const state = () => app.eval(`return ac.store.getState().downloads;`);
const open = (name, windowId = "w1") => app.eval(`ac.store.getState().newTab(${JSON.stringify(windowId)}, { url: ${JSON.stringify(base + name)} }); return true;`);
async function until(label, read, predicate, ms = 15000) {
  const deadline = Date.now() + ms;
  let last;
  do {
    last = await read();
    if (predicate(last)) return last;
    await sleep(150);
  } while (Date.now() < deadline);
  assert.fail(`${label}: ${JSON.stringify(last)}`);
}
const find = (name, expected) => until(name, state, (rows) => rows.some((d) => d.filename === name && d.state === expected))
  .then((rows) => rows.find((d) => d.filename === name && d.state === expected));

try {
  await rep.check(clockRollback ? "clock rollback cannot restore the removed Chromium download"
    : "relaunch keeps finished and interrupted downloads once without showing completion UI", async () => {
    app = await start(true);
    await open("finished.bin");
    const finished = await find("finished.bin", "finished");
    await open("removed.bin");
    const removed = await find("removed.bin", "finished");
    await app.eval(`ac.store.getState().removeDownload(${JSON.stringify(removed.id)}); return true;`);
    await open("interrupted.bin");
    const interrupted = await find("interrupted.bin", "failed");
    const privateWindow = await app.eval(`
      const before = ac.store.getState().windowOrder;
      ac.store.getState().createWindow({ incognito: true, profileId: "default" });
      return ac.store.getState().windowOrder.find((id) => !before.includes(id));
    `);
    assert.ok(privateWindow);
    await open("private.bin", privateWindow);
    const privateURL = base + "private.bin";
    const privateRows = await until("the private download", state, (rows) => rows.some((d) => d.url === privateURL && d.offTheRecord));
    const privateDownload = privateRows.find((d) => d.url === privateURL && d.offTheRecord);
    assert.equal(quit(), "quit");
    const history = join(data, "Chromium", "Default", "History");
    const sqlite = (db, sql, readOnly = false) => execFileSync("/usr/bin/sqlite3", [
      ...(readOnly ? ["-readonly"] : []), db, sql,
    ], { encoding: "utf8", timeout: 5000 }).trim();
    const engineIds = sqlite(history, "SELECT guid FROM downloads", true).split("\n");
    assert.ok(engineIds.includes(finished.id), "Chromium persisted the finished item");
    assert.ok(engineIds.includes(removed.id), "Chromium still lists the item removed from Solara");
    assert.ok(!engineIds.includes(privateDownload.id), "the private item stayed out of Chromium history");
    const guid = /^[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}$/i;
    assert.match(finished.id, guid);
    assert.match(removed.id, guid);
    assert.equal(sqlite(join(data, "solara.sqlite"),
      `UPDATE download SET id = 'saved-legacy', payload = json_set(payload, '$.id', 'saved-legacy') WHERE id = '${finished.id}'; SELECT changes();`),
    "1", "the retained row was saved under a legacy alias");
    if (clockRollback) {
      assert.equal(sqlite(history,
        `UPDATE downloads SET start_time = start_time + 86400000000, end_time = end_time + 86400000000 WHERE guid = '${removed.id}'; SELECT changes();`),
      "1", "the removed Chromium row is now dated after the next launch");
    }
    app = await start(false);

    await find("finished.bin", "finished");
    const magnet = () => app.eval(`return globalThis.expo.modules.SolaraHosted.downloadMagnet("w1").then(JSON.parse);`);
    await until("download magnet mounted", magnet, (value) => value?.inWindow);
    await until("the finished item recovered its Chromium GUID", state, (rows) => rows.some((d) => d.id === finished.id), 12000);
    const rows = await state();
    assert.ok(rows.every((row) => row.id !== removed.id), "the removed Chromium GUID stayed out of the Store");
    assert.deepEqual(rows.map(({ id, filename, state }) => ({ id, filename, state })), [
      { id: interrupted.id, filename: "interrupted.bin", state: "failed" },
      { id: finished.id, filename: "finished.bin", state: "finished" },
    ]);
    assert.equal((await magnet()).flights, 0);
    assert.equal(await app.eval(`return !!ac.store.getState().windowUi.w1?.downloadsOpen;`), false);
    return { downloads: rows.length, flights: 0 };
  });
} finally {
  try {
    if (app) quit();
  } finally {
    server.closeAllConnections();
    server.close();
  }
}
process.exit(rep.summary() ? 0 : 1);
