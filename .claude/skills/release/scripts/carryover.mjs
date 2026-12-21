import { workspace } from "./carryover-state.mjs";
import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { homedir } from "node:os";
import { fileURLToPath } from "node:url";
import { launch, listenerPids, session, sleep } from "../../../../scripts/lib/instance.mjs";

const [phase, app, home, port, origin, extra, out] = process.argv.slice(2);
const creating = phase === "create";
const copied = phase === "non-default";
const archive = existsSync(join(app, "Contents/Resources/main.jsbundle"));
const bundle = execFileSync("plutil", ["-extract", "CFBundleIdentifier", "raw", join(app, "Contents/Info.plist")], { encoding: "utf8" }).trim();
assert.match(bundle, /^network\.benson\.solara\.(carryover|rollback)$/);
assert.match(origin, /^http:\/\/127\.0\.0\.1:\d+$/);
assert.ok(["create", "read", "non-default", "use", "back"].includes(phase));
assert.deepEqual(listenerPids(port), []);
const standard = join(home, "Library/Application Support", bundle);
const data = copied ? extra : standard;
const engine = join(data, "Chromium");
const json = (file) => JSON.parse(readFileSync(file, "utf8"));
const save = (report) => writeFileSync(out, JSON.stringify(report, null, 2), { mode: 0o600 });
const baseline = creating ? null : json(["read", "back"].includes(phase) ? extra : join(dirname(out), "created.json"));
const extended = creating ? archive : baseline.extended;
const sql = (file, query) => execFileSync("sqlite3", ["-readonly", file, query], { encoding: "utf8", timeout: 5000 }).trim();
const fixtures = [
  { name: "Personal", page: "page1.html", prefix: "p", user: "alice", key: "18" },
  { name: "Work", page: "work.html", prefix: "w", user: "bob", key: "19" },
];
const rows = (table) => Object.values(table);
function evidence() {
  const state = workspace(data);
  const profiles = state.profileOrder.map((id) => state.profiles[id].name);
  assert.deepEqual(profiles, ["Personal", "Work"]);
  const tabs = rows(state.tabs).filter((tab) => tab.url?.startsWith(origin + "/")).map((tab) => state.profiles[tab.profileId].name + " " + tab.url).sort();
  const settings = Object.fromEntries(["appearance", "sidebarWidth", "newTabPosition"].map((k) => [k, state.settings[k]]));
  assert.deepEqual(settings, { appearance: "dark", sidebarWidth: 244, newTabPosition: "bottom" });
  assert.ok(tabs.includes("Personal " + origin + "/page2.html"));
  const result = { profiles, tabs, settings };
  for (const { name, page, prefix, user } of fixtures) {
    const id = state.profileOrder[profiles.indexOf(name)];
    const profileId = state.profiles[id].dataId ?? id;
    assert.match(profileId, /^[a-zA-Z0-9_-]+$/);
    const profile = join(engine, profileId === "default" ? "Default" : "Profile " + profileId);
    assert.ok(tabs.includes(name + " " + origin + "/" + page), name + " tab missing");
    assert.ok(sql(join(profile, "History"), `SELECT count(*) FROM urls WHERE url='${origin}/${page}'`) > 0, name + " history missing");
    const cookies = sql(join(profile, "Cookies"), `SELECT name FROM cookies WHERE host_key='127.0.0.1' AND name IN ('${prefix}_persist','${prefix}_session') AND substr(encrypted_value,1,3)=x'763130' ORDER BY name`);
    assert.ok(cookies.includes(prefix + "_persist"), name + " encrypted cookie missing");
    if (copied) assert.equal(cookies, prefix + "_persist\n" + prefix + "_session");
    if (extended) {
      const encrypted = sql(join(profile, "Login Data"), `SELECT hex(password_value) FROM logins WHERE username_value='${user}'`);
      assert.match(encrypted, /^763130[0-9A-F]{32,}$/);
      result[name + " login"] = createHash("sha256").update(encrypted).digest("hex");
      if (id === "default") {
        const preferences = json(join(profile, "Preferences"));
        const prefs = preferences.profile;
        const grants = prefs.content_settings.exceptions.notifications;
        assert.ok(Object.entries(grants).some(([site, grant]) => site.startsWith(origin + ",") && grant.setting === 1), "notification grant missing");
        const zoom = JSON.stringify(preferences.partition?.per_host_zoom_levels ?? prefs.content_settings.exceptions.zoom_levels ?? prefs.per_host_zoom_levels ?? {});
        assert.ok(zoom.includes("127.0.0.1"), "host zoom missing");
        result.zoom = zoom;
        const web = join(profile, "Web Data");
        const address = sql(web, "SELECT value FROM address_type_tokens WHERE value IN ('Ada Lovelace','London') ORDER BY value");
        assert.equal(address, "Ada Lovelace\nLondon");
        const secure = join(profile, "Secure Preferences");
        const extensions = [join(profile, "Preferences"), secure].filter(existsSync).flatMap((file) => Object.values(json(file).extensions?.settings ?? {}));
        assert.ok(extensions.some((item) => (item.path?.endsWith("/extension") || item.manifest?.name === "SolaraCore spike extension") && !(Array.isArray(item.disable_reasons) ? item.disable_reasons.length : item.disable_reasons) && item.state !== 0), "fixture extension missing or disabled");
      }
      const chromium = join(profile, "Bookmarks");
      const owned = join(data, "bookmarks.json");
      const bookmarks = existsSync(chromium) ? JSON.stringify(json(chromium).roots) : "";
      const nodes = existsSync(owned) ? Object.values(json(owned).bookmarks?.nodes ?? {}) : [];
      const mark = name === "Work" ? "work.html" : "page2.html";
      assert.ok(bookmarks.includes(origin + "/" + mark) || nodes.some((n) => n.profileId === id && n.url === origin + "/" + mark), name + " bookmark missing");
    }
  }
  return result;
}

