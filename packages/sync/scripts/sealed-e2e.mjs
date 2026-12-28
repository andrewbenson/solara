#!/usr/bin/env node
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { identity } from "../../../scripts/lib/identity.mjs";
import { launch, reporter, sleep } from "../../../scripts/lib/instance.mjs";
import { fixtureFingerprint } from "./sync-suite.mjs";
import { syncProbe, syncReady } from "./sync-probe.mjs";

const HELP = `sealed-e2e: password sync across the SOLARA_SYNC_REDESIGN switch, between hidden instances of one build.

  node packages/sync/scripts/sealed-e2e.mjs [<Debug app> [work dir]]

Fresh instances start with sealing off and on. They converge and exchange edits, including a trailing slash
realm and the literal "s1.abc". Relaunching without the switch recovers sealing from local data and keeps all
passwords. A deletion made before enabling sealing goes out after relaunch; a held mass change stays held
across a relaunch; Stop Syncing in the middle of a cycle shows no fault and changes no password.`;
if (process.argv.includes("-h") || process.argv.includes("--help")) {
  console.log(HELP);
  process.exit(0);
}

const repo = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../..");
const APP = path.resolve(process.argv[2] ?? `${repo}/apps/browser/build-sync/Build/Products/Debug/${identity("FULL_PRODUCT_NAME")}`);
const WORK = path.resolve(process.argv[3] ?? `${process.env.TMPDIR ?? "/tmp"}/ac-sealed-e2e`);
const FOLDER = `${WORK}/folder`;

fs.rmSync(WORK, { recursive: true, force: true });
fs.mkdirSync(FOLDER, { recursive: true });
const report = reporter(`${WORK}/sealed-e2e.log`, { name: "sealed e2e" });
const note = report.log;
const check = (name, ok, detail = "") => report.record(name, { error: ok ? null : detail || "the assertion failed" });
const text = (x) => JSON.stringify(x);

const apps = {};
async function quit(name) {
  await apps[name]?.quit();
  delete apps[name];
}
async function start(name, redesign, { recoverSealing = false } = {}) {
  if (apps[name]) await quit(name);
  apps[name] = await launch(APP, {
    data: `${WORK}/${name}`, probe: true, ready: false,
    env: { SOLARA_SYNC_DEFAULT_FOLDER: FOLDER, SOLARA_TEST_REAUTH: "granted", SOLARA_SYNC_REDESIGN: redesign ? "1" : null },
  });
  note(`${name}: pid ${apps[name].pid}, redesign ${redesign}, log ${apps[name].log}`);
  await syncReady(apps[name], async (sync) => Number.isInteger((await sync.ownership()).cycles));
  if (recoverSealing) {
    return syncReady(apps[name], async (sync) => (await sync.run("sealed")).sealed === true);
  }
  const sealing = (await driver(name).run("sealed")).sealed;
  if (sealing !== redesign) throw new Error(`${name}: expected sealing ${redesign}, got ${sealing}`);
}

const driver = (name) => syncProbe(apps[name]);
const sync = async (...names) => {
  for (const name of names) await driver(name).sync();
};
const save = async (name, origin, username, secret) => {
  await driver(name).run("deletePassword", { origin, username });
  return driver(name).run("savePassword", { origin, username, secret });
};
const remove = (name, origin, username) => driver(name).run("deletePassword", { origin, username });
const passwords = async (name) => {
  const { items } = await driver(name).run("passwordEvidence");
  if (!items) throw new Error(`${name}: password evidence is unavailable`);
  return items.map(({ origin, username, digest }) => ({ origin, username, digest }));
};
const status = (name) => driver(name).state();
const fileCount = () => fs.readdirSync(FOLDER, { recursive: true }).filter((f) => String(f).endsWith(".nns")).length;

async function until(what, test, names, timeout = 150_000) {
  const end = Date.now() + timeout;
  while (Date.now() < end) {
    const result = await test();
    if (result) return result;
    await sync(...names);
    await sleep(1500);
  }
  throw new Error(`timed out: ${what}`);
}

const BANK = "https://nne2e-bank.example";
const MAIL = "https://nne2e-mail.example";
const has = async (name, entry) => (await passwords(name)).some(({ digest }) => digest === fixtureFingerprint(entry));
const mass = async (name) => (await passwords(name)).filter(({ origin, username, digest }) => {
  const number = /^https:\/\/nne2e-mass([0-7])\.example$/.exec(origin)?.[1];
  return number !== undefined && username === "m" && digest === fixtureFingerprint(`${origin} m=mass-${number}`);
}).length;
const heldCount = async (name) => Math.max(0, ...((await status(name)).heldPasswords ?? []).map(({ count }) => count));


