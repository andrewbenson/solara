import { execFileSync, execSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { launchWithReactNative as launch, listenerPids, sleep } from "../../../../scripts/lib/instance.mjs";

const [phase, app, home, port, origin, extra, out] = process.argv.slice(2);
const here = path.dirname(new URL(import.meta.url).pathname);
const bundleId = execFileSync("/usr/libexec/PlistBuddy", ["-c", "Print :CFBundleIdentifier", `${app}/Contents/Info.plist`]).toString().trim();
const version = execFileSync("/usr/libexec/PlistBuddy", ["-c", "Print :CFBundleShortVersionString", `${app}/Contents/Info.plist`]).toString().trim();
const defaultDocs = path.join(home, "Library/Application Support", bundleId);
const nonDefault = phase === "non-default";
const docs = nonDefault ? extra : defaultDocs;
const checkName = "Safe Storage default-dir gate: copied v10 passwords and cookies stay unreadable off the default directory";
const fixtures = [
  { name: "Personal", page: "page1.html", username: "alice", prefix: "p" },
  { name: "Work", page: "work.html", username: "bob", prefix: "w" },
];
let instance = null;
const alive = () => !!instance && !instance.exited;
setTimeout(() => { console.error("carryover: no result in 240 s"); try { instance?.kill(); } catch {} process.exit(3); }, 240_000).unref();

if (listenerPids(port).length) { console.error(`carryover: port ${port} is taken`); process.exit(4); }
fs.mkdirSync(docs, { recursive: true });
const previousBuild = phase === "create" || phase === "back";
if (previousBuild && !fs.existsSync(path.join(docs, "onboarding.json")))
  fs.writeFileSync(path.join(docs, "onboarding.json"), JSON.stringify({ version: 1, completedAt: Date.now(), introMusicMuted: true }));
const dataDirectory = path.join(docs, "Chromium");

function verifyCopiedV10Rows() {
  const readRows = (db, sql) => fs.existsSync(db) ? execFileSync("sqlite3", ["-readonly", db, sql], { encoding: "utf8", timeout: 5000 }).trim() : "";
  const workDirs = fs.readdirSync(dataDirectory, { withFileTypes: true })
    .filter((entry) => entry.isDirectory() && entry.name.startsWith("Profile ")).map((entry) => entry.name);
  for (const { name, username, prefix } of fixtures) {
    const dirs = name === "Personal" ? ["Default"] : workDirs;
    const seeded = dirs.some((dir) => {
      const profile = path.join(dataDirectory, dir);
      const password = readRows(path.join(profile, "Login Data"),
        `SELECT CAST(substr(password_value, 1, 3) AS TEXT) FROM logins WHERE username_value = '${username}';`);
      const cookies = readRows(path.join(profile, "Cookies"),
        `SELECT name, CAST(substr(encrypted_value, 1, 3) AS TEXT) FROM cookies WHERE host_key = '127.0.0.1' AND name IN ('${prefix}_persist', '${prefix}_session') ORDER BY name;`);
      return password === "v10" && cookies === `${prefix}_persist|v10\n${prefix}_session|v10`;
    });
    if (!seeded) throw new Error(`${name}'s copied fixture is missing v10 password or cookie rows`);
  }
}

try {
  if (nonDefault) {
    if (fs.realpathSync(docs) === fs.realpathSync(defaultDocs)) throw new Error("the copied data directory resolves to the default directory");
    verifyCopiedV10Rows();
  }
  instance = await launch(app, {
    data: docs, port, js: "none", ready: false, probe: true, log: path.join(path.dirname(path.resolve(out)), `${phase}.app.log`),
    env: { HOME: home, CFFIXED_USER_HOME: home, SOLARA_TEST_REAUTH: "granted" },
    switches: "--disable-backgrounding-occluded-windows", args: previousBuild ? ["--mute-audio"] : [],
  });
} catch (e) {
  console.error(nonDefault ? `FAIL  ${checkName} (${e.message})` : `carryover: the app didn't start (${e.message})`);
  process.exit(2);
}
const { pid } = instance;

const step = (what) => { if (process.env.CARRYOVER_VERBOSE) console.error(`carryover ${phase}: ${what}`); };
async function inApp(body, timeoutMs = 30_000) {
  step(body.trim().split("\n")[0].slice(0, 100));
  return instance.eval(body, { timeout: timeoutMs });
}
async function inPage(urlPart, expression) {
  for (let i = 0; i < 40; i++) {
    const page = await instance.page(urlPart, { timeout: 0 }).catch(() => null);
    if (page) {
      const v = await page.send("Runtime.evaluate", { expression, returnByValue: true }).then((r) => r?.result?.value, () => undefined);
      page.close();
      if (v !== undefined) return v;
    }
    await sleep(500);
  }
  return `(no page ${urlPart})`;
}
const UBO = "fajbdaomknpkicfjcpipdmcpoamdmilh";
const window = `Object.keys(ac.store.getState().windows)[0]`;
async function inUbo(body) {
  const expression = `(async () => { const send = (m) => vAPI.messaging.send("dashboard", m); ${body} })()`;
  const url = `chrome-extension://${UBO}/1p-filters.html`;
  const tab = await inApp(`const s = ac.store.getState(), w = ${window}; ac.actions.switchProfile(w, "default"); const id = s.newTab(w, { url: ${JSON.stringify(url)}, profileId: "default" }); ac.actions.switchToTab(id); return id;`);
  try {
    for (let i = 0; i < 20; i++) {
      await sleep(1500);
      const page = await instance.page(`${UBO}/1p-filters.html`, { timeout: 0 }).catch(() => null);
      const v = page ? await page.send("Runtime.evaluate", { expression, returnByValue: true, awaitPromise: true }, { timeout: 20_000 }).then((r) => r?.result?.value, () => undefined) : undefined;
      page?.close();
      if (v !== undefined) return v;
    }
  } finally {
    await inApp(`ac.store.getState().closeTab(${JSON.stringify(tab)}); return 1;`).catch(() => {});
    await sleep(1000);
  }
  return "(uBO's dashboard didn't answer)";
}
const READ_UBO = `const f = await send({ what: "readUserFilters" }); const u = await send({ what: "userSettings" }); const w = await send({ what: "getWhitelist" });
  return { filters: f && f.content, filtersOn: f && f.enabled, advancedUser: u && u.advancedUserEnabled, trusted: w && w.whitelist.filter((h) => /carryover/.test(h)) };`;
const READ_SETTINGS = `const t = ac.store.getState().settings; return { appearance: t.appearance, sidebarWidth: t.sidebarWidth, newTabPosition: t.newTabPosition };`;
const show = (pattern) => inApp(`const s = ac.store.getState(); const t = Object.values(s.tabs).find((t) => ${pattern}.test(t.url));
  if (t) { ac.actions.switchProfile(${window}, t.profileId); ac.actions.switchToTab(t.id); } return !!t;`);

async function checkNonDefault() {
  const active = await inApp(`return globalThis.expo.modules.SolaraCEF.engineInfo().then((info) => info.dataDirectory);`);
  if (!active || fs.realpathSync(active) !== fs.realpathSync(dataDirectory)) throw new Error("the app did not open the copied data directory");
  for (const { name, page, username, prefix } of fixtures) {
    if (!await show(`/${page.replace(".", "\\.")}$/`)) throw new Error(`${name}'s copied tab is missing`);
    await sleep(2500);
    const pageData = await inPage(page, `({ origin: location.origin, cookies: document.cookie, storage: localStorage.getItem("${prefix}_ls") })`);
    if (pageData?.origin !== origin || pageData.storage !== "yes" || typeof pageData.cookies !== "string")
      throw new Error(`${name}'s copied page or localStorage did not load`);
    if (pageData.cookies.split(/;\s*/).some((cookie) => cookie.startsWith(`${prefix}_persist=`) || cookie.startsWith(`${prefix}_session=`)))
      throw new Error(`${name}'s v10 cookies are visible off the default directory`);
    const unreadable = await inApp(`
      const s = ac.store.getState(), C = globalThis.expo.modules.SolaraCEF;
      const id = s.profileOrder.find((id) => s.profiles[id].name === ${JSON.stringify(name)});
      if (!id) throw new Error("copied profile missing");
      const profile = id === "default" ? "" : id;
      return C.unlockPasswords(profile).then((result) => {
        if (!result?.unlocked) throw new Error("password unlock failed");
        return C.listPasswords(profile);
      }).then((result) => {
        if (!Array.isArray(result?.passwords)) throw new Error("password list failed");
        const login = result.passwords.find((entry) => entry.username === ${JSON.stringify(username)});
        return C.getPassword(profile, login?.origin ?? ${JSON.stringify(origin)}, ${JSON.stringify(username)})
          .then((revealed) => revealed?.password === "" || (!login && revealed?.error === "No such password"));
      });`);
    if (unreadable !== true)
      throw new Error(`${name}'s v10 password is readable or the password lookup failed`);
  }
}

const READ = `
const s = ac.store.getState(), C = globalThis.expo.modules.SolaraCEF, X = globalThis.expo.modules.SolaraExtensions;
const O = ${JSON.stringify(origin)};
const seq = (items, f) => items.reduce((p, x) => p.then(() => f(x)), Promise.resolve());
const safe = (p, f) => Promise.resolve().then(() => p).then(f, (e) => "error: " + e);
const flat = (n, acc) => { acc = acc || []; if (!n) return acc; if (n.u) acc.push(n.t + " " + n.u); (n.c || []).forEach((c) => flat(c, acc)); return acc; };
const projected = (id) => { const b = ac.store.getState().bookmarks, root = b && b.roots[id]; if (!root) return null;
  const walk = (nid, acc) => { const n = b.nodes[nid]; if (!n) return acc; if (n.kind === "url") acc.push(n.title + " " + n.url); else n.children.forEach((c) => walk(c, acc)); return acc; };
  return walk(root.bar, []).concat(walk(root.other, [])); };
const ownedBookmarks = (id) => new Promise((done) => { const until = Date.now() + 30000;
  const poll = () => { const list = projected(id); if ((list && list.length) || Date.now() > until) done(list || "no native bookmark projection"); else setTimeout(poll, 500); }; poll(); });
const r = { profiles: s.profileOrder.map((id) => s.profiles[id].name), tabs: [] };
for (const t of Object.values(s.tabs)) if (t.url) r.tabs.push(s.profiles[t.profileId].name + " " + t.url);
r.tabs.sort();
return safe(C.engineInfo(), (i) => { r.dataDirectory = i && i.dataDirectory; }).then(() => seq(s.profileOrder, (id) => {
  const p = id === "default" ? "" : id, name = s.profiles[id].name, put = (k, v) => { r[name + " " + k] = v; };
  return C.unlockPasswords(p).then(() => C.listPasswords(p))
    .then((list) => { const pw = []; put("passwords", pw); return seq((list && list.passwords) || [], (e) => C.getPassword(p, e.origin, e.username).then((v) => { pw.push(e.username + " " + (v && v.password)); })); })
    .then(() => safe(C.engineCall("ac_bookmarks_tree", p, null), (t) => { t = JSON.parse(t); return t.error ? ownedBookmarks(id).then((b) => put("bookmarks", b)) : put("bookmarks", flat(t.bar).concat(flat(t.other))); }))
    .then(() => safe(C.engineCall("ac_history_query", p, JSON.stringify({ maxUrls: 100, maxVisits: 5 })), (h) => put("history", (JSON.parse(h).entries || []).map((e) => e.u).sort())))
    .then(() => safe(C.listAddresses(p), (a) => put("addresses", ((a && a.addresses) || []).map((x) => x.name + ", " + x.city))))
    .then(() => safe(C.getSiteSettings(p, O), (v) => put("notifications", v && v.notifications && v.notifications.value)))
    .then(() => safe(C.getZoomLevels(p), (z) => put("zoom", z)))
    .then(() => safe(X.list(p), (l) => put("extensions", ((l && l.extensions) || []).filter((e) => !/uBlock/.test(e.name)).map((e) => e.name + (e.enabled ? "" : " (off)")).sort())));
})).then(() => r);`;

const report = {};
try {
  let w = null;
  for (let i = 0; i < 60 && !w; i++) { w = await inApp(`return ${window} || null;`, 3000).catch(() => null); if (!w) await sleep(1000); }
  if (!w) throw new Error("no window");
  if (nonDefault) await checkNonDefault();
  if (phase === "create") {
    const W = JSON.stringify(w);
    await inApp(`const s = ac.store.getState(); s.newTab(${W}, { url: "${origin}/page2.html" }); ac.actions.switchToTab(s.newTab(${W}, { url: "${origin}/page1.html" })); return 1;`);
    report.setPersonal = await inPage("page1.html", `document.cookie = "p_persist=yes; max-age=31536000; path=/"; document.cookie = "p_session=yes; path=/"; localStorage.setItem("p_ls", "yes"); document.cookie`);
    await show("/page2/"); await sleep(1500);
    const work = await inApp(`const s = ac.store.getState(); const id = s.createProfile({ name: "Work", color: "blue" }); ac.actions.switchProfile(${W}, id); return id;`);
    await sleep(1500);
    await inApp(`ac.actions.switchToTab(ac.store.getState().newTab(${W}, { url: "${origin}/work.html", profileId: ${JSON.stringify(work)} })); return 1;`);
    report.setWork = await inPage("work.html", `document.cookie = "w_persist=yes; max-age=31536000; path=/"; document.cookie = "w_session=yes; path=/"; localStorage.setItem("w_ls", "yes"); document.cookie`);
    report.made = await inApp(`
      const s = ac.store.getState(), C = globalThis.expo.modules.SolaraCEF, O = ${JSON.stringify(origin)}, work = ${JSON.stringify(work)};
      const addBookmark = (b) => (ac.bookmarks && ac.bookmarks.addBookmark ? ac.bookmarks.addBookmark(b) : Promise.resolve(s.addBookmark(b)));
      return addBookmark({ profileId: "default", url: O + "/page2.html", title: "Carryover bookmark" })
        .then(() => addBookmark({ profileId: work, url: O + "/work.html", title: "Work bookmark" }))
        .then(() => C.savePassword("", O, "alice", "pw-personal-123"))
        .then(() => C.savePassword(work, O, "bob", "pw-work-456"))
        .then(() => C.saveAddress("", { name: "Ada Lovelace", city: "London", street: "12 St James's Square", postalCode: "SW1Y 4JH", country: "GB" }))
        .then(() => C.setSiteSetting("", O, "notifications", "allow"))
        .then(() => C.setZoom("", "127.0.0.1", 1.5))
        .then(() => globalThis.expo.modules.SolaraExtensions.install(${JSON.stringify(extra)}, ""));`, 60_000);
    report.madeUbo = await inUbo(`await send({ what: "writeUserFilters", content: "||carryover-ads.example^\\n##.carryover-banner", enabled: true, trusted: false });
      await send({ what: "userSettings", name: "advancedUserEnabled", value: true });
      const w = await send({ what: "getWhitelist" }); await send({ what: "setWhitelist", whitelist: w.whitelist.concat("carryover.example").join("\\n") }); return 1;`);
    await inApp(`ac.store.getState().updateSettings({ appearance: "dark", sidebarWidth: 244, newTabPosition: "bottom" }); return 1;`);
    await sleep(4000);
  }
  if (phase === "use") {
    const W = JSON.stringify(w);
    await inApp(`ac.actions.switchProfile(${W}, "default"); ac.actions.switchToTab(ac.store.getState().newTab(${W}, { url: "${origin}/page3.html", profileId: "default" })); return 1;`);
    report.setNew = await inPage("page3.html", `document.cookie = "n_persist=yes; max-age=31536000; path=/"; document.cookie = "n_session=yes; path=/"; localStorage.setItem("n_ls", "yes"); document.cookie`);
    report.made = await inApp(`
      const s = ac.store.getState(), C = globalThis.expo.modules.SolaraCEF, X = globalThis.expo.modules.SolaraExtensions, O = ${JSON.stringify(origin)};
      const addBookmark = (b) => (ac.bookmarks && ac.bookmarks.addBookmark ? ac.bookmarks.addBookmark(b) : Promise.resolve(s.addBookmark(b)));
      return addBookmark({ profileId: "default", url: O + "/page3.html", title: "New build bookmark" })
        .then(() => C.savePassword("", O, "carol", "pw-new-789"))
        .then(() => C.setZoom("", "localhost", 0.9))
        .then(() => X.list(""))
        .then((l) => { const e = ((l && l.extensions) || []).find((e) => e.name === "SolaraCore spike extension"); return e ? X.setEnabled(e.id, "", false) : "no extension"; });`, 60_000);
    await sleep(4000);
  }
  if (!nonDefault) {
    report.read = await inApp(READ, 90_000);
    report.read["Personal uBlock Origin"] = await inUbo(READ_UBO);
    report.read["settings"] = await inApp(READ_SETTINGS);
    if (phase === "use" || phase === "back") {
      await show("/page3/"); await sleep(2500);
      report.read["New build page"] = await inPage("page3.html", `document.cookie + "; localStorage " + localStorage.getItem("n_ls")`);
    }
    await show("/work/"); await sleep(2500);
    report.read["Work page"] = await inPage("work.html", `document.cookie + "; localStorage " + localStorage.getItem("w_ls")`);
    await show("/page1/"); await sleep(2500);
    report.read["Personal page"] = await inPage("page1.html", `document.cookie + "; localStorage " + localStorage.getItem("p_ls")`);
  }
  const real = path.join(os.userInfo().homedir, "Library");
  const tree = [pid];
  for (let i = 0; i < tree.length; i++) { try { tree.push(...execSync(`pgrep -P ${tree[i]}`).toString().trim().split("\n").filter(Boolean)); } catch {} }
  const open = execSync(`lsof -p ${tree.join(",")} -Fn`).toString();
  report.realHomeFiles = open.split("\n").filter((l) => l.startsWith(`n${real}/Application Support/com.solara`) || l.startsWith(`n${real}/Caches/com.solara`));
  report.processesChecked = tree.length;
} catch (e) {
  report.error = String(e.stack || e);
}
execFileSync(process.env.CARRYOVER_QUIT, [String(pid)]);
for (let i = 0; i < 60 && alive(); i++) await sleep(500);
report.quit = !alive();
if (alive()) instance.kill("SIGKILL");

if (nonDefault) {
  fs.writeFileSync(out, JSON.stringify(report, null, 2));
  const error = report.error ?? (report.realHomeFiles?.length ? "opened files in the real home's Solara folders" : !report.quit ? "the app did not quit" : null);
  console.log(error ? `FAIL  ${checkName} (${error})` : `PASS  ${checkName}`);
  process.exit(error ? 1 : 0);
}

if (phase === "use") {
  fs.writeFileSync(out, JSON.stringify(report, null, 2));
  const ok = !report.error && report.quit && /n_session/.test(report.setNew) && /pw-new-789/.test(JSON.stringify(report.read)) && /\(off\)/.test(JSON.stringify(report.read));
  if (!ok) { console.log(`FAIL  the new build added its session  (${report.error ?? JSON.stringify(report).slice(0, 300)})`); process.exit(1); }
  process.exit(0);
}
if (phase === "create") {
  fs.writeFileSync(out, JSON.stringify(report, null, 2));
  const r = report.read ?? {};
  const want = {
    "profiles": '["Personal","Work"]', "Personal passwords": '["alice pw-personal-123"]', "Work passwords": '["bob pw-work-456"]',
    "Personal bookmarks": `["Carryover bookmark ${origin}/page2.html"]`, "Work bookmarks": `["Work bookmark ${origin}/work.html"]`,
    "Personal addresses": '["Ada Lovelace, London"]', "Personal notifications": '"allow"', "Personal zoom": '{"127.0.0.1":1.5}',
    "Personal extensions": '["SolaraCore spike extension"]',
    "Personal page": '"p_persist=yes; p_session=yes; localStorage yes"', "Work page": '"w_persist=yes; w_session=yes; localStorage yes"',
    "Personal uBlock Origin": '{"filters":"||carryover-ads.example^\\n##.carryover-banner","filtersOn":true,"advancedUser":true,"trusted":["carryover.example"]}',
    "settings": '{"appearance":"dark","sidebarWidth":244,"newTabPosition":"bottom"}',
  };
  const wrong = Object.entries(want).filter(([k, v]) => JSON.stringify(r[k]) !== v).map(([k]) => `${k}: ${JSON.stringify(r[k])}`);
  if (!(r["Personal history"] ?? []).includes(`${origin}/page1.html`) || !(r["Work history"] ?? []).includes(`${origin}/work.html`)) wrong.push("history");
  const ok = !report.error && report.quit && !wrong.length;
  if (!ok && !report.error) report.error = `not as made: ${wrong.join("; ")}`;
  if (!ok) { console.log(`FAIL  the previous build made the test data  (${report.error ?? JSON.stringify(report).slice(0, 300)})`); process.exit(1); }
  process.exit(0);
}

const created = JSON.parse(fs.readFileSync(extra, "utf8")).read;
fs.writeFileSync(out, JSON.stringify(report, null, 2));
let failed = !!report.error;
if (report.error) console.log(`FAIL  the new build read the data  (${report.error})`);
const stable = (v) => JSON.stringify(v, (k, x) => (x && typeof x === "object" && !Array.isArray(x) ? Object.fromEntries(Object.entries(x).sort()) : x));
const sessionless = (v) => (typeof v === "string" ? v.replace(/\w+_session=yes; /g, "") : v);
const line = (ok, name, detail) => { console.log(`${ok ? "PASS" : "FAIL"}  carried over: ${name}${detail ? `  (${detail})` : ""}`); if (!ok) failed = true; };
const expected = path.join(docs, "Chromium");
if (phase !== "back") {
  const active = report.read?.dataDirectory;
  line(active && fs.existsSync(active) && fs.realpathSync(active) === fs.realpathSync(expected), "the same isolated profile folder across builds", active);
}
for (const [key, was] of Object.entries(created)) {
  if (key === "dataDirectory") continue;
  const wanted = key === "settings" && phase === "read" && version === "0.4.1" ? { ...was, newTabPosition: "top" } : was;
  const now = report.read?.[key];
  const failedRead = typeof now === "string" && now.startsWith("error:");
  const ok = !failedRead && key.endsWith(" history") && Array.isArray(was) && Array.isArray(now) ? was.every((u) => now.includes(u)) : !failedRead && (stable(now) === stable(wanted) || (phase === "back" && key.endsWith(" page") && sessionless(now) === sessionless(was)));
  if (phase === "back" && key.endsWith(" page") && ok && stable(now) !== stable(was))
    console.log(`INFO  ${key}: the previous build dropped session cookies at launch (${(String(was).match(/\w+_session/g) || []).join(", ")})`);
  const shown = JSON.stringify(now ?? null);
  line(ok, key, ok ? shown.slice(0, 120) : `${JSON.stringify(was).slice(0, 150)} → ${shown.slice(0, 150)}`);
}
line(report.realHomeFiles?.length === 0, "nothing opened in the real home's Solara folders", report.realHomeFiles?.slice(0, 2).join(", "));
line(report.quit, "it quits on the quit Apple event");
process.exit(failed ? 1 : 0);