mkdirSync(data, { recursive: true, mode: 0o700 });
if (creating && archive) {
  execFileSync(process.execPath, [fileURLToPath(new URL("./archived-carryover.mjs", import.meta.url)), ...process.argv.slice(2)], { stdio: "inherit", timeout: 250000 });
  save({ extended, persisted: evidence() });
  process.exit(0);
}
if (copied) {
  assert.notEqual(realpathSync(data), realpathSync(standard));
  assert.deepEqual(evidence(), baseline.persisted);
}
const seed = creating ? session({
  profiles: ["Personal", "Work"],
  settings: { appearance: "dark", sidebarWidth: 244, newTabPosition: "bottom" },
  tabs: [{ id: "one", url: origin + "/page1.html" }, { id: "two", url: origin + "/page2.html" }, { id: "work", profileId: "work", url: origin + "/work.html" }],
}) : undefined;
const beforeLaunch = phase === "back" ? workspace(data) : null;
const instance = await launch(app, {
  data, port, js: "none", ready: false, session: seed, onboarded: creating, keepData: true, files: creating ? { ".new-tabs-top-0.4.1": "1" } : undefined,
  log: join(dirname(out), phase + ".app.log"), switches: "--disable-backgrounding-occluded-windows",
  env: { HOME: home, CFFIXED_USER_HOME: home, SOLARA_REACT_NATIVE: null, SOLARA_ACCEPT_EXTERNAL_URLS: "1" },
});
const pid = String(instance.pid);
const tool = (name, ...args) => execFileSync(process.env[name], [pid, ...args], { timeout: 15000 });
async function storage(page, prefix, write) {
  const tab = await instance.page((target) => target.url === origin + "/" + page, { timeout: 30000 });
  try {
    for (let n = 0; n < 100; n++) {
      if (await tab.eval(`location.origin === ${JSON.stringify(origin)} && document.readyState === "complete"`).catch(() => false)) break;
      await sleep(100);
    }
    if (write) await tab.eval(`document.cookie = "${prefix}_persist=yes; max-age=31536000; path=/"; document.cookie = "${prefix}_session=yes; path=/"; localStorage.setItem("${prefix}_ls", "yes"); true`);
    const value = await tab.eval(`({ origin: location.origin, saved: localStorage.getItem("${prefix}_ls"), cookies: document.cookie.split(/;\\s*/) })`);
    assert.equal(value.origin, origin);
    assert.equal(value.saved, "yes", page + " localStorage");
    assert.equal(value.cookies.includes(prefix + "_persist=yes"), !copied, page + " persistent cookie");
    if (phase !== "back") assert.equal(value.cookies.includes(prefix + "_session=yes"), !copied, page + " session cookie");
    if (copied) {
      await tab.send("Input.dispatchMouseEvent", { type: "mousePressed", button: "left", x: 10, y: 10, clickCount: 1 });
      await tab.send("Input.dispatchMouseEvent", { type: "mouseReleased", button: "left", x: 10, y: 10, clickCount: 1 });
      await sleep(1000);
      assert.equal(await tab.eval('document.querySelector("input[type=password]")?.value === ""'), true, page + " copied password autofill");
    }
  } finally { tab.close(); }
}
async function verifyFilters() {
  const url = "chrome-extension://fajbdaomknpkicfjcpipdmcpoamdmilh/1p-filters.html";
  const page = await instance.page((target) => target.url === origin + "/page1.html");
  try {
    await page.send("Page.navigate", { url });
    for (let i = 0; i < 100; i++) {
      if (await page.eval("typeof vAPI !== 'undefined' && !!vAPI.messaging").catch(() => false)) break;
      await sleep(150);
    }
    const result = await page.send("Runtime.evaluate", { returnByValue: true, awaitPromise: true, expression: `(async () => {
      const send = what => vAPI.messaging.send("dashboard", { what });
      const filters = await send("readUserFilters");
      const settings = await send("userSettings");
      const list = await send("getWhitelist");
      return [filters.content, filters.enabled, settings.advancedUserEnabled, list.whitelist.includes("carryover.example")];
    })()` });
    assert.deepEqual(result.result.value, ["||carryover-ads.example^\n##.carryover-banner", true, true, true]);
  } finally {
    try { await page.send("Page.navigate", { url: origin + "/page1.html" }); } finally { page.close(); }
  }
  await storage("page1.html", "p", false);
}
try {
  await instance.page((target) => target.url.startsWith(origin + "/"), { timeout: 30000 }).then((tab) => tab.close());
  for (const { page, key, prefix } of [...fixtures].reverse()) {
    tool("CARRYOVER_KEYS", key, "t");
    await sleep(1200);
    if (phase === "back" && prefix === "p") {
      await storage("page3.html", "n", false);
      const all = Object.values(beforeLaunch.tabs);
      const order = Object.values(beforeLaunch.windows ?? {})[0]?.tabIds;
      const personal = (order ? order.map((id) => all.find((tab) => tab.id === id)) : all).filter((tab) => tab?.profileId === "default");
      const index = personal.findIndex((tab) => tab.url === origin + "/page1.html");
      assert.ok(index >= 0 && index < 8);
      tool("CARRYOVER_KEYS", String([18, 19, 20, 21, 23, 22, 26, 28][index]), "c");
    }
    await storage(page, prefix, creating);
  }
  if (extended && !copied) await verifyFilters();
  if (phase === "use") {
    tool("CARRYOVER_GURL", origin + "/page3.html");
    await storage("page3.html", "n", true);
  }
  const tree = [pid];
  for (const parent of tree) {
    try { tree.push(...execFileSync("pgrep", ["-P", parent], { encoding: "utf8" }).trim().split(/\s+/).filter(Boolean)); } catch (error) { if (error.status !== 1) throw error; }
  }
  const listed = spawnSync("lsof", ["-p", tree.join(","), "-Fn"], { encoding: "utf8", maxBuffer: 16 << 20 });
  assert.ok(!listed.error && listed.status <= 1, "lsof failed");
  const opened = listed.stdout.split("\n");
  assert.ok(opened.some((line) => line.startsWith("n" + realpathSync(engine) + "/")), "scratch Chromium profile was not opened");
  for (const folder of ["Application Support", "Caches"])
    assert.ok(!opened.some((line) => line.startsWith("n" + join(homedir(), "Library", folder, "com.solara"))), "real Solara folder opened");
  if (phase !== "back") assert.doesNotMatch(instance.output(), /\[launch\] Starting React Native/);
} finally {
  try {
    tool("CARRYOVER_QUIT");
    for (let i = 0; i < 60 && instance.alive; i++) await sleep(500);
    assert.ok(!instance.alive, "quit Apple event timed out");
  } finally { if (instance.alive) instance.kill("SIGKILL"); }
}
if (!copied) {
  const persisted = evidence();
  if (!creating) {
    const wanted = structuredClone(baseline.persisted);
    if (phase === "use") wanted.tabs = [...wanted.tabs, "Personal " + origin + "/page3.html"].sort();
    assert.deepEqual(persisted, wanted);
  }
  save({ persisted, extended });
} else save({ isolated: true });
console.log(`PASS  ${phase} profile storage, isolation and clean quit`);
