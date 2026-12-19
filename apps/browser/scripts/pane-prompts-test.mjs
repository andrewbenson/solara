import { jsLiteral } from "../../../scripts/lib/evalArgs.mjs";
import { execFileSync } from "node:child_process";
import { createHash, X509Certificate } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { createServer as createHttpsServer } from "node:https";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { devtools, launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { command, workspace, registrations, closeDriver } from "../../../scripts/lib/workspace-probe.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg || args.some((arg) => arg.startsWith("--") && !["--defaults", "--inline", "--safe", "--keep-data", "--password-only", "--password-lifetimes", "--autofill-lifetimes", "--credential-gate", "--presenter", "--forward-new-tab"].includes(arg))) {
  console.error(`usage: node pane-prompts-test.mjs <Debug Solara.app> [--defaults | --inline | --safe | --password-only | --password-lifetimes | --autofill-lifetimes | --credential-gate | --presenter | --forward-new-tab] [--keep-data]

--credential-gate checks the credential gate's own ordering through its DEBUG hooks: an assignment written off the main
thread for an older store revision cannot land after a newer one written on main, a removed tab leaves the gate's table
and an older write cannot bring it back, and a view with no transfer key leaves no offer routes behind when it is freed
or given a transfer key.

--autofill-lifetimes runs only the autofill answer lifetimes, on real address forms submitted over HTTPS. Each holds
a real answer in the app's answer adapter, changes what it was for (a navigation away, a dismissed offer answered again, a revocation between claim and apply, a back/forward round trip, a profile move and back, a cancelled quit, a host move), releases it
and checks the saved addresses: none may save, and a genuinely new offer then saves. A submission that redirects to
another origin keeps its offer, which names the form's own origin and saves; a later navigation retires it. Every positive control is a form submission, so the submission keeps its own offer.

--password-lifetimes runs only the password answer lifetimes. Each holds a real answer in the app's answer adapter,
changes what the answer was for, releases it and checks the saved logins: a replacement decision, a navigation, a
dismissed decision answered again, a profile move and back, a quit that is cancelled and a host move. None may save,
and a genuinely new offer then saves through its own card. An offer survives a fragment change and saves, a
pushState to another page drops it as on main, and a popup's offer (with and without an opener) saves through the
opener's card. With --inline the same answers go through the inline card's programmatic route.

Native page prompts in pooled and inline hosts. Password: a real form submission brings Chrome's save
prompt; RN mounts no PasswordPrompt and the native popover sits 8 points from the pane's top right at 350 wide, with
Never on This Site, Not Now and Save; a click on Save, after the input guard's delay, saves the login and closes it; a second
submission's prompt goes when the page navigates to another page. External app: a link to a scheme no app handles
brings the 340-wide popover 8 points below the pane's top with OK, which closes it. Autofill: a save-card prompt sent
as a native fixture draws the 350-wide popover at the top right with its accept and decline buttons; decline closes
it and clears the receipt, and a closed event for a second prompt takes it down. Pop-ups: a window.open without a
gesture is blocked and brings the 360-wide popover at the top right with Always Deny, Only Once, Always Allow and the
blocked URL as a row; Only Once opens it as a tab and closes the prompt; a click outside a second one dismisses it and
keeps the blocked list. Permission: a notification request and a location request queue; the native popover shows
the active native request, 300 wide 8 points below the pane's top, and Don't Allow denies it in the
page and moves on to the next; a request goes when the page navigates. Device chooser: Chrome's Bluetooth chooser
(the DEBUG hook) draws natively at 340 wide, Cancel closes it in the engine and the store, and the unauthorized
chooser shows its notice. Engine offer: a protected-video page message brings the 320-wide WebKit offer 8 points
below the pane's top, and Stay on Page retires the native offer. --defaults runs at the app's own switch
defaults, with no switch env.`);
  process.exit(2);
}
const keep = args.includes("--keep-data");
const forwardNewTab = args.includes("--forward-new-tab");
const scratch = mkdtempSync(join(tmpdir(), "ac-pane-prompts-"));
const rep = reporter(join(scratch, "pane-prompts-test.log"), { name: "pane-prompts-test" });

const page = (title, body) => `<!doctype html><title>${title}</title><link rel="icon" href="data:,"><body>${body}</body>`;
const server = createServer((req, res) => {
  const url = new URL(req.url, "http://x");
  if (url.pathname === "/bounce") {
    req.resume();
    res.writeHead(303, { location: "/saved" });
    return res.end();
  }
  res.writeHead(200, { "content-type": "text/html" });
  if (url.pathname === "/login")
    return res.end(page("Login", `<form action="/done" method="${url.searchParams.has("get") ? "get" : "post"}"><input name="u" id="u" autocomplete="username"><input type="password" name="p" id="p" autocomplete="current-password"><button id="go">Sign in</button></form>`));
  if (url.pathname === "/done") return res.end(page("Done", "signed in"));
  const field = (id, autocomplete, label) => `<label>${label} <input id="${id}" name="${id}" autocomplete="${autocomplete}"></label><br>`;
  if (url.pathname === "/address")
    return res.end(page("Address", `<form action="${url.searchParams.has("bounce") ? "/bounce" : "/saved"}" method="post">${field("name", "name", "Name")}${field("street", "street-address", "Street")}${field("city", "address-level2", "City")}${field("state", "address-level1", "State")}${field("zip", "postal-code", "ZIP")}${field("country", "country-name", "Country")}<button id="go">Save</button></form>`));
  if (url.pathname === "/saved") {
    req.resume();
    return res.end(page("Saved", "saved"));
  }
  res.end(page("Other", "other"));
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const base = `http://127.0.0.1:${server.address().port}`;
execFileSync("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", "/CN=127.0.0.1",
  "-addext", "subjectAltName=IP:127.0.0.1", "-keyout", join(scratch, "key.pem"), "-out", join(scratch, "cert.pem")], { stdio: "ignore" });
const tlsCert = readFileSync(join(scratch, "cert.pem"));
const tlsServer = createHttpsServer({ key: readFileSync(join(scratch, "key.pem")), cert: tlsCert }, (req, res) => server.emit("request", req, res));
await new Promise((r) => tlsServer.listen(0, "127.0.0.1", r));
const secureBase = `https://127.0.0.1:${tlsServer.address().port}`;
const tlsSpki = createHash("sha256").update(new X509Certificate(tlsCert).publicKey.export({ type: "spki", format: "der" })).digest("base64");
const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [{ id: "a", url: forwardNewTab ? "" : `${base}/login`, title: forwardNewTab ? "" : "Login" }],
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
});

const model = () => workspace(app);
const drive = (method, ...args) => command(app, method, ...args);
const probe = (action, args = [], tabId = "a", payload = {}) =>
  app.probe("prompt.fixture", { action, tabId, args: args.map(String), payload }, { timeout: 15000 }).then(r => r.value);
const prompts = (tab = "a") => probe("state", [], tab).then(JSON.parse);
const native = (windowId = "w1") => probe("overlays", [windowId]);
const answer = (tab, ...args) => probe("answer", args, tab);
const matches = (tab, ...args) => probe("matches", args, tab);
const pageEvent = (name, payload, tab = "a") => probe("fixture", [name], tab, payload);
const addressSavedIn = (town, profile = "") => probe("addresses", [profile, town]).then(r => r.found);
const browserId = async tab => (await registrations(app)).find(page => page.tabId === tab)?.ready?.browserId;
const pageNumber = async (tab = "a") => {
  const id = await browserId(tab);
  return id == null ? null : (await closeDriver(app, "popupEvents", { browserId: id })).number;
};
const newWindow = async (url, options = {}) => {
  const windowId = await drive("createWindow", { url, ...options });
  const w = (await model()).windows[windowId];
  return { windowId, tabId: w.activeTabIds[w.profileId] };
};
const settle = sleep;
const act = (number, event) => closeDriver(app, "event", { number, event }).then(r => r.value);

const click = (n, p) => act(n, "mouse:moved:" + Math.round(p[0]) + "," + Math.round(p[1])).then(() => settle(60))
  .then(() => act(n, "mouse:down:" + Math.round(p[0]) + "," + Math.round(p[1]))).then(() => settle(60)).then(() => act(n, "mouse:up:" + Math.round(p[0]) + "," + Math.round(p[1])));

const promptIn = (w, kind) => native(w).then((d) => { const p = d && d.tabs && d.tabs.a && d.tabs.a[kind]; return p && !p.hidden ? p : null; });
let app = null;

const until = async (what, test, ms = 8000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    last = await test().catch((e) => ({ error: String(e.message ?? e) }));
    if (last && !last.error) return last;
    await sleep(150);
  }
  throw new Error(`${what}: never true (last ${JSON.stringify(last)})`);
};
const centre = (f) => [f[0] + f[2] / 2, f[1] + f[3] / 2];
const nearRect = (a, b) => a && b && a.length === b.length && a.every((v, i) => Math.abs(v - b[i]) <= 0.5);
const untilSnapshot = async (what, accept, windowId = "w1", ms = 5000, args = {}) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    if (!app?.alive) throw new Error(`${what}: the owned app exited`);
    if (end - Date.now() < 1000) break;
    last = await app.snapshot({ ...args, windowId }, { timeout: 1000 });
    if (Date.now() < end && last.consistent && await accept(last.windows.find((w) => w.id === windowId), last) && Date.now() < end) return last;
    await sleep(100);
  }
  throw new Error(`${what}: native snapshot never matched (${JSON.stringify(last)})`);
};
const crossPrompt = (windowId, kind, shown) => {
  let current;
  return untilSnapshot(`${kind} snapshot`, async (window) => {
    current = await promptIn(windowId, kind);
    if (!current || current.progress !== 1 || current.opacity < 0.99 ||
      (shown.key !== undefined && current.key !== shown.key) || (shown.id !== undefined && current.id !== shown.id)) return false;
    const read = window?.paneOverlays?.tabs?.a?.[kind];
    return read && read.hidden === current.hidden && nearRect(read.frame, current.frame) && nearRect(read.card, current.card) &&
      Object.keys({ ...shown.controls, ...current.controls }).every((label) => nearRect(read.controls?.[label], current.controls?.[label])) &&
      (current.key === undefined || read.key === current.key) && (current.id === undefined || read.id === current.id);
  }, windowId).catch((error) => {
    if (kind === "password" || kind === "autofill") throw new Error(`${kind} diagnostics did not match across snapshot endpoints`);
    throw new Error(`${error.message}; initial JS ${JSON.stringify(shown)}; last JS ${JSON.stringify(current)}`);
  });
};
const promptGone = (windowId, kind) => untilSnapshot(`${kind} gone`, (window) =>
  !window?.paneOverlays?.tabs?.a?.[kind], windowId);