try {
  await start("A", false);
  await start("B", true);
  check("A, with sealing off, turns on sync", (await driver("A").create()).ok);
  const phrase = (await driver("A").words()).join(" ");
  await sync("A");
  check("B, with sealing on, joins", (await driver("B").recover(phrase)).ok);

  await save("A", BANK, "alice", "from-old-A");
  await save("B", MAIL, "bob", "from-new-B");
  await until("both logins on both Macs", async () => (await passwords("A")).length === 2 && (await passwords("B")).length === 2, ["A", "B"]);
  let [a, b] = [await passwords("A"), await passwords("B")];
  check("unsealed and sealed Macs converge", text(a) === text(b) && a.some(({ digest }) => digest === fixtureFingerprint(`${BANK} alice=from-old-A`)) && a.some(({ digest }) => digest === fixtureFingerprint(`${MAIL} bob=from-new-B`)), text({ a, b }));
  await save("B", BANK, "alice", "changed-on-new-B");
  await until("B's change reaches A", () => has("A", `${BANK} alice=changed-on-new-B`), ["B", "A"]);
  await save("A", MAIL, "bob", "changed-on-old-A");
  await until("A's change reaches B", () => has("B", `${MAIL} bob=changed-on-old-A`), ["A", "B"]);
  check("edits go both ways between the Macs", true);

  await save("B", "https://nne2e-slash.example/", "carol", "slash-realm");
  await save("B", "https://nne2e-literal.example", "dave", "s1.abc");
  await until("the slash realm and the literal reach A", async () => (await has("A", "https://nne2e-slash.example carol=slash-realm")) && (await has("A", "https://nne2e-literal.example dave=s1.abc")), ["B", "A"]);
  check("a realm saved with a trailing slash syncs", true);
  check('a password that reads "s1.abc" arrives as written', await has("A", "https://nne2e-literal.example dave=s1.abc"));
  await sync("B", "A", "B");
  const settled = fileCount();
  await sync("B", "A", "B", "A");
  const quiet = await status("B");
  check("and B settles: nothing pending, no fault, no files written while nothing changes", fileCount() === settled && quiet.pending === 0 && !quiet.error && !quiet.passwordsError, text({ settled, now: fileCount(), quiet }));

  b = await passwords("B");
  await start("B", false, { recoverSealing: true });
  await sync("B", "A", "B");
  const back = await passwords("B");
  check("B recovers sealing without the switch and keeps every password", text(back) === text(b), text({ b, back }));
  check("and its sync isn't stalled", (await status("B")).status !== "stalled", text(await status("B")));

  await remove("A", MAIL, "bob");
  await start("A", true);
  await until("A's deletion, made before enabling sealing, reaches B", async () => !(await passwords("B")).some(({ origin, username }) => origin === MAIL && username === "bob"), ["A", "B"]);
  check("a deletion made before enabling sealing and never published goes out after it", !(await passwords("A")).some(({ origin, username }) => origin === MAIL && username === "bob"));

  await start("B", true);
  for (let i = 0; i < 8; i++) await save("B", `https://nne2e-mass${i}.example`, "m", `mass-${i}`);
  await until("the eight logins reach A", async () => (await mass("A")) === 8, ["B", "A"]);
  for (let i = 0; i < 8; i++) await remove("A", `https://nne2e-mass${i}.example`, "m");
  await until("A holds its mass deletion", async () => (await heldCount("A")) >= 8, ["A"], 90_000);
  await start("A", true);
  await sync("A", "B", "A");
  await syncReady(apps.A, async (sync) => Array.isArray((await sync.state()).heldPasswords));
  check("a held mass change stays held across a relaunch", (await heldCount("A")) >= 8, text(await status("A")));
  check("and none of it reaches B", (await mass("B")) === 8, text(await passwords("B")));

  b = await passwords("B");
  const cycling = driver("B").sync();
  await driver("B").run("stop");
  await cycling;
  await sleep(2000);
  const stopped = await status("B");
  check("Stop Syncing in the middle of a cycle shows no fault", !stopped.enabled && stopped.status !== "stalled" && !stopped.error, text(stopped));
  check("and changes no password here", text(await passwords("B")) === text(b), text({ b, after: await passwords("B") }));
} catch (error) {
  check("the run finished", false, error.stack);
} finally {
  await Promise.all(Object.keys(apps).map((name) => quit(name).catch((e) => note(`quit ${name}: ${e.message}`))));
  process.exitCode = report.summary() ? 0 : 1;
}
