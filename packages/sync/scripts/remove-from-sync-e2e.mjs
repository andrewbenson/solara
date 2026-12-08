#!/usr/bin/env node
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, sleep } from "../../../scripts/lib/instance.mjs";
import { syncProbe, syncReady } from "./sync-probe.mjs";

if (!process.argv[2] || resolve(process.argv[2]).startsWith("/Applications/")) {
  console.error("usage: METRO_PORT=<port> node packages/sync/scripts/remove-from-sync-e2e.mjs <Debug app under apps/browser/build-*>");
  process.exit(2);
}
const APP = resolve(process.argv[2]);
const METRO_PORT = Number(process.env.METRO_PORT ?? 8081);
const WORK = mkdtempSync(join(tmpdir(), "ac-remove-from-sync-"));
const FOLDER = join(WORK, "folder");
mkdirSync(FOLDER);
const results = [];
const apps = {};
const log = (...a) => console.log(...a);
const check = (name, ok, detail) => {
  results.push({ name, ok: !!ok, detail });
  log(`${ok ? "PASS" : "FAIL"} ${name}${detail === undefined ? "" : ` :: ${JSON.stringify(detail).slice(0, 600)}`}`);
};
const driver = (name) => syncProbe(apps[name]);
const sync = async (...names) => {
  for (const name of names) await driver(name).sync();
};
const rows = async (name) => (await driver(name).state()).remoteProfiles ?? [];
const profileNames = async (name) => (await driver(name).run("profileNames")).profiles;
const doc = (name) => JSON.parse(readFileSync(join(apps[name].data, "sync.json"), "utf8"));

async function start(name) {
  apps[name] = await launch(APP, {
    data: join(WORK, name),
    metroPort: METRO_PORT,
    env: { SOLARA_SYNC_DEFAULT_FOLDER: FOLDER, SOLARA_TEST_REAUTH: "granted" },
    ready: false, probe: true,
  });
  await syncReady(apps[name], async (sync) => Number.isInteger((await sync.ownership()).cycles));
  log(`${name}: pid ${apps[name].pid}, log ${apps[name].log}`);
}

async function settingsShot(name) {
  const { number } = await driver(name).run("openSettings");
  await sleep(3000);
  const windows = (await apps[name].probe("state.snapshot", { windowId: "settings" })).windows;
  const file = join(WORK, `${name}-settings.png`);
  if (number && windows.some((window) => window.visible)) {
    try {
      execFileSync("timeout", ["20", "screencapture", "-x", "-o", "-l", String(number), file]);
    } catch (error) {
      log(`screencapture ${name}: ${error.message}`);
    }
  }
  return { windows, number, file };
}

try {
  await start("A");
  await driver("A").run("createProfiles");
  check("A turns on sync", (await driver("A").create()).ok);
  const phrase = (await driver("A").words()).join(" ");
  await sync("A", "A");

  await start("B");
  check("B joins", (await driver("B").recover(phrase)).ok);
  for (let i = 0; i < 6; i++) {
    await sync("A", "B");
    if ((await rows("B")).length >= 3) break;
    await sleep(1000);
  }
  const before = await rows("B");
  const named = (list, n) => list.find((r) => r.name === n);
  check("B offers Work, Home and Kids with a removal", ["RFS Work", "RFS Home", "RFS Kids"].every((n) => named(before, n)?.removal), before);
  check("Home's removal names Kids too", JSON.stringify(named(before, "RFS Home")?.removal?.names) === JSON.stringify(["RFS Home", "RFS Kids"]), named(before, "RFS Home"));
  const localRows = Object.keys(doc("B").profiles ?? {}).length;
  check("B's own profiles aren't remote rows, so they have no Remove from Sync…", !before.some((r) => r.name === "Personal") && localRows >= 1, { localRows });

  log("settings on B", JSON.stringify(await settingsShot("B")));
  log("settings on A", JSON.stringify(await settingsShot("A")));

  const stale = await driver("B").run("removeProfile", { id: named(before, "RFS Work").syncId, token: "stale" });
  check("a stale confirmation is refused", stale.ok === false);

  const id = (await profileNames("A")).find((profile) => profile.name === "RFS Work").id;
  const deleted = await driver("A").run("deleteProfile", { id });
  check("A deletes Work locally through Settings", deleted.deleted === true);
  await sync("A", "A");
  const work = named(await rows("B"), "RFS Work");
  check("B still offers Work after local deletion", !!work?.removal);
  check("B removes Work from sync", (await driver("B").run("removeProfile", { id: work.syncId, token: work.removal.token })).ok);
  check("the row goes away at once", !named(await rows("B"), "RFS Work"));
  for (let i = 0; i < 4; i++) await sync("B", "A");
  const record = await driver("A").run("profileRecord", { id: work.syncId });
  check("A gets the tombstone for Work", record.found && record.deleted);
  const aProfiles = await profileNames("A");
  const homeId = doc("A").profiles[aProfiles.find((profile) => profile.name === "RFS Home").id]?.syncId;
  const homeRow = named(await rows("B"), "RFS Home");
  check("Home stays offered on B", homeRow?.syncId === homeId);
  check("A keeps Home and Kids", ["RFS Home", "RFS Kids"].every((name) => aProfiles.some((profile) => profile.name === name)));
  check("B's request settles", !(doc("B").removing?.length));
} catch (error) {
  check("driver", false, String(error?.stack ?? error));
} finally {
  for (const app of Object.values(apps)) await app.quit().catch((e) => log(`quit: ${e.message}`));
  const failed = results.filter((r) => !r.ok).length;
  writeFileSync(join(WORK, "results.json"), JSON.stringify(results, null, 2));
  log(`DONE ${results.length - failed}/${results.length} passed; work ${WORK}`);
  process.exit(failed ? 1 : 0);
}