const POOL = {
  SOLARA_NATIVE_SHELL: "1", SOLARA_NATIVE_PAGES_POOL: "1", SOLARA_SHELL_PANES: "1", SOLARA_TAB_POOL: "1",
  SOLARA_CHROMIUM_SWITCHES: `--solara-test-bluetooth-chooser --ignore-certificate-errors-spki-list=${tlsSpki} --host-resolver-rules=MAP *.test 127.0.0.1 ${process.env.SOLARA_CHROMIUM_SWITCHES ?? ""}`.trim(),
};
const inline = args.includes("--inline") || args.includes("--safe");
const safe = args.includes("--safe");
const LEGS = [{
  tag: safe ? "safe" : inline ? "inline" : "native",
  env: args.includes("--defaults") || inline
    ? { SOLARA_CHROMIUM_SWITCHES: POOL.SOLARA_CHROMIUM_SWITCHES,
        ...(inline ? { SOLARA_TAB_POOL: "0", SOLARA_NATIVE_PAGES_POOL: "0" } : {}),
        ...(safe ? { SOLARA_LAUNCH_SWITCHES_DEFAULTS: `solara-prompt-safe-${process.pid}`, SOLARA_LAUNCH_SWITCHES_OPTION: "1" } : {}) }
    : POOL,
}];

async function submit(user, pass) {
  await until("the login page", async () => (await model()).tabs.a?.title === "Login" && !(await model()).live.a?.isLoading || null, 10000);
  const target = await until("its DevTools target", async () => (await app.pageTarget(`${base}/login`)) ?? null, 5000);
  const cdp = await devtools(target);
  try {
    await cdp.send("Runtime.evaluate", { expression: "document.getElementById('u').value = ''; document.getElementById('p').value = ''" });
    for (const [field, text] of [["u", user], ["p", pass]]) {
      await cdp.send("Runtime.evaluate", { expression: `document.getElementById(${jsLiteral(field)}).focus()` });
      await cdp.send("Input.insertText", { text });
    }
    const box = JSON.parse(await cdp.eval("JSON.stringify(document.getElementById('go').getBoundingClientRect())"));
    const at = { x: box.x + box.width / 2, y: box.y + box.height / 2, button: "left", clickCount: 1 };
    await cdp.send("Input.dispatchMouseEvent", { type: "mousePressed", ...at, buttons: 1 });
    await cdp.send("Input.dispatchMouseEvent", { type: "mouseReleased", ...at, buttons: 0 });
  } finally {
    await cdp.send("Runtime.evaluate", { expression: "document.activeElement?.blur()" }).catch(() => {});
    cdp.close();
  }
}

try {
  for (const { tag, env } of LEGS) {
    app = await launch(resolve(appArg), {
      data: join(scratch, `data-${tag}`), fresh: true, session: fixture, onboarded: true, probe: true, env,

    });
    if (safe) {
      await rep.check("safe-permission-lifetime", async () => {
        const status = await model();
        if (!status?.safeMode) throw new Error("the app did not enter Safe Mode");
        const url = `${base}/other?safe`;
        const { windowId, tabId } = await newWindow(url);

        const target = await until("the Safe Mode page", () => app.pageTarget(url), 15000);
        const cdp = await devtools(target);
        try {
          await cdp.send("Runtime.evaluate", { expression: "navigator.geolocation.getCurrentPosition(() => {}, () => {}); true", userGesture: true });
        } finally {
          cdp.close();
        }

        const state = async () => (await prompts(tabId)).permission;
        const request = await until("the Safe Mode permission receipt", state, 8000);
        await untilSnapshot("the Safe Mode permission view", (window) =>
          window?.paneOverlays?.tabs?.[tabId]?.permission?.hidden === false, windowId, 8000);
        await probe("reload", [], tabId);
        await until("the Safe Mode reload retires the receipt", async () => !(await state()), 8000);
        if (await answer(tabId, "permission", request.id, "accept", ""))

          throw new Error("Safe Mode accepted the old permission receipt");
        return { permission: request.permissions };
      });
      if (args.includes("--presenter")) await rep.check("safe-presenter-password", async () => {

        const url = `${base}/login?safe-presenter`;
        const username = "solara-safe-presenter-user";
        const { windowId, tabId } = await newWindow(url);

        await until("the Safe Mode login page", async () => (await model()).tabs[tabId]?.title === "Login" && !(await model()).live[tabId]?.isLoading || null, 15000);
        const cdp = await devtools(await until("its DevTools target", async () => (await app.pageTarget(url)) ?? null, 8000));
        try {
          for (const [field, text] of [["u", username], ["p", `${username}-pass`]]) {
            await cdp.send("Runtime.evaluate", { expression: `document.getElementById(${jsLiteral(field)}).focus()` });
            await cdp.send("Input.insertText", { text });
          }
          const box = JSON.parse(await cdp.eval("JSON.stringify(document.getElementById('go').getBoundingClientRect())"));
          const at = { x: box.x + box.width / 2, y: box.y + box.height / 2, button: "left", clickCount: 1 };
          await cdp.send("Input.dispatchMouseEvent", { type: "mousePressed", ...at, buttons: 1 });
          await cdp.send("Input.dispatchMouseEvent", { type: "mouseReleased", ...at, buttons: 0 });
        } finally {
          await cdp.send("Runtime.evaluate", { expression: "document.activeElement?.blur()" }).catch(() => {});
          cdp.close();
        }
        const shown = await until("the Safe Mode native password card", async () => {
          const p = (await native(windowId))?.tabs?.[tabId]?.password;
          return p && !p.hidden && p.progress === 1 && p.controls.save ? p : null;
        }, 10000);
        const number = await until("the Safe Mode window", () => pageNumber(tabId));

        await sleep(800);
        await click(number, centre(shown.controls.save)).then(() => true);
        await until("Save on the Safe Mode card saves", async () =>
          (await app.snapshot({ windowId, savedLogin: { origin: base, username } })).savedLogin?.exists === true || null, 8000);
        if (shown.host !== "native") throw new Error(`the Safe Mode card mounted in the ${shown.host} host, not the pane overlay`);
        return { host: shown.host };
      });
      await app.quit();
      app = null;
      continue;
    }
    if (forwardNewTab) {
      await drive("navigate", "a", `${base}/other?forward-first`);
    }
    await until("page A", async () => (await model()).tabs.a?.title === (forwardNewTab ? "Other" : "Login"), 15000);
    const number = await until("window w1", () => pageNumber(), 8000);
    await untilSnapshot("page pool and hosted prompts", async (window, state) => {
      const served = (await registrations(app)).some(page => page.tabId === "a" && page.ready);
      return served && state.poolAvailable && window?.chromeWindowNumber === number && window.mediaKinds.includes("panePrompts");

    });

    if (args.includes("--presenter")) {
      const saved = async (username) => {
        const windowId = (await model()).tabs.a?.windowId ?? "w1";
        return (await app.snapshot({ windowId, savedLogin: { origin: base, username } })).savedLogin?.exists === true;
      };
      const windowNumber = () => until("the page's window", () => pageNumber(), 8000);
      const login = async (tag) => {
        await drive("navigate", "a", `${base}/login?${tag}`, { userInitiated: true });
        await until("the login page", async () => (await model()).tabs.a?.url === `${base}/login?${tag}` || null, 10000);
      };
      const shownCards = async () => { const S = await model();
        return Promise.all(Object.keys(S.windows).map((w) => native(w).then((d) => {
          const tab = d?.tabs?.a ?? {};
          return ["password", "autofill"].filter((k) => tab[k] && !tab[k].hidden).map((k) => ({ window: w, kind: k, host: tab[k].host ?? null }));
        }))).then((all) => all.flat());
      };
      const card = (kind, action) => until(`the native ${kind} card`, async () => {
        const p = await promptIn((await model()).tabs.a.windowId, kind);
        return p?.controls[action] && p.progress === 1 ? p : null;
      }, 10000);

      const exactlyOne = async (kind) => {
        await card(kind, kind === "password" ? "save" : "accept");
        const cards = await shownCards();
        if (cards.length !== 1 || cards[0].kind !== kind)
          throw new Error(`expected one native ${kind} card, saw ${JSON.stringify(cards)}`);

        return cards[0];
      };
      const clickCard = async (kind, action) => {
        const shown = await card(kind, action);
        await sleep(800);
        await click(await windowNumber(), centre(shown.controls[action])).then(() => true);
      };

      const hold = async (kind, action) => {
        await probe("hold", [kind]);
        await clickCard(kind, action);
        await until("the card's answer is held natively", () => probe("held"));
        return "native";
      };
      const release = () => probe("release");

      const sendLogin = async (tag) => {
        const username = `solara-presenter-${tag}-user`;
        await login(`presenter-${tag}`);
        await submit(username, `${username}-pass`);
        return username;
      };
      const fresh = async (username, what) => {
        const before = (await probe("outcomes")).count;
        await clickCard("password", "save");
        await until(what, () => saved(username), 8000).catch(async (error) => {
          const facts = await Promise.all([probe("outcomes"), prompts()]).then(([o, p]) => ({ answered: o.count - before, last: o.last, password: p.password ?? null })).catch(() => null);
          throw new Error(`${error.message} ${JSON.stringify(facts)}`);
        });
      };

      await rep.check(`${tag}-presenter-password`, async () => {
        const username = await sendLogin("plain");
        const shown = await exactlyOne("password");
        await clickCard("password", "save");
        await until("the native card's Save saves with no JS answer path", () => saved(username), 8000);
        if (shown.host !== "native") throw new Error(`the card mounted in the ${shown.host} host, not the pane overlay`);
        return { host: shown.host };
      });

      await rep.check(`${tag}-presenter-autofill`, async () => {
        const n = process.pid % 1000;
        const town = `Presenterville ${n}`;
        const url = `https://p${n}x1.test:${tlsServer.address().port}/address?n=1`;
        await drive("navigate", "a", url, { userInitiated: true });
        await until("the address form", async () => (await model()).tabs.a?.title === "Address" && !(await model()).live.a?.isLoading || null, 15000);
        const cdp = await devtools(await until("its DevTools target", async () => (await app.pageTarget(url)) ?? null, 5000));
        try {
          for (const [id, text] of [["name", `Presenter Person ${n}`], ["street", `${n} Presenter Lane`], ["city", town], ["state", "IL"], ["zip", "62701"], ["country", "United States"]]) {
            await cdp.send("Runtime.evaluate", { expression: `document.getElementById(${jsLiteral(id)}).value = ""; document.getElementById(${jsLiteral(id)}).focus()` });
            await cdp.send("Input.insertText", { text });
          }
          const box = JSON.parse(await cdp.eval("JSON.stringify(document.getElementById('go').getBoundingClientRect())"));
          const at = { x: box.x + box.width / 2, y: box.y + box.height / 2, button: "left", clickCount: 1 };
          await cdp.send("Input.dispatchMouseEvent", { type: "mousePressed", ...at, buttons: 1 });
          await cdp.send("Input.dispatchMouseEvent", { type: "mouseReleased", ...at, buttons: 0 });
        } finally {
          cdp.close();
        }
        const shown = await exactlyOne("autofill");
        await clickCard("autofill", "accept");
        await until("the native card's accept saves the address with no JS answer path",
          () => addressSavedIn(town), 8000);
        if (shown.host !== "native") throw new Error(`the card mounted in the ${shown.host} host, not the pane overlay`);
        return { host: shown.host };
      });

      await rep.check(`${tag}-presenter-same-document`, async () => {
        const username = await sendLogin("fragment");
        await exactlyOne("password");
        await hold("password", "save");
        const done = await devtools(await until("the result page's DevTools target", async () => (await app.pageTarget(`${base}/done`)) ?? null, 8000));
        try {
          await done.send("Runtime.evaluate", { expression: 'location.hash = "presenter"; true' });
        } finally {
          done.close();
        }
        await until("the fragment change", async () => (await model()).tabs.a?.url?.endsWith("#presenter") || null, 8000);
        await sleep(500);
        const outcome = await release();
        await sleep(900);
        if (await saved(username)) throw new Error(`input held across a same-document change saved (${outcome})`);
        const shown = await exactlyOne("password");
        await fresh(username, "the newly drawn card saves");
        return { held: outcome, host: shown.host };
      });

      await rep.check(`${tag}-presenter-placement`, async () => {
        const username = await sendLogin("placement");
        await exactlyOne("password");
        await hold("password", "save");
        await drive("newTab", "w1");
        const away = await drive("moveTabsToWindow", ["a"], null) ?? null;
        if (!away) throw new Error("no new window");
        await until("the tab in the other window", async () => (await model()).tabs.a?.windowId === away || null, 8000);
        await drive("moveTabsToWindow", ["a"], "w1");
        await until("the tab back in its window", async () => (await model()).tabs.a?.windowId === "w1" || null, 8000);
        const outcome = await release();
        await sleep(900);
        if (await saved(username)) throw new Error(`input held across leaving and rejoining the window saved (${outcome})`);
        const shown = await exactlyOne("password");
        if (shown.window !== "w1") throw new Error(`the card came back in ${shown.window}`);
        await fresh(username, "the card drawn after rejoining saves");
        return { held: outcome, host: shown.host };
      });

      const roundTrip = async () => {
        await drive("newTab", "w1");
        const away = await drive("moveTabsToWindow", ["a"], null) ?? null;
        if (!away) throw new Error("no new window");
        await until("the tab in the other window", async () => (await model()).tabs.a?.windowId === away || null, 8000);
        await drive("moveTabsToWindow", ["a"], "w1");
        await until("the tab back in its window", async () => (await model()).tabs.a?.windowId === "w1" || null, 8000);
      };
      const counts = async () => ({ ...await probe("outcomes"), emits: (await probe("events")).length });

      await rep.check(`${tag}-presenter-placement-repeat`, async () => {
        const runs = [];
        for (let i = 0; i < 10; i++) {
          const username = await sendLogin(`repeat${i}`);
          await exactlyOne("password");
          const before = await counts();
          await roundTrip();
          await exactlyOne("password");
          const settled = await counts();
          await sleep(1500);
          const late = await counts();
          let ok = true;
          await fresh(username, `the card clicked right after round trip ${i + 1} saves`).catch(() => { ok = false; });
          const after = await counts();
          runs.push({ ok, draws: (settled.draws ?? 0) - (before.draws ?? 0), late: (late.draws ?? 0) - (settled.draws ?? 0),
            emits: settled.emits - before.emits, lateEmits: late.emits - settled.emits, refused: (after.refused ?? 0) - (late.refused ?? 0) });
        }
        const failed = runs.filter((r) => !r.ok).length;
        const late = runs.reduce((n, r) => n + r.late, 0);
        if (failed || late) throw new Error(`${failed}/10 clicks after a round trip did not save; ${late} late redraws ${JSON.stringify(runs)}`);
        return { runs };
      });

      await rep.check(`${tag}-presenter-dismiss-move`, async () => {
        await sendLogin("dismissmove");
        await exactlyOne("password");
        await hold("password", "dismiss");
        await roundTrip();
        const outcome = await release();
        await sleep(1500);
        const cards = await shownCards();
        const state = await prompts();
        if (cards.length || state.password) throw new Error(`the card dismissed before the move came back (${outcome}) ${JSON.stringify({ cards, password: state.password ?? null })}`);
        return { held: outcome };
      });

      await rep.check(`${tag}-presenter-decline-update-move`, async () => {
        const username = await sendLogin("nopemove");
        await fresh(username, "the first password saves");
        await login("presenter-nopemove-again");
        await submit(username, `${username}-changed`);
        await card("password", "nope");
        await hold("password", "nope");
        await roundTrip();
        const outcome = await release();
        await sleep(1500);
        const cards = await shownCards();
        const state = await prompts();
        if (cards.length || state.password) throw new Error(`the update card declined before the move came back (${outcome}) ${JSON.stringify({ cards, password: state.password ?? null })}`);
        return { held: outcome };
      });

      await app.quit();
      app = null;
      continue;
    }

    if (args.includes("--credential-gate")) {
      await rep.check(`${tag}-gate-revision-order`, async () => {
        const recorded = await probe("race");
        if (recorded !== "current") throw new Error(`the gate kept ${recorded === "stale" ? "the older revision's" : "no"} assignment`);
        return { recorded };
      });
      await rep.check(`${tag}-gate-freed-view-routes`, async () => {
        if (await probe("routeLeak")) throw new Error("a freed view's offer routes stayed in the table");
        return { leaked: false };
      });
      await rep.check(`${tag}-gate-rekeyed-view-routes`, async () => {
        if (!(await probe("routeRekey")))
          throw new Error("routes held under the view's own key outlived its new transfer key");
        return { moved: true };
      });
      await rep.check(`${tag}-gate-prunes-removed-tabs`, async () => {
        if (!(await probe("prunes")))
          throw new Error("a removed tab stayed in the gate's table");
        return { pruned: true };
      });
      await app.quit();
      app = null;
      continue;
    }

    if (args.includes("--autofill-lifetimes")) {
      let serial = 0;
      let formBase = secureBase;
      const redirectURL = `https://autofill-redirect.test:${tlsServer.address().port}/saved`;
      const towns = [];
      const addressSaved = addressSavedIn;
      const addressCount = () => probe("addresses", ["", ""]).then(r => r.count);

      const current = () => prompts().then((p) => p.autofill ?? null);
      const autofillOffer = (what = "the address offer") => until(what, async () => { const w = (await model()).tabs.a?.windowId;
        return prompts().then((p) => p.autofill?.kind === "saveAddress" ? promptIn(w, "autofill").then((card) => card ? p.autofill : null) : null); }, 12000);
      const sendAddress = async (redirect = false) => {
        const n = ++serial;
        const town = `Fixtureville ${process.pid % 1000} ${n}`;
        towns.push(town);
        formBase = `https://f${process.pid % 1000}x${n}.test:${tlsServer.address().port}`;
        const url = `${formBase}/address?n=${n}${redirect ? "&bounce=1" : ""}`;
        await drive("navigate", "a", url, { userInitiated: true });
        await until("the address form", async () => (await model()).tabs.a?.url === url && (await model()).tabs.a?.title === "Address" && !(await model()).live.a?.isLoading || null, 15000);
        await until("no earlier offer left", async () => (await current()) ? null : true, 5000);
        const target = await until("its DevTools target", async () => (await app.pageTarget(url)) ?? null, 5000);
        const cdp = await devtools(target);
        try {
          const redirected = redirect ? Promise.withResolvers() : null;
          if (redirected) {
            cdp.on("Fetch.requestPaused", ({ requestId }) => {
              cdp.send("Fetch.fulfillRequest", {
                requestId,
                responseCode: 303,
                responseHeaders: [{ name: "Location", value: redirectURL }],
              }).then(redirected.resolve, redirected.reject);
            });
            await cdp.send("Fetch.enable", { patterns: [{ urlPattern: `${formBase}/bounce` }] });
          }
          for (const [id, text] of [["name", `Fixture Person ${n}`], ["street", `${n} Fixture Lane`], ["city", town], ["state", "IL"], ["zip", "62701"], ["country", "United States"]]) {
            await cdp.send("Runtime.evaluate", { expression: `document.getElementById(${jsLiteral(id)}).value = ""; document.getElementById(${jsLiteral(id)}).focus()` });
            await cdp.send("Input.insertText", { text });
          }
          const box = JSON.parse(await cdp.eval("JSON.stringify(document.getElementById('go').getBoundingClientRect())"));
          const at = { x: box.x + box.width / 2, y: box.y + box.height / 2, button: "left", clickCount: 1 };
          await cdp.send("Input.dispatchMouseEvent", { type: "mousePressed", ...at, buttons: 1 });
          await Promise.all([
            cdp.send("Input.dispatchMouseEvent", { type: "mouseReleased", ...at, buttons: 0 }),
            until("the form sent", async () => (await model()).tabs.a?.title === "Saved" && !(await model()).live.a?.isLoading || null, 15000),
            redirected?.promise,
          ]);
        } finally {
          cdp.close();
        }
        return town;
      };
      const windowNumber = () => until("the page's window", () => pageNumber(), 8000);
      const clickAutofill = async (windowId = "w1", action = "accept") => {
        const shown = await until("the native autofill card", async () => promptIn(windowId, "autofill").then((p) => p?.controls[action] ? p : null), 8000);
        await sleep(800);
        await click(await windowNumber(), centre(shown.controls[action])).then(() => true);
      };
      const holdAutofill = async () => {
        await probe("hold", ["autofill"]).then(() => true);
        await clickAutofill((await model()).tabs.a?.windowId ?? "w1");
        await until("the autofill answer is held natively", async () => probe("held").then((held) => held || null));
      };
      const releaseAutofill = () => probe("release").catch((error) => `failed: ${error.message}`);
      const outcomeAfter = async (before, what) => until(what, async () => probe("outcomes").then((o) => o.count > before ? o.last : null), 8000);
      const answerOwnAutofill = async (_shown, town, windowId = "w1") => {
        await clickAutofill(windowId);
        await until("the current offer saves through its own card", () => addressSaved(town), 8000).catch(async (error) => {
          throw new Error(`${error.message} ${JSON.stringify({ count: await addressCount(), offer: (await current())?.kind ?? null })}`);
        });
      };
      const freshAddress = async () => {
        const town = await sendAddress();
        await answerOwnAutofill(await autofillOffer("a genuinely new offer"), town);
      };
      const stale = async (town, what) => {
        await sleep(900);
        if (await addressSaved(town)) throw new Error(what);
      };
      const settleAutofill = async () => {
        await probe("held").then((held) => held ? probe("release") : null).catch(() => null);
        const left = await current().catch(() => null);
        if (left) await answer("a", "autofill", "", "close", "").catch(() => null);
      };
      const lifetime = (name, body) => rep.check(`${tag}-autofill-${name}`, async () => {
        try {
          return await body();
        } finally {
          await settleAutofill();
        }
      });

      await lifetime("submission-saves", async () => {
        await freshAddress();
        return { saved: true };
      });

      await lifetime("cross-origin-redirect-saves", async () => {
        const town = await sendAddress(true);
        const source = formBase;
        const shown = await autofillOffer("the offer after a cross-origin redirect");
        const landed = (await model()).tabs.a?.url ?? null;
        if (!URL.canParse(landed) || new URL(landed).href !== redirectURL) throw new Error("the submission did not land on the other origin");
        if (!(await matches("a", "autofill", source))) throw new Error("the card does not name the form's own origin");
        await answerOwnAutofill(shown, town);
        return { saved: true, sourceOrigin: true };
      });

      await lifetime("later-navigation-retires", async () => {
        const town = await sendAddress();
        await autofillOffer();
        if (!(await probe("capture", ["autofill", "accept"]))) throw new Error("the card's answer could not be captured");
        await drive("navigate", "a", `${secureBase}/other?autofill-later`, { userInitiated: true });
        await until("the navigation away", async () => (await model()).tabs.a?.title === "Other" && !(await model()).live.a?.isLoading || null, 10000);
        await until("the offer retires", async () => (await current()) ? null : true, 5000);
        const outcome = await releaseAutofill();
        await stale(town, "an offer answered after a later navigation saved");
        return { outcome };
      });

      await lifetime("navigation-answer", async () => {
        const town = await sendAddress();
        await autofillOffer();
        await holdAutofill();
        await drive("navigate", "a", `${secureBase}/other?autofill-away`, { userInitiated: true });
        await until("the navigation away", async () => (await model()).tabs.a?.title === "Other" && !(await model()).live.a?.isLoading || null, 10000);
        const held = await releaseAutofill();
        await stale(town, "an answer held across a navigation away saved");
        await freshAddress();
        return { held };
      });

      await lifetime("consumed-answer", async () => {
        const town = await sendAddress();
        await autofillOffer();
        if (!(await answer("a", "autofill", "", "close", ""))) throw new Error("the card did not take the dismissal");
        await until("the dismissed offer goes", async () => (await current()) ? null : true, 5000);
        const again = await probe("replay", ["accept"]);
        await stale(town, "a dismissed offer accepted another answer");
        await freshAddress();
        return { again };
      });

      await lifetime("revoked-between-claim-and-apply", async () => {
        const town = await sendAddress();
        await autofillOffer();
        if (!(await probe("revoke", [true])))
          throw new Error("the DEBUG revoke-before-apply hook is missing");
        let outcome = null;
        try {
          const before = (await probe("outcomes")).count;
          await clickAutofill();
          outcome = await outcomeAfter(before, "the interleaved answer's outcome");
          await sleep(900);
        } finally {
          await probe("revoke", [false]).then(() => true);
        }
        await stale(town, "an answer claimed before a revocation and applied after it saved");
        if (outcome !== "retired") throw new Error(`the interleaved answer returned ${outcome}`);
        await freshAddress();
        return { outcome };
      });

      await lifetime("back-forward-answer", async () => {
        const town = await sendAddress();
        await autofillOffer();
        await holdAutofill();
        const savedUrl = (await model()).tabs.a?.url ?? null;
        await drive("navigate", "a", `${secureBase}/other?autofill-bfcache`, { userInitiated: true });
        await until("the navigation away", async () => (await model()).tabs.a?.title === "Other" && !(await model()).live.a?.isLoading || null, 10000);
        await probe("goBack");
        await until("back on the result page", async () => (await model()).tabs.a?.url === savedUrl && !(await model()).live.a?.isLoading || null, 10000);
        const held = await releaseAutofill();
        await stale(town, "an answer held across leaving and returning to the page saved");
        await freshAddress();
        return { held };
      });

      await lifetime("profile-answer", async () => {
        const town = await sendAddress();
        await autofillOffer();
        await holdAutofill();
        const beforeProfiles = Object.keys((await model()).profiles);
        await drive("createProfile", { name: "Work" });
        const work = Object.keys((await model()).profiles).find(k => !beforeProfiles.includes(k));
        await drive("moveTabToProfile", "a", work);
        await until("the tab in the other profile", async () => (await model()).tabs.a?.profileId === work, 8000);

        await drive("moveTabToProfile", "a", "default");
        await until("the tab back home", async () => (await model()).tabs.a?.profileId === "default" || null, 8000);
        const held = await releaseAutofill();
        await stale(town, "an answer held across a profile move and back saved");
        await freshAddress();
        return { held };
      });

      await lifetime("quit-cancel-answer", async () => {
        const town = await sendAddress();
        await autofillOffer();
        const savedTarget = await until("the result page's DevTools target", async () => (await app.pageTarget(`${formBase}/saved`)) ?? null, 8000);
        const cdp = await devtools(savedTarget);
        try {
          await cdp.send("Page.enable");
          const dialogs = [];
          cdp.on("Page.javascriptDialogOpening", (dialog) => dialogs.push(dialog.type));
          await cdp.send("Runtime.evaluate", { expression: 'onbeforeunload = (event) => { event.preventDefault(); event.returnValue = ""; }; true', userGesture: true });
          await drive("updateSettings", { warnBeforeQuitting: false, restoreSession: true });
          await holdAutofill();
          const cancellations = async () => (await closeDriver(app, "quitState", { foreground: false })).quit.cancelled;
          const previousCancellations = await cancellations();
          await closeDriver(app, "quitKey");

          await until("the page asks before unloading", async () => dialogs.includes("beforeunload") || null, 10000);
          await cdp.send("Page.handleJavaScriptDialog", { accept: false });
          await until("the quit is cancelled", async () => await cancellations() > previousCancellations, 8000);
        } finally {
          await cdp.send("Runtime.evaluate", { expression: "onbeforeunload = null; true" }).catch(() => {});
          cdp.close();
        }
        const held = await releaseAutofill();
        await stale(town, "an answer held across a cancelled quit saved");
        await freshAddress();
        return { held };
      });

      await lifetime("host-answer", async () => {
        const town = await sendAddress();
        await autofillOffer();
        await holdAutofill();
        await drive("newTab", "w1");
        const to = await drive("moveTabsToWindow", ["a"], null) ?? null;
        if (!to) throw new Error("no new window");
        await until("the tab in the destination", async () => (await model()).tabs.a?.windowId === to || null, 8000);
        await sleep(1000);
        const held = await releaseAutofill();
        await stale(town, "an answer held across a host move saved");
        const competing = await sendAddress();
        const fresh = await autofillOffer("a genuinely new offer in the destination");
        await answerOwnAutofill(fresh, competing, to);
        return { held };
      });

      await app.quit();
      app = null;
      continue;
    }

    if (args.includes("--password-lifetimes") || forwardNewTab) {
      const saved = async (username, windowId = "w1") =>
        (await app.snapshot({ windowId, savedLogin: { origin: base, username } })).savedLogin?.exists === true;
      const windowNumber = () => until("the page's window", () => pageNumber(), 8000);
      const offer = () => until("the native offer card", async () => { const w = (await model()).tabs.a?.windowId;
        return prompts().then((p) => p.password ? promptIn(w, "password").then((card) => card ? p.password : null) : null); }, 10000);
      const login = async (tag) => {
        await drive("navigate", "a", `${base}/login?${tag}`, { userInitiated: true });
        await until("the login page", async () => (await model()).tabs.a?.url === `${base}/login?${tag}` || null, 10000);
      };
      const card = (windowId = "w1", action = "save") =>
        until("the native password card", async () => promptIn(windowId, "password").then((p) => p?.controls[action] ? p : null), 8000);
      const clickCard = async (windowId = "w1", action = "save") => {
        const shown = await card(windowId, action);
        await sleep(800);
        await click(await windowNumber(), centre(shown.controls[action])).then(() => true);
      };
      const answerHeld = async () => {
        await probe("hold", ["password"]).then(() => true);
        await clickCard((await model()).tabs.a?.windowId ?? "w1");
        await until("the answer is held natively", async () => probe("held").then((held) => held || null));
      };
      const release = () => probe("release");
      const answerOwn = async (username, windowId = "w1") => {
        await clickCard(windowId);
        await until("the current offer saves through its own card", () => saved(username, windowId), 8000).catch(async (error) => {
          const facts = await Promise.all([probe("outcomes"), prompts(), probe("loginCount")])
            .then(([outcomes, shown, rows]) => ({ outcome: outcomes.last, offer: shown.password?.state ?? null, rows })).catch(() => null);

          throw new Error(`${error.message} ${JSON.stringify(facts)}`);
        });
      };
      const freshSave = async (username) => {
        await login(`fresh-${username}`);
        await submit(username, `${username}-fresh`);
        await offer();
        await answerOwn(username);
      };
      const lifetime = (name, body) => rep.check(`${tag}-password-${name}`, body);
      if (forwardNewTab) {
        for (const forward of [false, true]) {
          await lifetime(forward ? "forward-consumes-new-tab" : "later-document-clears-new-tab", async () => {
            const first = `${base}/other?forward-first`;
            const username = `solara-forward-${forward}-fixture-old`;
            const competing = `solara-forward-${forward}-fixture-new`;
            const kept = () => probe("kept");
            await drive("activate", "a");
            await drive("navigate", "a", first);

            await until("A arrived", async () => (await model()).tabs.a?.url === first && !(await model()).live.a?.isLoading);
            await login("get&forward");
            await submit(username, `${username}-password`);
            await offer();
            await answerHeld();
            const entries = await probe("entries");
            const current = entries.findIndex((entry) => entry.current);
            const b = entries[current]?.url;
            if (current < 1 || !b) throw new Error("the submitted document has no earlier history");
            await probe("holdNavigation", [entries[0].url]);

            let heldPresentations = 0;
            let previousDocument;
            try {
              await app.probe("pane.controls", { windowId: "w1", tabId: "a", kind: "historyBack" });
              const row = await until("the New Tab row in the native history menu", async () =>
                (await native()).tabs?.a?.history?.controls?.["New Tab"]);

              await click(await windowNumber(), centre(row)).then(() => true);
              await until("the actual kept history document and New Tab", async () =>
                await kept() === entries[0].url && (await model()).tabs.a.url === "" &&
                (await probe("entries")).find(row => row.current)?.url === entries[0].url);
              await until("the kept document's presentation is held", () => probe("navigationHeld"));
              previousDocument = {
                entryRetained: (await probe("entries")).some(row => row.url === b),
                offerRetained: await matches("a", "password", username),
              };

              if (forward) {
                await probe("forward");
                await until("Forward reveals the first history entry", async () =>
                  !(await kept()) && (await model()).tabs.a?.url === entries[0].url);

              }
              if (!forward) {
                await login(`get&competing-${forward}`);
                await until("the competing document finished", async () => !(await model()).live.a?.isLoading);
                await app.probe("pane.controls", { windowId: "w1", kind: "zoom" });

              }
            } finally {
              heldPresentations = Number(await probe("releaseNavigation"));
            }
            if (!heldPresentations) throw new Error("no presentation reports were held");
            if (forward) {
              await until("the delayed report leaves Forward exposed", async () =>
                !(await kept()) && (await probe("entries")).find(row => row.current)?.url === entries[0].url);
              await login(`get&competing-${forward}`);
            } else {
              if (await probe("popover") !== "zoom") throw new Error("the delayed report closed C's popover");
              await app.probe("input.key", { windowId: "w1", key: "Escape", keyCode: 53, modifiers: [], send: true });
            }
            if (await kept() || (await model()).tabs.a?.url !== `${base}/login?get&competing-${forward}`)
              throw new Error("a delayed report changed the newer document");
            const oldEntryRetained = (await probe("entries")).some(row => row.url === b);

            await submit(competing, `${competing}-password`);
            await offer();
            const outcome = await release();
            if (await kept()) throw new Error("a delayed report recreated the New Tab overlay");
            if (await saved(username) || await saved(competing)) throw new Error("the held answer changed saved credentials");
            const visible = Object.values((await native())?.tabs ?? {}).filter(tab => tab.password && !tab.password.hidden).length;

            if (visible !== 1) throw new Error(`expected one competing password card, saw ${visible}`);
            await answerOwn(competing);
            const evidence = { outcome, previousDocument, heldPresentations, oldEntryRetained, visible };
            rep.say(JSON.stringify(evidence));
            return evidence;
          });
        }
        await app.quit();
        app = null;
        continue;
      }
      await lifetime("stale-answer", async () => {
        const username = "solara-stale-fixture-user";
        await login("stale");
        await submit(username, "solara-stale-fixture-first");
        await answerHeld();
        await login("stale-replacement");
        await submit(username, "solara-stale-fixture-second");
        await offer();
        const outcome = await release();
        await sleep(900);
        if (await saved(username)) throw new Error("the delayed answer saved the replacement decision");
        await answerOwn(username);
        return { held: outcome };
      });

      await lifetime("navigation-answer", async () => {
        const username = "solara-navigation-fixture-user";
        await login("navigation");
        await submit(username, "solara-navigation-fixture-first");
        await answerHeld();
        await drive("navigate", "a", `${base}/other?away`, { userInitiated: true });
        await until("the navigation", async () => (await model()).tabs.a?.url === `${base}/other?away` && !(await model()).live.a?.isLoading || null, 10000);
        const outcome = await release();
        await sleep(900);
        if (await saved(username)) throw new Error("an answer held across a navigation saved");
        await freshSave(username);
        return { held: outcome };
      });

      await lifetime("consumed-answer", async () => {
        const username = "solara-consumed-fixture-user";
        await login("consumed");
        await submit(username, "solara-consumed-fixture-first");
        await offer();
        await clickCard("w1", "dismiss");
        await promptGone("w1", "password");
        const again = await probe("replay", ["save"]);
        await sleep(900);
        if (await saved(username)) throw new Error("a dismissed operation accepted another answer");
        await freshSave(username);
        return { again };
      });

      await lifetime("revoked-between-claim-and-apply", async () => {
        const username = "solara-interleave-fixture-user";
        await login("interleave");
        await submit(username, "solara-interleave-fixture-first");
        await offer();
        if (!(await probe("revoke", [true])))
          throw new Error("the DEBUG revoke-before-apply hook is missing");
        let outcome = null;
        try {
          const before = (await probe("outcomes")).count;
          await clickCard();
          outcome = await until("the interleaved answer's outcome", async () => probe("outcomes").then((o) => o.count > before ? o.last : null), 8000);
          await sleep(900);
        } finally {
          await probe("revoke", [false]).then(() => true);
        }
        if (await saved(username)) throw new Error("an answer claimed before a revocation and applied after it saved");
        if (outcome !== "retired") throw new Error(`the interleaved answer returned ${outcome}`);
        await freshSave(username);
        return { outcome };
      });

      await lifetime("profile-answer", async () => {
        const username = "solara-profile-fixture-user";
        await login("profile");
        await submit(username, "solara-profile-fixture-first");
        await answerHeld();
        const beforeProfiles = Object.keys((await model()).profiles);
        await drive("createProfile", { name: "Work" });
        const work = Object.keys((await model()).profiles).find(k => !beforeProfiles.includes(k));
        await drive("moveTabToProfile", "a", work);
        await until("the tab in the other profile", async () => (await model()).tabs.a?.profileId === work, 8000);

        await drive("moveTabToProfile", "a", "default");
        await until("the tab back home", async () => (await model()).tabs.a?.profileId === "default" || null, 8000);
        const outcome = await release().catch((error) => `failed: ${error.message}`);
        await sleep(900);
        if (await saved(username)) throw new Error("an answer held across a profile move and back saved");
        await freshSave(username);
        return { held: outcome };
      });

      await lifetime("quit-cancel-answer", async () => {
        const username = "solara-quit-fixture-user";
        await login("quit");
        await submit(username, "solara-quit-fixture-first");
        await offer();
        const done = await until("the submitted page's DevTools target", async () => (await app.pageTarget(`${base}/done`)) ?? null, 8000);
        const cdp = await devtools(done);
        try {
          await cdp.send("Page.enable");
          const dialogs = [];
          cdp.on("Page.javascriptDialogOpening", (dialog) => dialogs.push(dialog.type));
          await cdp.send("Runtime.evaluate", { expression: 'onbeforeunload = (event) => { event.preventDefault(); event.returnValue = ""; }; true', userGesture: true });
          await drive("updateSettings", { warnBeforeQuitting: false, restoreSession: true });
          await answerHeld();
          const cancellations = async () => (await closeDriver(app, "quitState", { foreground: false })).quit.cancelled;
          const previousCancellations = await cancellations();
          await closeDriver(app, "quitKey");

          await until("the page asks before unloading", async () => dialogs.includes("beforeunload") || null, 10000);
          await cdp.send("Page.handleJavaScriptDialog", { accept: false });
          await until("the quit is cancelled", async () => await cancellations() > previousCancellations, 8000);
        } finally {
          await cdp.send("Runtime.evaluate", { expression: "onbeforeunload = null; true" }).catch(() => {});
          cdp.close();
        }
        const outcome = await release();
        await sleep(900);
        if (await saved(username)) throw new Error("an answer held across a cancelled quit saved");
        await until("the pre-quit card is gone", async () => promptIn("w1", "password").then((p) => !p || null), 5000);
        await freshSave(username);
        return { held: outcome };
      });

      await lifetime("fragment-keeps-offer", async () => {
        const username = "solara-fragment-fixture-user";
        await login("fragment");
        await submit(username, "solara-fragment-fixture-pass");
        await offer();
        const done = await devtools(await until("the submitted page's DevTools target", async () => (await app.pageTarget(`${base}/done`)) ?? null, 8000));
        try {
          await done.send("Runtime.evaluate", { expression: 'location.hash = "section"; true' });
          await until("the fragment change", async () => (await model()).tabs.a?.url?.endsWith("#section") || null, 8000);
          await sleep(500);
          await offer();
          await answerOwn(username);
          const other = "solara-pushed-fixture-user";
          await login("pushed");
          await submit(other, "solara-pushed-fixture-pass");
          await offer();
        } finally {
          done.close();
        }
        const pushed = await devtools(await until("the second result page", async () => (await app.pageTarget(`${base}/done`)) ?? null, 8000));
        try {
          await pushed.send("Runtime.evaluate", { expression: 'history.pushState({}, "", "/done?pushed"); true' });
        } finally {
          pushed.close();
        }
        await until("a pushState that changes the page drops the offer, as on main", async () => prompts().then((p) => !p.password || null), 8000);
        await promptGone("w1", "password");
        await drive("newTab", "w1");
        const away = await drive("moveTabsToWindow", ["a"], null) ?? null;
        if (!away) throw new Error("no new window");
        await until("the tab in the other window", async () => (await model()).tabs.a?.windowId === away || null, 8000);
        await drive("moveTabsToWindow", ["a"], "w1");
        await until("the tab back in its window", async () => (await model()).tabs.a?.windowId === "w1" || null, 8000);
        await sleep(1500);
        if ((await prompts()).password) throw new Error("the offer a pushState dropped came back after a window round trip");
        return { fragmentKept: true, pushStateDropped: true, stayedDropped: true };
      });

      await lifetime("back-forward-cache-answer", async () => {
        const username = "solara-bfcache-fixture-user";
        await login("get&bfcache");
        await submit(username, "solara-bfcache-fixture-first");
        await offer();
        const done = await devtools(await until("the submitted page's DevTools target", async () => (await app.pageTarget(`${base}/done`)) ?? null, 8000));
        try {
          await done.send("Runtime.evaluate", { expression: 'addEventListener("pageshow", (event) => { window.__restored = event.persisted; }); true' });
        } finally {
          done.close();
        }
        const doneUrl = (await model()).tabs.a?.url ?? null;
        await answerHeld();
        await drive("navigate", "a", `${base}/other?bfcache`, { userInitiated: true });
        await until("the navigation away", async () => (await model()).tabs.a?.url === `${base}/other?bfcache` && !(await model()).live.a?.isLoading || null, 10000);
        await probe("goBack");
        await until("back on the result page", async () => (await model()).tabs.a?.url === doneUrl && !(await model()).live.a?.isLoading || null, 10000);
        const back = await devtools(await until("the restored page's DevTools target", async () => (await app.pageTarget(`${base}/done`)) ?? null, 8000));
        let restored = null;
        try {
          restored = await until("the restored page reports", async () => {
            const value = await back.eval("window.__restored === undefined ? null : window.__restored");
            return value === null ? null : { value };
          }, 3000).then(({ value }) => value).catch(() => false);
        } finally {
          back.close();
        }
        const outcome = await release();
        await sleep(900);
        if (await saved(username)) throw new Error("an answer held across leaving and returning to the page saved");
        await freshSave(username);
        return { held: outcome, restoredFromBackForwardCache: restored };
      });

      await lifetime("popup-route", async () => {
        const routed = {};
        for (const [variant, features] of [["popup", "popup,width=420,height=520"], ["popup-noopener", "popup,noopener,width=420,height=520"]]) {
          const username = `solara-${variant}-fixture-user`;
          const from = `${base}/other?${variant}`;
          await drive("navigate", "a", from, { userInitiated: true });
          await until("the opener page", async () => (await model()).tabs.a?.url === from && !(await model()).live.a?.isLoading || null, 10000);
          const opener = await devtools(await until("the opener's DevTools target", async () => (await app.pageTarget(from)) ?? null, 5000));
          try {
            await opener.send("Runtime.evaluate", { expression: `window.open(${jsLiteral(`${base}/login?${variant}`)}, "_blank", ${jsLiteral(features)}); true`, userGesture: true });
          } finally {
            opener.close();
          }
          const target = await until("the popup's DevTools target", async () => (await app.pageTarget(`${base}/login?${variant}`)) ?? null, 8000);
          const cdp = await devtools(target);
          try {
            await until("the popup's form", async () => (await cdp.eval("!!document.getElementById('go')")) || null, 8000);
            await cdp.send("Runtime.evaluate", { expression: "document.getElementById('u').value = ''; document.getElementById('p').value = ''" });
            for (const [field, text] of [["u", username], ["p", `${username}-pass`]]) {
              await cdp.send("Runtime.evaluate", { expression: `document.getElementById(${jsLiteral(field)}).focus()` });
              await cdp.send("Input.insertText", { text });
            }
            const box = JSON.parse(await cdp.eval("JSON.stringify(document.getElementById('go').getBoundingClientRect())"));
            const at = { x: box.x + box.width / 2, y: box.y + box.height / 2, button: "left", clickCount: 1 };
            await cdp.send("Input.dispatchMouseEvent", { type: "mousePressed", ...at, buttons: 1 });
            await cdp.send("Input.dispatchMouseEvent", { type: "mouseReleased", ...at, buttons: 0 });
          } finally {
            await cdp.send("Runtime.evaluate", { expression: "document.activeElement?.blur()" }).catch(() => {});
            cdp.close();
          }
          await offer();
          await answerOwn(username);
          routed[variant] = true;
          const done = await until("the popup's result page", async () => (await app.pageTarget(`${base}/done`)) ?? null, 5000).catch(() => null);
          if (done) {
            const closer = await devtools(done);
            await closer.send("Runtime.evaluate", { expression: "window.close(); true" }).catch(() => {});
            closer.close();
          }
        }
        return routed;
      });

      await lifetime("host-answer", async () => {
        const username = "solara-host-fixture-user";
        await login("host");
        await submit(username, "solara-host-fixture-first");
        await offer();
        await answerHeld();
        await drive("newTab", "w1");
        const to = await drive("moveTabsToWindow", ["a"], null) ?? null;
        if (!to) throw new Error("no new window");
        await until("the card in the destination", async () => promptIn(to, "password"), 8000);
        const outcome = await release();
        await sleep(900);
        if (await saved(username, to)) throw new Error("an answer held across a host move saved");
        await answerOwn(username, to);
        return { held: outcome };
      });

      await app.quit();
      app = null;
      continue;
    }

    await rep.check(`${tag}-password-save`, async () => {
      const username = "solara-canary-credential-user";
      const password = "solara-canary-credential-pass";
      await submit(username, password);
      await until("the offer reaches Swift", async () => prompts().then((p) => p.password?.state === "save" || null), 10000);
      const shown = await until("the native prompt", async () => promptIn("w1", "password").then((p) => p?.controls.save || p?.controls.Save ? p : null), 6000);
      const snapshot = await crossPrompt("w1", "password", shown);
      const recent = await probe("events");
      if (!recent?.some((event) => event.name === "passwordPrompt" && event.payload?.state === "save")) throw new Error("no fresh password diagnostic record");
      if ([shown, snapshot, recent].some((record) => {
        const encoded = JSON.stringify(record ?? null);
        return encoded.includes(username) || encoded.includes(password);
      })) throw new Error("password diagnostics include a credential marker");

      const [fx, fy, fw] = shown.frame;
      const [cx, cy, cw] = shown.card;
      if (Math.abs(cw - 350) > 0.5 || Math.abs(fx + fw - 8 - (cx + cw)) > 0.5 || Math.abs(fy + 8 - cy) > 0.5)
        throw new Error(`card ${JSON.stringify(shown.card)} in pane ${JSON.stringify(shown.frame)}`);
      for (const action of ["never", "dismiss", "save"]) if (!shown.controls[action]) throw new Error(`missing password control ${action}`);
      await sleep(800);
      await click(number, centre(shown.controls.save)).then(() => true);
      await until("the prompt closes", async () => native().then((d) => !d || !d.tabs.a || !d.tabs.a.password || null), 3000);
      await promptGone("w1", "password");
      await until("Swift's offer clears", async () => prompts().then((p) => !p.password || null), 3000);
      const query = { origin: base, username };
      await untilSnapshot("native saved login", (_, snapshot) => snapshot.savedLogin?.exists === true,
        "w1", 8000, { savedLogin: query });
      return { card: shown.card, saved: true, diagnosticMarkersAbsent: true };
    });

    if (args.includes("--password-only") && !inline) {
      await app.quit();
      app = null;
      continue;
    }

    await rep.check(`${tag}-password-gone-on-navigation`, async () => {
      await drive("navigate", "a", `${base}/login`, { userInitiated: true });
      await submit("solara-grace-marker", "solara-grace-marker-pass");
      await until("a second prompt", async () => prompts().then((p) => p.password || null), 10000);
      const second = await until("the native prompt", async () => native().then((d) => d && d.tabs.a && d.tabs.a.password || null), 6000);
      if (JSON.stringify(second).includes("solara-grace-marker")) throw new Error("password diagnostics include a credential marker");
      await drive("navigate", "a", `${base}/other`, { userInitiated: true });
      await until("Swift's offer clears", async () => prompts().then((p) => !p.password || null), 8000);
      await until("the native prompt goes", async () => native().then((d) => !d || !d.tabs.a || !d.tabs.a.password || null), 4000);
      await promptGone("w1", "password");
      return true;
    });

    await rep.check(`${tag}-external-app`, async () => {
      const url = `${base}/other`;
      if ((await model()).tabs.a?.url !== url) await drive("navigate", "a", url, { userInitiated: true });
      const target = await until("its DevTools target", async () => (await app.pageTarget(url)) ?? null, 10000);
      const cdp = await devtools(target);
      try {
        await cdp.send("Runtime.evaluate", { expression: "location.href = 'solaracore-no-such-app://hello'", userGesture: true });
      } finally {
        cdp.close();
      }
      await until("the request reaches Swift", async () => prompts().then((p) => p.externalApp || null), 8000);
      const shown = await until("the native prompt", async () => native().then((d) => d && d.tabs.a && d.tabs.a.externalApp && !d.tabs.a.externalApp.hidden && d.tabs.a.externalApp.controls.OK ? d.tabs.a.externalApp : null), 6000);
      await crossPrompt("w1", "externalApp", shown);

      const [fx, fy, fw] = shown.frame;
      const [cx, cy, cw] = shown.card;
      if (Math.abs(cw - 340) > 0.5 || Math.abs(fy + 8 - cy) > 0.5 || cx < fx + 8 - 0.5 || cx + cw > fx + fw - 8 + 0.5)
        throw new Error(`card ${JSON.stringify(shown.card)} in pane ${JSON.stringify(shown.frame)}`);
      await sleep(800);
      await click(number, centre(shown.controls.OK)).then(() => true);
      await until("the prompt closes", async () => native().then((d) => !d || !d.tabs.a || !d.tabs.a.externalApp || null), 3000);
      await promptGone("w1", "externalApp");
      await until("the native request clears", async () => prompts().then((p) => !p.externalApp || null), 3000);
      return { card: shown.card };
    });

    if (!inline) await rep.check(`${tag}-autofill`, async () => {
      const marker = "solara-canary-autofill-card";
      const card = (id) => ({ id, receipt: `a0.${id}`, presentation: String(id), kind: "saveCard", origin: base, title: "Save card?", message: "To pay faster next time", accept: marker, decline: "No thanks", footer: "", lines: ["Visa ending in 1111", marker] });
      await pageEvent("onAutofillPrompt", card(41));
      await until("the offer reaches Swift", async () => prompts().then((p) => p.autofill?.kind === "saveCard" || null), 4000);
      await pageEvent("onAutofillPrompt", { id: 40, kind: "saveCard", origin: base, title: "Save card?", message: "", accept: "Save", decline: "No", footer: "", lines: [] });
      await sleep(300);
      if (!await matches("a", "autofill", marker))

        throw new Error("an autofill offer without a receipt replaced the shown one");
      const shown = await until("the native prompt", async () => promptIn("w1", "autofill").then((p) => p?.controls.decline ? p : null), 6000);
      const snapshot = await crossPrompt("w1", "autofill", shown);
      if ([shown, snapshot].some((record) => JSON.stringify(record).includes(marker)) || Object.hasOwn(shown, "key"))
        throw new Error("autofill diagnostics include offer data");

      const [fx, fy, fw] = shown.frame;
      const [cx, cy, cw] = shown.card;
      if (Math.abs(cw - 350) > 0.5 || Math.abs(fx + fw - 8 - (cx + cw)) > 0.5 || Math.abs(fy + 8 - cy) > 0.5)
        throw new Error(`card ${JSON.stringify(shown.card)} in pane ${JSON.stringify(shown.frame)}`);
      if (!shown.controls.accept) throw new Error("missing autofill accept control");
      await sleep(800);
      await click(number, centre(shown.controls.decline)).then(() => true);
      await until("the prompt closes", async () => native().then((d) => !d || !d.tabs.a || !d.tabs.a.autofill || null), 3000);
      await promptGone("w1", "autofill");
      await until("Swift's offer clears", async () => prompts().then((p) => !p.autofill || null), 3000);
      await pageEvent("onAutofillPrompt", card(42));
      const secondAutofill = await until("a second native prompt", async () => native().then((d) => d && d.tabs.a && d.tabs.a.autofill || null), 4000);
      await crossPrompt("w1", "autofill", secondAutofill);
      await pageEvent("onAutofillPrompt", { id: 42, receipt: "a0.42", closed: true });
      await until("the closed event takes it down", async () => native().then((d) => !d || !d.tabs.a || !d.tabs.a.autofill || null), 3000);
      await promptGone("w1", "autofill");
      return { card: shown.card };
    });

    await rep.check(`${tag}-engine-offer`, async () => {
      const drm = () => pageEvent("onPageMessage", { kind: "drm", data: { keySystem: "com.widevine.alpha" } });
      if (!await drm()) throw new Error("the native page rejected the DRM fixture");
      const original = await until("the first offer receipt", async () => prompts().then((p) => p.engineOffer ?? null));
      const replacement = `${base}/other?engine-replacement`;
      await drive("navigate", "a", replacement, { userInitiated: true });
      await until("the replacement document", async () => (await model()).tabs.a?.url === replacement && !(await model()).live.a?.isLoading || null);
      await until("the old offer retires", async () => prompts().then((p) => !p.engineOffer || null));
      if (!await drm()) throw new Error("the replacement page rejected the DRM fixture");
      const current = await until("a fresh offer receipt", async () => prompts().then((p) => p.engineOffer ?? null));
      if (current.id === original.id || await answer("a", "engineOffer", original.id, "stay", ""))
        throw new Error("the replacement page accepted the old offer receipt");
      const shown = await until("the native offer", async () => native().then((d) => d && d.tabs.a && d.tabs.a.engineOffer && !d.tabs.a.engineOffer.hidden && d.tabs.a.engineOffer.controls["Stay on Page"] ? d.tabs.a.engineOffer : null), 6000);
      await crossPrompt("w1", "engineOffer", shown);

      const [fx, fy, fw] = shown.frame;
      const [cx, cy, cw] = shown.card;
      if (Math.abs(cw - 320) > 0.5 || Math.abs(fy + 8 - cy) > 0.5 || cx < fx + 8 - 0.5 || cx + cw > fx + fw - 8 + 0.5)
        throw new Error(`card ${JSON.stringify(shown.card)} in pane ${JSON.stringify(shown.frame)}`);
      if (!shown.controls["Open in WebKit"]) throw new Error(`no Open in WebKit: ${Object.keys(shown.controls)}`);
      await sleep(800);
      await click(number, centre(shown.controls["Stay on Page"])).then(() => true);
      await until("the offer goes", async () => native().then((d) => !d || !d.tabs.a || !d.tabs.a.engineOffer || null), 3000);
      await promptGone("w1", "engineOffer");
      await pageEvent("onPageMessage", { kind: "drm", data: { keySystem: "com.widevine.alpha" } });
      await sleep(600);
      if (await native().then((d) => !!(d && d.tabs.a && d.tabs.a.engineOffer))) throw new Error("the declined site was offered again");
      await drive("navigate", "a", `${base}/other`, { userInitiated: true });
      return { card: shown.card };
    });

    await rep.check(`${tag}-popups`, async () => {
      const blockPopup = async (path) => {
        const target = await until("its DevTools target", async () => (await app.pageTarget(`${base}/other`)) ?? null, 5000);
        const cdp = await devtools(target);
        try {
          await cdp.send("Runtime.evaluate", { expression: `window.open(${jsLiteral(path)}, "_blank")` });
        } finally {
          cdp.close();
        }
        await until("the prompt opens", async () => await probe("popover") === "popups" && (await prompts()).popups?.length, 6000);
      };
      const tabs = async () => Object.keys((await model()).tabs).length;
      await blockPopup("/popped");
      const shown = await until("the native prompt", async () => native().then((d) => d && d.tabs.a && d.tabs.a.popups && !d.tabs.a.popups.hidden && d.tabs.a.popups.controls["Only Once"] ? d.tabs.a.popups : null), 6000);
      await crossPrompt("w1", "popups", shown);

      const [fx, fy, fw] = shown.frame;
      const [cx, cy, cw] = shown.card;
      if (Math.abs(cw - 360) > 0.5 || Math.abs(fx + fw - 8 - (cx + cw)) > 0.5 || Math.abs(fy + 8 - cy) > 0.5)
        throw new Error(`card ${JSON.stringify(shown.card)} in pane ${JSON.stringify(shown.frame)}`);
      for (const title of ["Always Deny", "Always Allow", "127.0.0.1:" + new URL(base).port + "/popped"]) if (!shown.controls[title]) throw new Error(`no ${title}: ${Object.keys(shown.controls)}`);
      const before = await tabs();
      await sleep(800);
      await click(number, centre(shown.controls["Only Once"])).then(() => true);
      await until("the prompt closes", async () => native().then((d) => !d || !d.tabs.a || !d.tabs.a.popups || null), 3000);
      await promptGone("w1", "popups");
      await until("the store clears", async () => !(await probe("popover")) && !(await prompts()).popups?.length, 3000);
      await until("the pop-up opens as a tab", async () => ((await tabs()) > before ? true : null), 6000);
      await drive("activate", "a");
      await until("page A is shown again", async () => native().then((d) => d && d.tabs.a ? true : null), 4000).catch(() => {});
      await blockPopup("/popped-again");
      const second = await until("a second native prompt", async () => native().then((d) => d && d.tabs.a && d.tabs.a.popups && !d.tabs.a.popups.hidden ? d.tabs.a.popups : null), 6000);
      await crossPrompt("w1", "popups", second);
      await sleep(400);
      await click(number, [second.frame[0] + 40, second.frame[1] + second.frame[3] - 40]).then(() => true);
      await until("a click outside dismisses it", async () => native().then((d) => !d || !d.tabs.a || !d.tabs.a.popups || null), 3000);
      await promptGone("w1", "popups");
      await until("the popover state clears", async () => !(await probe("popover")), 3000);
      if (!(await prompts().then((p) => p.popups?.length))) throw new Error("dismissing dropped the blocked list");
      return { card: shown.card };
    });

    await rep.check(`${tag}-permission`, async () => {
      const other = `${base.replace("127.0.0.1", "localhost")}/other`;
      await drive("navigate", "a", other, { userInitiated: true });
      await until("the localhost page", async () => (await model()).tabs.a?.url === other && !(await model()).live.a?.isLoading || null, 10000);
      const inPage = async (expression) => {
        const target = await until("its DevTools target", async () => (await app.pageTarget(other)) ?? null, 5000);
        const cdp = await devtools(target);
        try {
          return (await cdp.send("Runtime.evaluate", { expression, userGesture: true, returnByValue: true })).result?.value;
        } finally {
          cdp.close();
        }
      };
      const current = async () => (await prompts()).permission;
      await inPage("Notification.requestPermission(); true");
      await until("the request reaches Swift", current, 8000);
      await inPage("navigator.geolocation.getCurrentPosition(() => {}, () => {}); true");
      const shownFor = (request) =>
        until(`the native prompt for ${request.permissions}`, async () => native().then((d) => { const p = d && d.tabs.a && d.tabs.a.permission; return p && !p.hidden && p.controls["Don't Allow"] && p.key === request.id ? p : null; }), 6000).catch(async (e) => {
          throw new Error(`${e.message}; native shows ${await native().then((d) => d.tabs.a && d.tabs.a.permission && d.tabs.a.permission.key)}`);
        });
      const first = await current();
      const shown = await shownFor(first);
      await crossPrompt("w1", "permission", shown);

      const [fx, fy, fw] = shown.frame;
      const [cx, cy, cw] = shown.card;
      if (Math.abs(cw - 300) > 0.5 || Math.abs(fy + 8 - cy) > 0.5 || cx < fx + 8 - 0.5 || cx + cw > fx + fw - 8 + 0.5)
        throw new Error(`card ${JSON.stringify(shown.card)} in pane ${JSON.stringify(shown.frame)}`);
      await sleep(800);
      await click(number, centre(shown.controls["Don't Allow"])).then(() => true);
      if (first.permissions.includes("notifications")) await until("the page sees the denial", async () => ((await inPage("Notification.permission")) === "denied" ? true : null), 5000);
      const second = await until("the native queue advances", async () => prompts().then(({ permission: p }) => p && p.id !== first.id ? p : null), 6000).catch(() => null);
      if (second) {
        const next = await shownFor(second);
        await crossPrompt("w1", "permission", next);
        await sleep(800);
        await drive("navigate", "a", `${base}/other`, { userInitiated: true });
        await until("navigation drops the receipt", async () => prompts().then((p) => !p.permission || null), 8000);
        await until("and natively", async () => native().then((d) => !d || !d.tabs.a || !d.tabs.a.permission || null), 4000);
        await promptGone("w1", "permission");
        return { card: shown.card, first: first.permissions, queued: second.permissions, next: next.card };
      }
      await until("the native prompt closes", async () => native().then((d) => !d || !d.tabs.a || !d.tabs.a.permission || null), 4000);
      await promptGone("w1", "permission");
      return { card: shown.card, first: first.permissions, queued: null };
    });

    await rep.check(`${tag}-device-chooser`, async () => {
      const chooserId = async () => (await prompts()).deviceChooser?.id;
      if (!(await probe("chooser", [false]))) throw new Error("the DEBUG chooser hook is missing");

      const id = await until("the chooser reaches Swift", chooserId, 6000);
      const shown = await until("the native chooser", async () => native().then((d) => d && d.tabs.a && d.tabs.a.deviceChooser && !d.tabs.a.deviceChooser.hidden && d.tabs.a.deviceChooser.controls.Cancel && d.tabs.a.deviceChooser.id === id ? d.tabs.a.deviceChooser : null), 6000);
      await crossPrompt("w1", "deviceChooser", shown);

      const [fx, fy] = shown.frame;
      const [, cy, cw] = shown.card;
      if (Math.abs(cw - 340) > 0.5 || Math.abs(fy + 8 - cy) > 0.5) throw new Error(`card ${JSON.stringify(shown.card)} in pane ${JSON.stringify(shown.frame)} (x ${fx})`);
      await sleep(800);
      await click(number, centre(shown.controls.Cancel)).then(() => true);
      await until("the engine closes it", async () => prompts().then((p) => !p.deviceChooser || null), 4000);
      await until("the native chooser goes", async () => native().then((d) => !d || !d.tabs.a || !d.tabs.a.deviceChooser || null), 3000);
      await promptGone("w1", "deviceChooser");
      await probe("chooser", [true]);
      const lockedId = await until("the unauthorized chooser in Swift", async () => prompts().then(({ deviceChooser: c }) => c && c.unauthorized ? c.id : null), 6000);
      const locked = await until("the unauthorized chooser", async () => native().then((d) => d && d.tabs.a && d.tabs.a.deviceChooser && d.tabs.a.deviceChooser.id === lockedId && d.tabs.a.deviceChooser.controls.Cancel ? d.tabs.a.deviceChooser : null), 6000);
      await crossPrompt("w1", "deviceChooser", locked);
      await sleep(800);
      await click(number, centre(locked.controls.Cancel)).then(() => true);
      await until("it closes too", async () => native().then((d) => !d || !d.tabs.a || !d.tabs.a.deviceChooser || null), 3000);
      await promptGone("w1", "deviceChooser");
      return { card: shown.card };
    });

    await rep.check(`${tag}-prompts-move-with-their-tab`, async () => {
      if (!inline) {
        await drive("navigate", "a", `${base}/login`, { userInitiated: true });
        await submit("solara-hopper-marker", "solara-hopper-marker-pass");
        await until("a password prompt", async () => prompts().then((p) => p.password || null), 10000);
        const sourcePrompt = await until("drawn in w1", async () => promptIn("w1", "password"), 6000);
        const sourceSnapshot = await crossPrompt("w1", "password", sourcePrompt);
        if ([sourcePrompt, sourceSnapshot].some((record) => JSON.stringify(record).includes("solara-hopper-marker")))
          throw new Error("password diagnostics include a credential marker");
      }
      await drive("newTab", "w1");
      const to = await drive("moveTabsToWindow", ["a"], null) ?? null;
      if (!to) throw new Error("no new window");
      if (!inline) {
        await until("the password prompt leaves w1", async () => promptIn("w1", "password").then((p) => !p || null), 5000);
        await promptGone("w1", "password");
        const movedPassword = await until("the password card in the destination", async () => promptIn(to, "password"), 5000)
          .catch(() => { throw new Error("the password card did not render in the destination"); });
        await crossPrompt(to, "password", movedPassword);
        await untilSnapshot("password prompt tab ownership", (_, state) => state.tabs.some((tab) => tab.id === "a" && tab.windowId === to), to);
      }
      const other = `${base}/other?permission-handoff`;
      await drive("navigate", "a", other, { userInitiated: true });
      if (!inline) {
        await until("navigation drops the password prompt", async () => promptIn(to, "password").then((p) => !p || null), 8000);
        await promptGone(to, "password");
      }
      await until("the handoff page", async () => (await model()).tabs.a?.url === other && !(await model()).live.a?.isLoading || null, 10000);
      const askLocation = async () => {
        const target = await until("its DevTools target", async () => (await app.pageTarget(other)) ?? null, 5000);
        const cdp = await devtools(target);
        try {
          await cdp.send("Runtime.evaluate", { expression: "navigator.geolocation.getCurrentPosition(() => {}, () => {}); true", userGesture: true });
        } finally {
          cdp.close();
        }
      };
      await askLocation();
      const movedPermission = await until("a permission prompt in the new window", async () => promptIn(to, "permission"), 8000);
      await crossPrompt(to, "permission", movedPermission);
      const request = await prompts().then((p) => p.permission);
      if (!request) throw new Error("the source permission disappeared before the move");
      await drive("moveTabsToWindow", ["a"], "w1");
      await untilSnapshot("permission prompt tab ownership", (_, state) => state.tabs.some((tab) => tab.id === "a" && tab.windowId === "w1"));
      const browserId = await until("the browser attaches to w1", async () =>
        await pageNumber() === number ? (await registrations(app)).find(page => page.tabId === "a")?.ready?.browserId : null, 8000);

      const replaced = browserId !== request.browserId;
      if (replaced) {
        await until("the replaced browser's permission retires", async () => prompts().then((p) => !p.permission || null), 5000);
        await until("the replacement page finishes loading", async () => (await model()).live.a?.isLoading === false || null, 10000);
        await askLocation();
      }
      const returnedPermission = await until(replaced ? "the replacement browser prompts in w1" : "the permission prompt follows it back to w1",
        () => promptIn("w1", "permission"), 5000);
      await crossPrompt("w1", "permission", returnedPermission);
      const left = await native(to).then((d) => !!(d && d.tabs && d.tabs.a));
      if (left) throw new Error("the old window still draws tab a's prompts");
      const returned = await prompts().then((p) => p.permission);
      if (returned?.origin !== request.origin || returned?.browserId !== browserId || (replaced && returned.id === request.id) ||
          JSON.stringify(returned?.permissions) !== JSON.stringify(request.permissions))
        throw new Error(`the destination has the wrong permission: ${JSON.stringify({ request, returned, browserId })}`);
      if (await !!(await model()).windows[to]) await promptGone(to, "permission");
      if (inline) {
        if (request.id !== returned.id && await answer("a", "permission", request.id, "deny", ""))
          throw new Error("the destination accepted the retired permission receipt");
        const shown = await until("the destination shows the current receipt", async () => promptIn("w1", "permission").then((p) => p?.key === returned.id ? p : null), 5000);
        await sleep(800);
        await click(number, centre(shown.controls["Don't Allow"]));
        await until("the answer consumes the destination receipt", async () => prompts().then((p) => !p.permission || null), 5000);
        await promptGone("w1", "permission");
        if (await answer("a", "permission", returned.id, "allow", ""))
          throw new Error("the answered permission receipt was accepted again");
        return { to, browserId, replaced, answered: true };
      }
      await drive("navigate", "a", `${base}/other`, { userInitiated: true });
      await until("navigation drops it", async () => promptIn("w1", "permission").then((p) => !p || null), 8000);
      await promptGone("w1", "permission");
      return { to };
    });

    await rep.check(`${tag}-prompt-host-lifetimes`, async () => {
      const popup = async tabId => (await prompts(tabId)).popups?.[0];
      const covered = [];
      for (const [index, mode] of ["private", "little", "peek"].entries()) {
        const url = `${base}/other?host=${mode}`;
        const opened = mode === "peek"
          ? { windowId: "w1", tabId: await drive("openPeek", "a", url) }
          : await newWindow(url, { incognito: mode === "private", small: mode === "little" });

        if (!opened?.tabId) throw new Error(`no ${mode} page`);
        const { windowId, tabId } = opened;

        const id = String(index + 1);
        const plant = () => pageEvent("onPopupBlocked", { id, origin: base, url: base + "/popped" }, tabId);
        const staleAnswer = () => answer(tabId, "popups", id, "dismiss", "");
        try {
          await until(`${mode} page loads`, async () => {
            const s = await model();
            return s.tabs[tabId]?.url === url && s.tabs[tabId].title === "Other" && !s.live[tabId]?.isLoading;
          }, 15000);

          await until(`${mode} receipt arrives`, plant, 5000);
          await untilSnapshot(`${mode} prompt is on its own page`, (window) =>
            window?.paneOverlays?.tabs?.[tabId]?.popups?.hidden === false, windowId, 8000);
          await probe("reload", [], tabId);
          await until(`${mode} same-URL reload retires the receipt`, async () => popup(tabId).then((p) => !p || null), 8000);
          if (await staleAnswer()) throw new Error(`${mode} accepted a pre-reload receipt`);
          await until(`${mode} receipt arrives again`, plant, 5000);
        } finally {
          await drive(mode === "peek" ? "closePeek" : "closeWindow", windowId);

        }
        await until(`${mode} close retires the receipt`, async () => popup(tabId).then((p) => !p || null), 5000);
        if (await staleAnswer()) throw new Error(`${mode} accepted a closed page's receipt`);
        covered.push(mode);
      }
      return { covered };
    });

    if (!inline) await rep.check(`${tag}-named-offer-retirement`, async () => {
      const other = await drive("newTab", "w1", { background: true });
      await drive("activate", "a");
      if (!other) throw new Error("a second tab is needed to keep the test window alive");
      const registration = (engine, differentFrom = 0) => until("page A's registered handle", async () => {
        const entry = (await registrations(app)).find(e => e.tabId === "a" && e.engine === engine);
        return entry && entry.registrationGeneration !== differentFrom ? entry.registrationGeneration : null;
      }, 10000);

      const firstRegistration = await registration("chromium");
      const showOffer = async (id) => {
        const marker = `Fixture card ${id}`;
        const offer = { id, receipt: `a0.${id}`, presentation: String(id), kind: "saveCard", origin: base, title: "Save card?", message: "To pay faster next time", accept: "Save", decline: "No thanks", footer: "", lines: [marker] };
        await pageEvent("onAutofillPrompt", offer);
        await until("the named offer reaches Swift", async () => matches("a", "autofill", marker));
        await untilSnapshot("the named offer renders a card with an answer control", window =>
          window?.paneOverlays?.tabs?.a?.autofill?.controls?.accept, "w1");
      };
      await showOffer(43);
      await probe("consent");
      const toggleEngine = () => probe("togglePageEngine");

      await toggleEngine();
      const webKitRegistration = await registration("webkit", firstRegistration);
      await toggleEngine();
      const replacement = await registration("chromium", webKitRegistration);
      if (replacement === firstRegistration) throw new Error("the original registration returned");
      await showOffer(44);
      await drive("closeTab", "a");
      await until("retirement of the replacement delivery registration", async () =>
        (await registrations(app)).every(e => e.tabId !== "a" && e.registrationGeneration !== replacement));

      await untilSnapshot("retirement removes the rendered card", window =>
        !!window && !window.paneOverlays?.tabs?.a?.autofill, "w1");
      return { namedDelivery: true, rendered: true, replacement: true, retired: true };
    });

    await app.quit();
    app = null;
  }
} catch (e) {
  rep.record("run", { error: e });
} finally {
  await app?.quit().catch(() => {});
  server.close();
  if (!keep && rep.disposable) rmSync(scratch, { recursive: true, force: true });
}
const failed = rep.results.filter((r) => !r.ok);
console.log(`${rep.results.length - failed.length}/${rep.results.length} passed${failed.length ? `; log ${rep.logFile}` : ""}`);
process.exit(failed.length ? 1 : 0);
