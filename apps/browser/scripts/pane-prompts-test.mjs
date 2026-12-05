import { jsLiteral } from "../../../scripts/lib/evalArgs.mjs";
import { execFileSync } from "node:child_process";
import { createHash, X509Certificate } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { createServer as createHttpsServer } from "node:https";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { devtools, launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg || args.some((arg) => arg.startsWith("--") && !["--defaults", "--inline", "--safe", "--keep-data", "--password-only", "--password-lifetimes", "--autofill-lifetimes", "--credential-gate"].includes(arg))) {
  console.error(`usage: node pane-prompts-test.mjs <Debug Solara.app> [--defaults | --inline | --safe | --password-only | --password-lifetimes | --autofill-lifetimes | --credential-gate] [--keep-data]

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
const scratch = mkdtempSync(join(tmpdir(), "ac-pane-prompts-"));
const rep = reporter(join(scratch, "pane-prompts-test.log"), { name: "pane-prompts-test" });

const page = (title, body) => `<!doctype html><title>${title}</title><link rel="icon" href="data:,"><body>${body}</body>`;
const server = createServer((req, res) => {
  const url = new URL(req.url, "http://x");
  if (url.pathname === "/bounce") {
    req.resume();
    res.writeHead(303, { location: `https://${url.searchParams.get("to")}.test:${tlsServer.address().port}/saved` });
    return res.end();
  }
  res.writeHead(200, { "content-type": "text/html" });
  if (url.pathname === "/login")
    return res.end(page("Login", `<form action="/done" method="${url.searchParams.has("get") ? "get" : "post"}"><input name="u" id="u" autocomplete="username"><input type="password" name="p" id="p" autocomplete="current-password"><button id="go">Sign in</button></form>`));
  if (url.pathname === "/done") return res.end(page("Done", "signed in"));
  const field = (id, autocomplete, label) => `<label>${label} <input id="${id}" name="${id}" autocomplete="${autocomplete}"></label><br>`;
  if (url.pathname === "/address")
    return res.end(page("Address", `<form action="${url.searchParams.has("bounce") ? `/bounce?to=${url.searchParams.get("bounce")}` : "/saved"}" method="post">${field("name", "name", "Name")}${field("street", "street-address", "Street")}${field("city", "address-level2", "City")}${field("state", "address-level1", "State")}${field("zip", "postal-code", "ZIP")}${field("country", "country-name", "Country")}<button id="go">Save</button></form>`));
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
  tabs: [{ id: "a", url: `${base}/login`, title: "Login" }],
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
});

const HELPERS = `
const C = globalThis.expo.modules.SolaraCEF;
const M = globalThis.expo.modules.SolaraMedia;
const settle = (ms) => new Promise((r) => setTimeout(r, ms));
const act = (n, a) => C.devWindow(n, a);
const click = (n, p) => act(n, "mouse:moved:" + Math.round(p[0]) + "," + Math.round(p[1])).then(() => settle(60))
  .then(() => act(n, "mouse:down:" + Math.round(p[0]) + "," + Math.round(p[1]))).then(() => settle(60)).then(() => act(n, "mouse:up:" + Math.round(p[0]) + "," + Math.round(p[1])));
const prompts = () => M.devPromptState("a").then(JSON.parse);
const native = (w = "w1") => M.describePaneOverlays(w).then(JSON.parse);
const promptIn = (w, kind) => native(w).then((d) => { const p = d && d.tabs && d.tabs.a && d.tabs.a[kind]; return p && !p.hidden ? p : null; });
const rnDrawn = (name) => acPerf.findFibers(name, 5).filter((f) => !!f.child).length;
const rnPrompt = () => rnDrawn("PasswordPrompt");
const pageEvent = (name, payload) => name === "onAutofillPrompt" ? globalThis.expo.modules.SolaraTabPool.devPageEvent("a", name, payload) : M.devPromptFixture("a", name, payload);
`;
let app = null;
const run = (body, timeout = 20000) => app.eval(`${HELPERS}\n${body}`, { timeout });
const until = async (what, test, ms = 8000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    last = await (typeof test === "string" ? run(test) : test()).catch((e) => ({ error: String(e.message ?? e) }));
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
    current = await run(`return promptIn(${jsLiteral(windowId)}, ${jsLiteral(kind)});`);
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
  await until("the login page", `return ac.store.getState().tabs.a?.title === "Login" && !ac.store.getState().live.a?.isLoading || null;`, 10000);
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
      ready: safe ? "return !!ac.store.getState()" : "return !!ac.store.getState().windows.w1",
    });
    if (safe) {
      await rep.check("safe-permission-lifetime", async () => {
        const status = await run('return globalThis.expo.modules.SolaraStoreAdapter.status();');
        if (!status?.safeMode) throw new Error("the app did not enter Safe Mode");
        const url = `${base}/other?safe`;
        const { windowId, tabId } = await run(`const initial = ac.store.getState();
          const windowId = initial.createWindow({ url: ${jsLiteral(url)} });
          const window = ac.store.getState().windows[windowId];
          return { windowId, tabId: window.activeTabIds[window.profileId] };`);
        const target = await until("the Safe Mode page", () => app.pageTarget(url), 15000);
        const cdp = await devtools(target);
        try {
          await cdp.send("Runtime.evaluate", { expression: "navigator.geolocation.getCurrentPosition(() => {}, () => {}); true", userGesture: true });
        } finally {
          cdp.close();
        }
        const tab = jsLiteral(tabId);
        const state = `M.devPromptState(${tab}).then((s) => JSON.parse(s).permission ?? null)`;
        const request = await until("the Safe Mode permission receipt", `return ${state};`, 8000);
        await untilSnapshot("the Safe Mode permission view", (window) =>
          window?.paneOverlays?.tabs?.[tabId]?.permission?.hidden === false, windowId, 8000);
        await run(`return ac.webviews.get(${tab}).reload().then(() => true);`);
        await until("the Safe Mode reload retires the receipt", `return ${state}.then((p) => !p || null);`, 8000);
        if (await run(`return M.devPromptAnswer(${tab}, "permission", ${jsLiteral(request.id)}, "accept", "");`))
          throw new Error("Safe Mode accepted the old permission receipt");
        return { permission: request.permissions };
      });
      await app.quit();
      app = null;
      continue;
    }
    await until("page A", `return ac.store.getState().tabs.a?.title === "Login" || null;`, 15000);
    const number = await until("window w1", `const id = Object.entries(ac.pageState.getState().browsers ?? {}).find(([, t]) => t === "a")?.[0]; return id ? C.devWindowNumber(Number(id)) : null;`, 15000);
    await untilSnapshot("page pool and hosted prompts", async (window, state) => {
      const served = await run(`return !!globalThis.expo.modules.SolaraTabPool?.available?.() && !!ac.webviews.get("a") && !acPerf.findFibers("TabWebView", 5).length;`);
      const kinds = await run(`return globalThis.expo.modules.SolaraHosted.kinds();`);
      return served === !inline && kinds.includes("panePrompts") && state.poolAvailable === served && window?.chromeWindowNumber === number &&
        window.mediaKinds.includes("panePrompts") === kinds.includes("panePrompts");
    });

    if (args.includes("--credential-gate")) {
      await rep.check(`${tag}-gate-revision-order`, async () => {
        const recorded = await run(`return C.devCredentialNoteRace();`);
        if (recorded !== "current") throw new Error(`the gate kept ${recorded === "stale" ? "the older revision's" : "no"} assignment`);
        return { recorded };
      });
      await rep.check(`${tag}-gate-freed-view-routes`, async () => {
        if (await run(`return C.devCredentialRouteLeak();`)) throw new Error("a freed view's offer routes stayed in the table");
        return { leaked: false };
      });
      await rep.check(`${tag}-gate-rekeyed-view-routes`, async () => {
        if (!(await run(`return typeof C.devCredentialRouteRekey === "function" && C.devCredentialRouteRekey();`)))
          throw new Error("routes held under the view's own key outlived its new transfer key");
        return { moved: true };
      });
      await rep.check(`${tag}-gate-prunes-removed-tabs`, async () => {
        if (!(await run(`return typeof C.devCredentialPrunesRemovedTab === "function" && C.devCredentialPrunesRemovedTab();`)))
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
      const towns = [];
      const addressSaved = (town, profile = "") => run(`return C.listAddresses(${jsLiteral(profile)}).then((r) => (r?.addresses ?? []).some((x) => x.city === ${jsLiteral(town)}));`);
      const addressCount = () => run(`return C.listAddresses("").then((r) => (r?.addresses ?? []).length).catch(() => null);`);
      const current = () => run(`const p = ac.pageState.getState().pages.a?.autofillPrompt; return p && !p.closed ? { id: p.id ?? null, receipt: p.receipt ?? null, presentation: p.presentation ?? null, kind: p.kind, origin: p.origin ?? null } : null;`);
      const same = (a, b) => !!a && !!b && (a.receipt ? a.receipt === b.receipt : a.id === b.id);
      let lastShown = null;
      const autofillOffer = (what = "the address offer") => until(what, async () => {
        const p = await current();
        return p && p.kind === "saveAddress" && !same(p, lastShown) ? p : null;
      }, 12000).then((p) => { lastShown = p; return p; });
      const sendAddress = async (bounce = null) => {
        const n = ++serial;
        const town = `Fixtureville ${process.pid % 1000} ${n}`;
        towns.push(town);
        formBase = `https://f${process.pid % 1000}x${n}.test:${tlsServer.address().port}`;
        const url = `${formBase}/address?n=${n}${bounce ? `&bounce=${bounce}` : ""}`;
        await run(`ac.store.getState().navigate("a", ${jsLiteral(url)}, { userInitiated: true }); return true;`);
        await until("the address form", `return ac.store.getState().tabs.a?.url === ${jsLiteral(url)} && ac.store.getState().tabs.a?.title === "Address" && !ac.store.getState().live.a?.isLoading || null;`, 15000);
        const target = await until("its DevTools target", async () => (await app.pageTarget(url)) ?? null, 5000);
        const cdp = await devtools(target);
        try {
          for (const [id, text] of [["name", `Fixture Person ${n}`], ["street", `${n} Fixture Lane`], ["city", town], ["state", "IL"], ["zip", "62701"], ["country", "United States"]]) {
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
        await until("the form sent", `return ac.store.getState().tabs.a?.title === "Saved" && !ac.store.getState().live.a?.isLoading || null;`, 15000);
        return town;
      };
      const windowNumber = () => until("the page's window", `const id = Object.entries(ac.pageState.getState().browsers ?? {}).find(([, t]) => t === "a")?.[0]; return id ? C.devWindowNumber(Number(id)) : null;`, 8000);
      const answerAutofill = (shown, action) => run(`const view = ac.webviews.get("a");
        return typeof view.answerAutofillOffer === "function"
          ? view.answerAutofillOffer({ receipt: ${jsLiteral(shown.receipt ?? "")}, presentation: ${jsLiteral(shown.presentation ?? "")} }, ${jsLiteral(action)})
          : Promise.resolve(view.resolveAutofillPrompt(${jsLiteral(shown.id ?? 0)}, ${jsLiteral(action)})).then(() => null);`);
      const clickAutofill = async (windowId = "w1", action = "accept") => {
        const shown = await until("the native autofill card", `return promptIn(${jsLiteral(windowId)}, "autofill").then((p) => p?.controls[${jsLiteral(action)}] ? p : null);`, 8000);
        await sleep(800);
        await run(`return click(${jsLiteral(await windowNumber())}, ${jsLiteral(centre(shown.controls[action]))}).then(() => true);`);
      };
      const holdingAutofill = `const view = ac.webviews.get("a");
        const name = typeof view.answerAutofillOffer === "function" ? "answerAutofillOffer" : "resolveAutofillPrompt";
        const original = view[name];
        view[name] = (...args) => new Promise((done, reject) => {
          globalThis.releaseFixtureAutofillAnswer = () => {
            delete globalThis.releaseFixtureAutofillAnswer;
            return Promise.resolve(original.apply(view, args)).then((outcome) => { done(outcome); return outcome ?? null; }, (error) => { reject(error); return "failed"; });
          };
          view[name] = original;
        });`;
      const holdAutofill = async (shown) => {
        if (inline) {
          await run(`${holdingAutofill}
            void (name === "answerAutofillOffer"
              ? view.answerAutofillOffer({ receipt: ${jsLiteral(shown.receipt ?? "")}, presentation: ${jsLiteral(shown.presentation ?? "")} }, "accept")
              : view.resolveAutofillPrompt(${jsLiteral(shown.id ?? 0)}, "accept")).catch(() => {}); return true;`);
        } else {
          await run(`${holdingAutofill}\nreturn true;`);
          await clickAutofill();
        }
        await until("the autofill answer is held", "return typeof globalThis.releaseFixtureAutofillAnswer === 'function' || null;");
      };
      const releaseAutofill = () => run("return globalThis.releaseFixtureAutofillAnswer();").catch((error) => `failed: ${error.message}`);
      const answerOwnAutofill = async (shown, town, windowId = "w1") => {
        if (inline) {
          const outcome = await answerAutofill(shown, "accept");
          if (outcome !== null && outcome !== "applied") throw new Error(`the current autofill offer answered ${outcome}`);
        } else {
          await clickAutofill(windowId);
        }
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
        await run("return typeof globalThis.releaseFixtureAutofillAnswer === 'function' ? globalThis.releaseFixtureAutofillAnswer() : null;").catch(() => null);
        const left = await current().catch(() => null);
        if (left) await answerAutofill(left, "dismiss").catch(() => null);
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
        const town = await sendAddress(`r${process.pid % 1000}x${serial + 1}`);
        const source = formBase;
        const shown = await autofillOffer("the offer after a cross-origin redirect");
        const landed = await run(`return ac.store.getState().tabs.a?.url ?? null;`);
        if (!landed?.includes(`://r${process.pid % 1000}x`)) throw new Error("the submission did not land on the other origin");
        if (shown.origin !== source) throw new Error("the card does not name the form's own origin");
        await answerOwnAutofill(shown, town);
        return { saved: true, sourceOrigin: true };
      });

      await lifetime("later-navigation-retires", async () => {
        const town = await sendAddress();
        const shown = await autofillOffer();
        await run(`ac.store.getState().navigate("a", ${jsLiteral(`${secureBase}/other?autofill-later`)}, { userInitiated: true }); return true;`);
        await until("the navigation away", `return ac.store.getState().tabs.a?.title === "Other" && !ac.store.getState().live.a?.isLoading || null;`, 10000);
        await until("the offer retires", async () => (await current()) ? null : true, 5000);
        const outcome = await answerAutofill(shown, "accept");
        await stale(town, "an offer answered after a later navigation saved");
        return { outcome };
      });

      await lifetime("navigation-answer", async () => {
        const town = await sendAddress();
        await holdAutofill(await autofillOffer());
        await run(`ac.store.getState().navigate("a", ${jsLiteral(`${secureBase}/other?autofill-away`)}, { userInitiated: true }); return true;`);
        await until("the navigation away", `return ac.store.getState().tabs.a?.title === "Other" && !ac.store.getState().live.a?.isLoading || null;`, 10000);
        const held = await releaseAutofill();
        await stale(town, "an answer held across a navigation away saved");
        await freshAddress();
        return { held };
      });

      await lifetime("consumed-answer", async () => {
        const town = await sendAddress();
        const shown = await autofillOffer();
        await answerAutofill(shown, "dismiss");
        await until("the dismissed offer goes", async () => (await current()) ? null : true, 5000);
        const again = await answerAutofill(shown, "accept");
        await stale(town, "a dismissed offer accepted another answer");
        await freshAddress();
        return { again };
      });

      await lifetime("revoked-between-claim-and-apply", async () => {
        const town = await sendAddress();
        const shown = await autofillOffer();
        if (!(await run(`return typeof C.devCredentialRevokeBeforeApply === "function" ? C.devCredentialRevokeBeforeApply(true).then(() => true) : false;`)))
          throw new Error("the DEBUG revoke-before-apply hook is missing");
        let outcome = null;
        try {
          if (inline) outcome = await answerAutofill(shown, "accept");
          else await clickAutofill();
          await sleep(900);
        } finally {
          await run(`return C.devCredentialRevokeBeforeApply(false).then(() => true);`);
        }
        await stale(town, "an answer claimed before a revocation and applied after it saved");
        if (inline && outcome !== "retired") throw new Error(`the interleaved answer returned ${outcome}`);
        await freshAddress();
        return { outcome };
      });

      await lifetime("back-forward-answer", async () => {
        const town = await sendAddress();
        await holdAutofill(await autofillOffer());
        const savedUrl = await run(`return ac.store.getState().tabs.a?.url ?? null;`);
        await run(`ac.store.getState().navigate("a", ${jsLiteral(`${secureBase}/other?autofill-bfcache`)}, { userInitiated: true }); return true;`);
        await until("the navigation away", `return ac.store.getState().tabs.a?.title === "Other" && !ac.store.getState().live.a?.isLoading || null;`, 10000);
        await run(`return ac.webviews.get("a").goBack().then(() => true);`);
        await until("back on the result page", `return ac.store.getState().tabs.a?.url === ${jsLiteral(savedUrl)} && !ac.store.getState().live.a?.isLoading || null;`, 10000);
        const held = await releaseAutofill();
        await stale(town, "an answer held across leaving and returning to the page saved");
        await freshAddress();
        return { held };
      });

      await lifetime("profile-answer", async () => {
        const town = await sendAddress();
        await holdAutofill(await autofillOffer());
        await run(`const S = () => ac.store.getState(); const before = Object.keys(S().profiles); S().createProfile({ name: "Work" });
          globalThis.__work = Object.keys(S().profiles).find((k) => !before.includes(k)); S().moveTabToProfile("a", globalThis.__work); return true;`);
        await until("the tab in the other profile", "return ac.store.getState().tabs.a?.profileId === globalThis.__work || null;", 8000);
        await run(`ac.store.getState().moveTabToProfile("a", "default"); return true;`);
        await until("the tab back home", `return ac.store.getState().tabs.a?.profileId === "default" || null;`, 8000);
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
          await run(`ac.store.getState().updateSettings({ warnBeforeQuitting: false, restoreSession: true }); return true;`);
          await holdAutofill(lastShown);
          await run('globalThis.__quitTrace = []; globalThis.__quitSubscription = ac.shell.onAppEvent((e) => { if (e.type === "willQuit" || e.type === "quitCancelled") __quitTrace.push(e.type); }); return true;');
          if (await run('return expo.modules.SolaraApp.devPostKey("w1", "menu:q", 12, ["command"]);') !== true) throw new Error("the quit key was not posted");
          await until("the page asks before unloading", async () => dialogs.includes("beforeunload") || null, 10000);
          await cdp.send("Page.handleJavaScriptDialog", { accept: false });
          await until("the quit is cancelled", 'return __quitTrace.includes("quitCancelled") || null;', 10000);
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
        await holdAutofill(await autofillOffer());
        await run(`ac.store.getState().newTab("w1"); return true;`);
        const to = await run(`return ac.store.getState().moveTabsToWindow(["a"], null) ?? null;`);
        if (!to) throw new Error("no new window");
        await until("the tab in the destination", `return ac.store.getState().tabs.a?.windowId === ${jsLiteral(to)} || null;`, 8000);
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

    if (args.includes("--password-lifetimes")) {
      const saved = async (username, windowId = "w1") =>
        (await app.snapshot({ windowId, savedLogin: { origin: base, username } })).savedLogin?.exists === true;
      const windowNumber = () => until("the page's window", `const id = Object.entries(ac.pageState.getState().browsers ?? {}).find(([, t]) => t === "a")?.[0]; return id ? C.devWindowNumber(Number(id)) : null;`, 8000);
      const offer = () => until("the offer in the store", `const p = ac.pageState.getState().pages.a?.passwordPrompt; return p && (p.state === "save" || p.state === "update") ? p : null;`, 10000);
      const login = async (tag) => {
        await run(`ac.store.getState().navigate("a", ${jsLiteral(`${base}/login?${tag}`)}, { userInitiated: true }); return true;`);
        await until("the login page", `return ac.store.getState().tabs.a?.url === ${jsLiteral(`${base}/login?${tag}`)} || null;`, 10000);
      };
      const card = (windowId = "w1", action = "save") =>
        until("the native password card", `return promptIn(${jsLiteral(windowId)}, "password").then((p) => p?.controls[${jsLiteral(action)}] ? p : null);`, 8000);
      const clickCard = async (windowId = "w1", action = "save") => {
        const shown = await card(windowId, action);
        await sleep(800);
        await run(`return click(${jsLiteral(await windowNumber())}, ${jsLiteral(centre(shown.controls[action]))}).then(() => true);`);
      };
      const answerOffer = (shown, action, username) => run(`const view = ac.webviews.get("a");
        return typeof view.answerPasswordOffer === "function"
          ? view.answerPasswordOffer({ receipt: ${jsLiteral(shown.receipt ?? "")}, presentation: ${jsLiteral(shown.presentation ?? "")} }, ${jsLiteral(action)}${username ? `, { username: ${jsLiteral(username)} }` : ""})
          : view.resolvePasswordPrompt(${jsLiteral(action)}${username ? `, { username: ${jsLiteral(username)} }` : ""}).then(() => null);`);
      const holding = `const view = ac.webviews.get("a");
        const name = typeof view.answerPasswordOffer === "function" ? "answerPasswordOffer" : "resolvePasswordPrompt";
        const original = view[name];
        view[name] = (...args) => new Promise((done, reject) => {
          globalThis.releaseFixturePasswordAnswer = () => {
            delete globalThis.releaseFixturePasswordAnswer;
            return Promise.resolve(original.apply(view, args)).then((outcome) => { done(outcome); return outcome ?? null; }, (error) => { reject(error); return "failed"; });
          };
          view[name] = original;
        });`;
      const answerHeld = async () => {
        if (inline) {
          const shown = await offer();
          await run(`${holding}
            void view.answerPasswordOffer({ receipt: ${jsLiteral(shown.receipt ?? "")}, presentation: ${jsLiteral(shown.presentation ?? "")} }, "save",
            { username: ${jsLiteral(shown.username)} }).catch(() => {}); return true;`);
        } else {
          await run(`${holding}\nreturn true;`);
          await clickCard();
        }
        await until("the answer is held in the adapter", "return typeof globalThis.releaseFixturePasswordAnswer === 'function' || null;");
      };
      const release = () => run("return globalThis.releaseFixturePasswordAnswer();");
      const answerOwn = async (username, windowId = "w1") => {
        if (inline) {
          const outcome = await answerOffer(await offer(), "save", username);
          if (outcome !== "applied") throw new Error(`the current offer answered ${outcome}`);
        } else {
          await clickCard(windowId);
        }
        await until("the current offer saves through its own card", () => saved(username, windowId), 8000).catch(async (error) => {
          const facts = await run(`const p = ac.pageState.getState().pages.a?.passwordPrompt;
            return C.listPasswords("").then((r) => (r?.passwords ?? []).length).catch(() => null)
              .then((rows) => ({ outcomes: globalThis.__passwordOutcomes ?? null, offer: p ? p.state + (p.receipt ? "+receipt" : "") : null, rows }));`).catch(() => null);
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
      await run(`const view = ac.webviews.get("a");
        if (typeof view.answerPasswordOffer === "function" && !view.__recording) {
          const original = view.answerPasswordOffer;
          view.answerPasswordOffer = (...args) => Promise.resolve(original.apply(view, args)).then((outcome) => {
            (globalThis.__passwordOutcomes ??= []).push(outcome);
            return outcome;
          });
          view.__recording = true;
        }
        return true;`);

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
        await run(`ac.store.getState().navigate("a", ${jsLiteral(`${base}/other?away`)}, { userInitiated: true }); return true;`);
        await until("the navigation", `return ac.store.getState().tabs.a?.url === ${jsLiteral(`${base}/other?away`)} && !ac.store.getState().live.a?.isLoading || null;`, 10000);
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
        const shown = await offer();
        if (inline) {
          await answerOffer(shown, "dismiss");
        } else {
          await clickCard("w1", "dismiss");
          await promptGone("w1", "password");
        }
        if (!inline) await until("dismiss reaches the answer adapter", "return !ac.pageState.getState().pages.a?.passwordPrompt || null;");
        const again = await answerOffer(shown, "save");
        await sleep(900);
        if (await saved(username)) throw new Error("a dismissed operation accepted another answer");
        await freshSave(username);
        return { again };
      });

      await lifetime("revoked-between-claim-and-apply", async () => {
        const username = "solara-interleave-fixture-user";
        await login("interleave");
        await submit(username, "solara-interleave-fixture-first");
        const shown = await offer();
        if (!(await run(`return typeof C.devCredentialRevokeBeforeApply === "function" ? C.devCredentialRevokeBeforeApply(true).then(() => true) : false;`)))
          throw new Error("the DEBUG revoke-before-apply hook is missing");
        let outcome = null;
        try {
          if (inline) outcome = await answerOffer(shown, "save", username);
          else await clickCard();
          await sleep(900);
        } finally {
          await run(`return C.devCredentialRevokeBeforeApply(false).then(() => true);`);
        }
        if (await saved(username)) throw new Error("an answer claimed before a revocation and applied after it saved");
        if (inline && outcome !== "retired") throw new Error(`the interleaved answer returned ${outcome}`);
        await freshSave(username);
        return { outcome };
      });

      await lifetime("profile-answer", async () => {
        const username = "solara-profile-fixture-user";
        await login("profile");
        await submit(username, "solara-profile-fixture-first");
        await answerHeld();
        await run(`const S = () => ac.store.getState(); const before = Object.keys(S().profiles); S().createProfile({ name: "Work" });
          globalThis.__work = Object.keys(S().profiles).find((k) => !before.includes(k)); S().moveTabToProfile("a", globalThis.__work); return true;`);
        await until("the tab in the other profile", "return ac.store.getState().tabs.a?.profileId === globalThis.__work || null;", 8000);
        await run(`ac.store.getState().moveTabToProfile("a", "default"); return true;`);
        await until("the tab back home", `return ac.store.getState().tabs.a?.profileId === "default" || null;`, 8000);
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
          await run(`ac.store.getState().updateSettings({ warnBeforeQuitting: false, restoreSession: true }); return true;`);
          await answerHeld();
          await run('globalThis.__quitTrace = []; globalThis.__quitSubscription = ac.shell.onAppEvent((e) => { if (e.type === "willQuit" || e.type === "quitCancelled") __quitTrace.push(e.type); }); return true;');
          if (await run('return expo.modules.SolaraApp.devPostKey("w1", "menu:q", 12, ["command"]);') !== true) throw new Error("the quit key was not posted");
          await until("the page asks before unloading", async () => dialogs.includes("beforeunload") || null, 10000);
          await cdp.send("Page.handleJavaScriptDialog", { accept: false });
          await until("the quit is cancelled", 'return __quitTrace.includes("quitCancelled") || null;', 10000);
        } finally {
          await cdp.send("Runtime.evaluate", { expression: "onbeforeunload = null; true" }).catch(() => {});
          cdp.close();
        }
        const outcome = await release();
        await sleep(900);
        if (await saved(username)) throw new Error("an answer held across a cancelled quit saved");
        if (!inline) await until("the pre-quit card is gone", `return promptIn("w1", "password").then((p) => !p || null);`, 5000);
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
          await until("the fragment change", `return ac.store.getState().tabs.a?.url?.endsWith("#section") || null;`, 8000);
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
        await until("a pushState that changes the page drops the offer, as on main", "return !ac.pageState.getState().pages.a?.passwordPrompt || null;", 8000);
        if (!inline) await promptGone("w1", "password");
        return { fragmentKept: true, pushStateDropped: true };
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
        const doneUrl = await run(`return ac.store.getState().tabs.a?.url ?? null;`);
        await answerHeld();
        await run(`ac.store.getState().navigate("a", ${jsLiteral(`${base}/other?bfcache`)}, { userInitiated: true }); return true;`);
        await until("the navigation away", `return ac.store.getState().tabs.a?.url === ${jsLiteral(`${base}/other?bfcache`)} && !ac.store.getState().live.a?.isLoading || null;`, 10000);
        await run(`return ac.webviews.get("a").goBack().then(() => true);`);
        await until("back on the result page", `return ac.store.getState().tabs.a?.url === ${jsLiteral(doneUrl)} && !ac.store.getState().live.a?.isLoading || null;`, 10000);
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
          await run(`ac.store.getState().navigate("a", ${jsLiteral(from)}, { userInitiated: true }); return true;`);
          await until("the opener page", `return ac.store.getState().tabs.a?.url === ${jsLiteral(from)} && !ac.store.getState().live.a?.isLoading || null;`, 10000);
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
        const before = (await offer()).presentation;
        await answerHeld();
        await run(`ac.store.getState().newTab("w1"); return true;`);
        const to = await run(`return ac.store.getState().moveTabsToWindow(["a"], null) ?? null;`);
        if (!to) throw new Error("no new window");
        if (!inline) await until("the card in the destination", `return promptIn(${jsLiteral(to)}, "password");`, 8000);
        else await until("the tab in the destination", `return ac.store.getState().tabs.a?.windowId === ${jsLiteral(to)} || null;`, 8000);
        const outcome = await release();
        await sleep(900);
        if (await saved(username, to)) throw new Error("an answer held across a host move saved");
        if (inline) await until("a fresh card after the move", `return (ac.pageState.getState().pages.a?.passwordPrompt?.presentation ?? ${jsLiteral(before)}) !== ${jsLiteral(before)} || null;`, 8000);
        await answerOwn(username, to);
        return { held: outcome };
      });

      await app.quit();
      app = null;
      continue;
    }

    if (!inline) await rep.check(`${tag}-password-save`, async () => {
      const username = "solara-canary-credential-user";
      const password = "solara-canary-credential-pass";
      await submit(username, password);
      await until("the prompt reaches the store", `return ac.pageState.getState().pages.a?.passwordPrompt?.state === "save" || null;`, 10000);
      const shown = await until("the native prompt", `return promptIn("w1", "password").then((p) => p?.controls.save || p?.controls.Save ? p : null);`, 6000);
      const snapshot = await crossPrompt("w1", "password", shown);
      const receipt = await run(`return ac.pageState.getState().pages.a?.passwordPrompt?.receipt ?? null;`);
      if (!receipt) throw new Error("the offer reached the store without its receipt");
      const recent = await run(`const id = Object.entries(ac.pageState.getState().browsers ?? {}).find(([, t]) => t === "a")?.[0]; return id ? C.devEvents(Number(id)) : null;`);
      if (!recent?.some((event) => event.name === "passwordPrompt" && event.payload?.state === "save")) throw new Error("no fresh password diagnostic record");
      if ([shown, snapshot, recent].some((record) => {
        const encoded = JSON.stringify(record ?? null);
        return encoded.includes(username) || encoded.includes(password) || encoded.includes(receipt);
      })) throw new Error("password diagnostics include a credential marker");
      if (await run(`return rnPrompt();`)) throw new Error("RN still draws the password prompt");
      const [fx, fy, fw] = shown.frame;
      const [cx, cy, cw] = shown.card;
      if (Math.abs(cw - 350) > 0.5 || Math.abs(fx + fw - 8 - (cx + cw)) > 0.5 || Math.abs(fy + 8 - cy) > 0.5)
        throw new Error(`card ${JSON.stringify(shown.card)} in pane ${JSON.stringify(shown.frame)}`);
      for (const action of ["never", "dismiss", "save"]) if (!shown.controls[action]) throw new Error(`missing password control ${action}`);
      await sleep(800);
      await run(`return click(${jsLiteral(number)}, ${jsLiteral(centre(shown.controls.save))}).then(() => true);`);
      await until("the prompt closes", `return native().then((d) => !d || !d.tabs.a || !d.tabs.a.password || null);`, 3000);
      await promptGone("w1", "password");
      await until("the store's prompt clears", `return !ac.pageState.getState().pages.a?.passwordPrompt || null;`, 3000);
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

    if (!inline) await rep.check(`${tag}-password-gone-on-navigation`, async () => {
      await run(`ac.store.getState().navigate("a", ${jsLiteral(`${base}/login`)}, { userInitiated: true }); return true;`);
      await submit("solara-grace-marker", "solara-grace-marker-pass");
      await until("a second prompt", `return ac.pageState.getState().pages.a?.passwordPrompt || null;`, 10000);
      const second = await until("the native prompt", `return native().then((d) => d && d.tabs.a && d.tabs.a.password || null);`, 6000);
      if (JSON.stringify(second).includes("solara-grace-marker")) throw new Error("password diagnostics include a credential marker");
      await run(`ac.store.getState().navigate("a", ${jsLiteral(`${base}/other`)}, { userInitiated: true }); return true;`);
      await until("the store's prompt clears", `return !ac.pageState.getState().pages.a?.passwordPrompt || null;`, 8000);
      await until("the native prompt goes", `return native().then((d) => !d || !d.tabs.a || !d.tabs.a.password || null);`, 4000);
      await promptGone("w1", "password");
      return true;
    });

    await rep.check(`${tag}-external-app`, async () => {
      const url = `${base}/other`;
      await run(`const s = ac.store.getState(); if (s.tabs.a?.url !== ${jsLiteral(url)}) s.navigate("a", ${jsLiteral(url)}, { userInitiated: true }); return true;`);
      const target = await until("its DevTools target", async () => (await app.pageTarget(url)) ?? null, 10000);
      const cdp = await devtools(target);
      try {
        await cdp.send("Runtime.evaluate", { expression: "location.href = 'solaracore-no-such-app://hello'", userGesture: true });
      } finally {
        cdp.close();
      }
      await until("the request reaches Swift", `return prompts().then((p) => p.externalApp || null);`, 8000);
      const shown = await until("the native prompt", `return native().then((d) => d && d.tabs.a && d.tabs.a.externalApp && !d.tabs.a.externalApp.hidden && d.tabs.a.externalApp.controls.OK ? d.tabs.a.externalApp : null);`, 6000);
      await crossPrompt("w1", "externalApp", shown);
      if (await run(`return rnDrawn("ExternalAppPrompt");`)) throw new Error("RN still draws the external app prompt");
      const [fx, fy, fw] = shown.frame;
      const [cx, cy, cw] = shown.card;
      if (Math.abs(cw - 340) > 0.5 || Math.abs(fy + 8 - cy) > 0.5 || cx < fx + 8 - 0.5 || cx + cw > fx + fw - 8 + 0.5)
        throw new Error(`card ${JSON.stringify(shown.card)} in pane ${JSON.stringify(shown.frame)}`);
      await sleep(800);
      await run(`return click(${jsLiteral(number)}, ${jsLiteral(centre(shown.controls.OK))}).then(() => true);`);
      await until("the prompt closes", `return native().then((d) => !d || !d.tabs.a || !d.tabs.a.externalApp || null);`, 3000);
      await promptGone("w1", "externalApp");
      await until("the native request clears", `return prompts().then((p) => !p.externalApp || null);`, 3000);
      return { card: shown.card };
    });

    if (!inline) await rep.check(`${tag}-autofill`, async () => {
      const marker = "solara-canary-autofill-card";
      const card = (id) => ({ id, receipt: `a0.${id}`, presentation: String(id), kind: "saveCard", origin: base, title: "Save card?", message: "To pay faster next time", accept: marker, decline: "No thanks", footer: "", lines: ["Visa ending in 1111", marker] });
      await run(`return pageEvent("onAutofillPrompt", ${jsLiteral(card(41))});`);
      await until("the prompt reaches the store", `return ac.pageState.getState().pages.a?.autofillPrompt?.id === 41 || null;`, 4000);
      if (await run(`return ac.pageState.getState().pages.a?.autofillPrompt?.receipt !== undefined && pageEvent("onAutofillPrompt", { id: 40, kind: "saveCard", origin: ${jsLiteral(base)}, title: "Save card?", message: "", accept: "Save", decline: "No", footer: "", lines: [] }).then(() => new Promise((r) => setTimeout(r, 300))).then(() => ac.pageState.getState().pages.a?.autofillPrompt?.id === 40);`))
        throw new Error("an autofill offer without a receipt replaced the shown one");
      const shown = await until("the native prompt", `return promptIn("w1", "autofill").then((p) => p?.controls.decline ? p : null);`, 6000);
      const snapshot = await crossPrompt("w1", "autofill", shown);
      if ([shown, snapshot].some((record) => JSON.stringify(record).includes(marker)) || Object.hasOwn(shown, "key"))
        throw new Error("autofill diagnostics include offer data");
      if (await run(`return rnDrawn("AutofillPrompt");`)) throw new Error("RN still draws the autofill prompt");
      const [fx, fy, fw] = shown.frame;
      const [cx, cy, cw] = shown.card;
      if (Math.abs(cw - 350) > 0.5 || Math.abs(fx + fw - 8 - (cx + cw)) > 0.5 || Math.abs(fy + 8 - cy) > 0.5)
        throw new Error(`card ${JSON.stringify(shown.card)} in pane ${JSON.stringify(shown.frame)}`);
      if (!shown.controls.accept) throw new Error("missing autofill accept control");
      await sleep(800);
      await run(`return click(${jsLiteral(number)}, ${jsLiteral(centre(shown.controls.decline))}).then(() => true);`);
      await until("the prompt closes", `return native().then((d) => !d || !d.tabs.a || !d.tabs.a.autofill || null);`, 3000);
      await promptGone("w1", "autofill");
      await until("the store's prompt clears", `return !ac.pageState.getState().pages.a?.autofillPrompt || null;`, 3000);
      await run(`return pageEvent("onAutofillPrompt", ${jsLiteral(card(42))});`);
      const secondAutofill = await until("a second native prompt", `return native().then((d) => d && d.tabs.a && d.tabs.a.autofill || null);`, 4000);
      await crossPrompt("w1", "autofill", secondAutofill);
      await run(`return pageEvent("onAutofillPrompt", { id: 42, receipt: "a0.42", closed: true });`);
      await until("the closed event takes it down", `return native().then((d) => !d || !d.tabs.a || !d.tabs.a.autofill || null);`, 3000);
      await promptGone("w1", "autofill");
      return { card: shown.card };
    });

    await rep.check(`${tag}-engine-offer`, async () => {
      const drm = `return pageEvent("onPageMessage", { kind: "drm", data: { keySystem: "com.widevine.alpha" } });`;
      if (!await run(drm)) throw new Error("the native page rejected the DRM fixture");
      const original = await until("the first offer receipt", `return prompts().then((p) => p.engineOffer ?? null);`);
      const replacement = `${base}/other?engine-replacement`;
      await run(`ac.store.getState().navigate("a", ${jsLiteral(replacement)}, { userInitiated: true }); return true;`);
      await until("the replacement document", `return ac.store.getState().tabs.a?.url === ${jsLiteral(replacement)} && !ac.store.getState().live.a?.isLoading || null;`);
      await until("the old offer retires", `return prompts().then((p) => !p.engineOffer || null);`);
      if (!await run(drm)) throw new Error("the replacement page rejected the DRM fixture");
      const current = await until("a fresh offer receipt", `return prompts().then((p) => p.engineOffer ?? null);`);
      if (current.id === original.id || await run(`return M.devPromptAnswer("a", "engineOffer", ${jsLiteral(original.id)}, "stay", "");`))
        throw new Error("the replacement page accepted the old offer receipt");
      const shown = await until("the native offer", `return native().then((d) => d && d.tabs.a && d.tabs.a.engineOffer && !d.tabs.a.engineOffer.hidden && d.tabs.a.engineOffer.controls["Stay on Page"] ? d.tabs.a.engineOffer : null);`, 6000);
      await crossPrompt("w1", "engineOffer", shown);
      if (await run(`return rnDrawn("EngineOfferPrompt");`)) throw new Error("RN still draws the engine offer");
      const [fx, fy, fw] = shown.frame;
      const [cx, cy, cw] = shown.card;
      if (Math.abs(cw - 320) > 0.5 || Math.abs(fy + 8 - cy) > 0.5 || cx < fx + 8 - 0.5 || cx + cw > fx + fw - 8 + 0.5)
        throw new Error(`card ${JSON.stringify(shown.card)} in pane ${JSON.stringify(shown.frame)}`);
      if (!shown.controls["Open in WebKit"]) throw new Error(`no Open in WebKit: ${Object.keys(shown.controls)}`);
      await sleep(800);
      await run(`return click(${jsLiteral(number)}, ${jsLiteral(centre(shown.controls["Stay on Page"]))}).then(() => true);`);
      await until("the offer goes", `return native().then((d) => !d || !d.tabs.a || !d.tabs.a.engineOffer || null);`, 3000);
      await promptGone("w1", "engineOffer");
      await run(`return pageEvent("onPageMessage", { kind: "drm", data: { keySystem: "com.widevine.alpha" } });`);
      await sleep(600);
      if (await run(`return native().then((d) => !!(d && d.tabs.a && d.tabs.a.engineOffer));`)) throw new Error("the declined site was offered again");
      await run(`ac.store.getState().navigate("a", ${jsLiteral(`${base}/other`)}, { userInitiated: true }); return true;`);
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
        await until("the prompt opens", `return prompts().then((p) => ac.pageState.getState().popover.a === "popups" && p.popups?.length ? true : null);`, 8000);
      };
      const tabs = () => run(`return Object.keys(ac.store.getState().tabs).length;`);
      await blockPopup("/popped");
      const shown = await until("the native prompt", `return native().then((d) => d && d.tabs.a && d.tabs.a.popups && !d.tabs.a.popups.hidden && d.tabs.a.popups.controls["Only Once"] ? d.tabs.a.popups : null);`, 6000);
      await crossPrompt("w1", "popups", shown);
      if (await run(`return rnDrawn("BlockedPopupsPrompt");`)) throw new Error("RN still draws the pop-ups prompt");
      const [fx, fy, fw] = shown.frame;
      const [cx, cy, cw] = shown.card;
      if (Math.abs(cw - 360) > 0.5 || Math.abs(fx + fw - 8 - (cx + cw)) > 0.5 || Math.abs(fy + 8 - cy) > 0.5)
        throw new Error(`card ${JSON.stringify(shown.card)} in pane ${JSON.stringify(shown.frame)}`);
      for (const title of ["Always Deny", "Always Allow", "127.0.0.1:" + new URL(base).port + "/popped"]) if (!shown.controls[title]) throw new Error(`no ${title}: ${Object.keys(shown.controls)}`);
      const before = await tabs();
      await sleep(800);
      await run(`return click(${jsLiteral(number)}, ${jsLiteral(centre(shown.controls["Only Once"]))}).then(() => true);`);
      await until("the prompt closes", `return native().then((d) => !d || !d.tabs.a || !d.tabs.a.popups || null);`, 3000);
      await promptGone("w1", "popups");
      await until("the store clears", `return prompts().then((p) => !ac.pageState.getState().popover.a && !p.popups?.length || null);`, 3000);
      await until("the pop-up opens as a tab", async () => ((await tabs()) > before ? true : null), 6000);
      await run(`ac.store.getState().activate("a"); return true;`);
      await until("page A is shown again", `return native().then((d) => d && d.tabs.a ? true : null);`, 4000).catch(() => {});
      await blockPopup("/popped-again");
      const second = await until("a second native prompt", `return native().then((d) => d && d.tabs.a && d.tabs.a.popups && !d.tabs.a.popups.hidden ? d.tabs.a.popups : null);`, 6000);
      await crossPrompt("w1", "popups", second);
      await sleep(400);
      await run(`return click(${jsLiteral(number)}, ${jsLiteral([second.frame[0] + 40, second.frame[1] + second.frame[3] - 40])}).then(() => true);`);
      await until("a click outside dismisses it", `return native().then((d) => !d || !d.tabs.a || !d.tabs.a.popups || null);`, 3000);
      await promptGone("w1", "popups");
      await until("the popover state clears", `return !ac.pageState.getState().popover.a || null;`, 3000);
      if (!(await run(`return prompts().then((p) => p.popups?.length);`))) throw new Error("dismissing dropped the blocked list");
      return { card: shown.card };
    });

    await rep.check(`${tag}-permission`, async () => {
      const other = `${base.replace("127.0.0.1", "localhost")}/other`;
      await run(`ac.store.getState().navigate("a", ${jsLiteral(other)}, { userInitiated: true }); return true;`);
      await until("the localhost page", `return ac.store.getState().tabs.a?.url === ${jsLiteral(other)} && !ac.store.getState().live.a?.isLoading || null;`, 10000);
      const inPage = async (expression) => {
        const target = await until("its DevTools target", async () => (await app.pageTarget(other)) ?? null, 5000);
        const cdp = await devtools(target);
        try {
          return (await cdp.send("Runtime.evaluate", { expression, userGesture: true, returnByValue: true })).result?.value;
        } finally {
          cdp.close();
        }
      };
      const current = `return prompts().then((p) => p.permission ?? null);`;
      await inPage("Notification.requestPermission(); true");
      await until("the request reaches Swift", current, 8000);
      await inPage("navigator.geolocation.getCurrentPosition(() => {}, () => {}); true");
      const shownFor = (request) =>
        until(`the native prompt for ${request.permissions}`, `return native().then((d) => { const p = d && d.tabs.a && d.tabs.a.permission; return p && !p.hidden && p.controls["Don't Allow"] && p.key === ${jsLiteral(request.id)} ? p : null; });`, 6000).catch(async (e) => {
          throw new Error(`${e.message}; native shows ${await run("return native().then((d) => d.tabs.a && d.tabs.a.permission && d.tabs.a.permission.key);")}`);
        });
      const first = await run(current);
      const shown = await shownFor(first);
      await crossPrompt("w1", "permission", shown);
      if (await run(`return rnDrawn("PermissionPrompt");`)) throw new Error("RN still draws the permission prompt");
      const [fx, fy, fw] = shown.frame;
      const [cx, cy, cw] = shown.card;
      if (Math.abs(cw - 300) > 0.5 || Math.abs(fy + 8 - cy) > 0.5 || cx < fx + 8 - 0.5 || cx + cw > fx + fw - 8 + 0.5)
        throw new Error(`card ${JSON.stringify(shown.card)} in pane ${JSON.stringify(shown.frame)}`);
      await sleep(800);
      await run(`return click(${jsLiteral(number)}, ${jsLiteral(centre(shown.controls["Don't Allow"]))}).then(() => true);`);
      if (first.permissions.includes("notifications")) await until("the page sees the denial", async () => ((await inPage("Notification.permission")) === "denied" ? true : null), 5000);
      const second = await until("the native queue advances", `return prompts().then(({ permission: p }) => p && p.id !== ${jsLiteral(first.id)} ? p : null);`, 6000).catch(() => null);
      if (second) {
        const next = await shownFor(second);
        await crossPrompt("w1", "permission", next);
        await sleep(800);
        await run(`ac.store.getState().navigate("a", ${jsLiteral(`${base}/other`)}, { userInitiated: true }); return true;`);
        await until("navigation drops the receipt", `return prompts().then((p) => !p.permission || null);`, 8000);
        await until("and natively", `return native().then((d) => !d || !d.tabs.a || !d.tabs.a.permission || null);`, 4000);
        await promptGone("w1", "permission");
        return { card: shown.card, first: first.permissions, queued: second.permissions, next: next.card };
      }
      await until("the native prompt closes", `return native().then((d) => !d || !d.tabs.a || !d.tabs.a.permission || null);`, 4000);
      await promptGone("w1", "permission");
      return { card: shown.card, first: first.permissions, queued: null };
    });

    await rep.check(`${tag}-device-chooser`, async () => {
      const browserId = await run(`return Number(Object.entries(ac.pageState.getState().browsers).find(([, t]) => t === "a")?.[0]);`);
      const UI = `globalThis.expo.modules.SolaraChromeUI`;
      const chooserId = `return prompts().then((p) => p.deviceChooser?.id ?? null);`;
      if (!(await run(`return ${UI}.devShowBluetoothChooser(${jsLiteral(browserId)}, false);`))) throw new Error("the DEBUG chooser hook is missing");
      const id = await until("the chooser reaches Swift", chooserId, 6000);
      const shown = await until("the native chooser", `return native().then((d) => d && d.tabs.a && d.tabs.a.deviceChooser && !d.tabs.a.deviceChooser.hidden && d.tabs.a.deviceChooser.controls.Cancel && d.tabs.a.deviceChooser.id === ${jsLiteral(id)} ? d.tabs.a.deviceChooser : null);`, 6000);
      await crossPrompt("w1", "deviceChooser", shown);
      if (await run(`return rnDrawn("DeviceChooser");`)) throw new Error("RN still draws the device chooser");
      const [fx, fy] = shown.frame;
      const [, cy, cw] = shown.card;
      if (Math.abs(cw - 340) > 0.5 || Math.abs(fy + 8 - cy) > 0.5) throw new Error(`card ${JSON.stringify(shown.card)} in pane ${JSON.stringify(shown.frame)} (x ${fx})`);
      await sleep(800);
      await run(`return click(${jsLiteral(number)}, ${jsLiteral(centre(shown.controls.Cancel))}).then(() => true);`);
      await until("the engine closes it", `return prompts().then((p) => !p.deviceChooser || null);`, 4000);
      await until("the native chooser goes", `return native().then((d) => !d || !d.tabs.a || !d.tabs.a.deviceChooser || null);`, 3000);
      await promptGone("w1", "deviceChooser");
      await run(`return ${UI}.devShowBluetoothChooser(${jsLiteral(browserId)}, true);`);
      const lockedId = await until("the unauthorized chooser in Swift", `return prompts().then(({ deviceChooser: c }) => c && c.unauthorized ? c.id : null);`, 6000);
      const locked = await until("the unauthorized chooser", `return native().then((d) => d && d.tabs.a && d.tabs.a.deviceChooser && d.tabs.a.deviceChooser.id === ${jsLiteral(lockedId)} && d.tabs.a.deviceChooser.controls.Cancel ? d.tabs.a.deviceChooser : null);`, 6000);
      await crossPrompt("w1", "deviceChooser", locked);
      await sleep(800);
      await run(`return click(${jsLiteral(number)}, ${jsLiteral(centre(locked.controls.Cancel))}).then(() => true);`);
      await until("it closes too", `return native().then((d) => !d || !d.tabs.a || !d.tabs.a.deviceChooser || null);`, 3000);
      await promptGone("w1", "deviceChooser");
      return { card: shown.card };
    });

    await rep.check(`${tag}-prompts-move-with-their-tab`, async () => {
      if (!inline) {
        await run(`ac.store.getState().navigate("a", ${jsLiteral(`${base}/login`)}, { userInitiated: true }); return true;`);
        await submit("solara-hopper-marker", "solara-hopper-marker-pass");
        await until("a password prompt", `return ac.pageState.getState().pages.a?.passwordPrompt || null;`, 10000);
        const sourcePrompt = await until("drawn in w1", `return promptIn("w1", "password");`, 6000);
        const sourceSnapshot = await crossPrompt("w1", "password", sourcePrompt);
        if ([sourcePrompt, sourceSnapshot].some((record) => JSON.stringify(record).includes("solara-hopper-marker")))
          throw new Error("password diagnostics include a credential marker");
      }
      await run(`ac.store.getState().newTab("w1"); return true;`);
      const to = await run(`return ac.store.getState().moveTabsToWindow(["a"], null) ?? null;`);
      if (!to) throw new Error("no new window");
      if (!inline) {
        await until("the password prompt leaves w1", `return promptIn("w1", "password").then((p) => !p || null);`, 5000);
        await promptGone("w1", "password");
        const movedPassword = await until("the password card in the destination", `return promptIn(${jsLiteral(to)}, "password");`, 5000)
          .catch(() => { throw new Error("the password card did not render in the destination"); });
        await crossPrompt(to, "password", movedPassword);
        await untilSnapshot("password prompt tab ownership", (_, state) => state.tabs.some((tab) => tab.id === "a" && tab.windowId === to), to);
      }
      const other = `${base}/other?permission-handoff`;
      await run(`ac.store.getState().navigate("a", ${jsLiteral(other)}, { userInitiated: true }); return true;`);
      if (!inline) {
        await until("navigation drops the password prompt", `return promptIn(${jsLiteral(to)}, "password").then((p) => !p || null);`, 8000);
        await promptGone(to, "password");
      }
      await until("the handoff page", `return ac.store.getState().tabs.a?.url === ${jsLiteral(other)} && !ac.store.getState().live.a?.isLoading || null;`, 10000);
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
      const movedPermission = await until("a permission prompt in the new window", `return promptIn(${jsLiteral(to)}, "permission");`, 8000);
      await crossPrompt(to, "permission", movedPermission);
      const request = await run(`return prompts().then((p) => p.permission);`);
      if (!request) throw new Error("the source permission disappeared before the move");
      await run(`ac.store.getState().moveTabsToWindow(["a"], "w1"); return true;`);
      await untilSnapshot("permission prompt tab ownership", (_, state) => state.tabs.some((tab) => tab.id === "a" && tab.windowId === "w1"));
      const browserId = inline ? await until("the inline browser attaches to w1", `
        const browserId = JSON.parse(expo.modules.SolaraStoreAdapter.pageFacts("a") ?? "null")?.ready?.browserId;
        return browserId ? C.devWindowNumber(browserId).then((window) => window === ${jsLiteral(number)} ? browserId : null) : null;
      `, 8000) : request.browserId;
      const replaced = browserId !== request.browserId;
      if (replaced) {
        await until("the replaced browser's permission retires", `return prompts().then((p) => !p.permission || null);`, 5000);
        await until("the replacement page finishes loading", `return ac.store.getState().live.a?.isLoading === false || null;`, 10000);
        await askLocation();
      }
      const returnedPermission = await until(replaced ? "the replacement browser prompts in w1" : "the permission prompt follows it back to w1",
        `return promptIn("w1", "permission");`, 5000);
      await crossPrompt("w1", "permission", returnedPermission);
      const left = await run(`return native(${jsLiteral(to)}).then((d) => !!(d && d.tabs && d.tabs.a));`);
      if (left) throw new Error("the old window still draws tab a's prompts");
      const returned = await run(`return prompts().then((p) => p.permission);`);
      if (returned?.origin !== request.origin || returned?.browserId !== browserId || (replaced && returned.id === request.id) ||
          JSON.stringify(returned?.permissions) !== JSON.stringify(request.permissions))
        throw new Error(`the destination has the wrong permission: ${JSON.stringify({ request, returned, browserId })}`);
      if (await run(`return !!ac.store.getState().windows[${jsLiteral(to)}];`)) await promptGone(to, "permission");
      if (inline) {
        if (request.id !== returned.id && await run(`return M.devPromptAnswer("a", "permission", ${jsLiteral(request.id)}, "deny", "");`))
          throw new Error("the destination accepted the retired permission receipt");
        const shown = await until("the destination shows the current receipt", `return promptIn("w1", "permission").then((p) => p?.key === ${jsLiteral(returned.id)} ? p : null);`, 5000);
        await sleep(800);
        await run(`return click(${jsLiteral(number)}, ${jsLiteral(centre(shown.controls["Don't Allow"]))});`);
        await until("the answer consumes the destination receipt", `return prompts().then((p) => !p.permission || null);`, 5000);
        await promptGone("w1", "permission");
        if (await run(`return M.devPromptAnswer("a", "permission", ${jsLiteral(returned.id)}, "allow", "");`))
          throw new Error("the answered permission receipt was accepted again");
        return { to, browserId, replaced, answered: true };
      }
      await run(`ac.store.getState().navigate("a", ${jsLiteral(`${base}/other`)}, { userInitiated: true }); return true;`);
      await until("navigation drops it", `return promptIn("w1", "permission").then((p) => !p || null);`, 8000);
      await promptGone("w1", "permission");
      return { to };
    });

    await rep.check(`${tag}-prompt-host-lifetimes`, async () => {
      const probe = (tabId) => `M.devPromptState(${jsLiteral(tabId)}).then((s) => JSON.parse(s).popups?.[0] ?? null)`;
      const covered = [];
      for (const [index, mode] of ["private", "little", "peek"].entries()) {
        const url = `${base}/other?host=${mode}`;
        const opened = mode === "peek"
          ? { windowId: "w1", tabId: await run(`return ac.store.getState().openPeek("a", ${jsLiteral(url)});`) }
          : await run(`const s = ac.store.getState(); const windowId = s.createWindow(${jsLiteral({ url, incognito: mode === "private", small: mode === "little" })});
            const w = ac.store.getState().windows[windowId]; return w && { windowId, tabId: w.activeTabIds[w.profileId] };`);
        if (!opened?.tabId) throw new Error(`no ${mode} page`);
        const { windowId, tabId } = opened;
        const tab = jsLiteral(tabId);
        const win = jsLiteral(windowId);
        const id = String(index + 1);
        const plant = `return M.devPromptFixture(${tab}, "onPopupBlocked", ${jsLiteral({ id, origin: base, url: `${base}/popped` })});`;
        const staleAnswer = `return M.devPromptAnswer(${tab}, "popups", ${jsLiteral(id)}, "dismiss", "");`;
        try {
          await until(`${mode} page loads`, `const s = ac.store.getState(); const t = s.tabs[${tab}];
            return t?.url === ${jsLiteral(url)} && t.title === "Other" && !s.live[${tab}]?.isLoading || null;`, 15000);
          await until(`${mode} receipt arrives`, plant, 5000);
          await untilSnapshot(`${mode} prompt is on its own page`, (window) =>
            window?.paneOverlays?.tabs?.[tabId]?.popups?.hidden === false, windowId, 8000);
          await run(`return ac.webviews.get(${tab}).reload().then(() => true);`);
          await until(`${mode} same-URL reload retires the receipt`, `return ${probe(tabId)}.then((p) => !p || null);`, 8000);
          if (await run(staleAnswer)) throw new Error(`${mode} accepted a pre-reload receipt`);
          await until(`${mode} receipt arrives again`, plant, 5000);
        } finally {
          await run(mode === "peek" ? 'ac.store.getState().closePeek("w1"); return true;'
            : `ac.store.getState().closeWindow(${win}); return true;`);
        }
        await until(`${mode} close retires the receipt`, `return ${probe(tabId)}.then((p) => !p || null);`, 5000);
        if (await run(staleAnswer)) throw new Error(`${mode} accepted a closed page's receipt`);
        covered.push(mode);
      }
      return { covered };
    });

    if (!inline) await rep.check(`${tag}-named-offer-retirement`, async () => {
      const other = await run('const s = ac.store.getState(); const id = s.newTab("w1", { background: true }); s.activate("a"); return id;');
      if (!other) throw new Error("a second tab is needed to keep the test window alive");
      const registration = (engine, differentFrom = 0) => until("page A's registered handle", `return expo.modules.SolaraTabPool.livePages().then(p => {
        const entry = p.find(e => e.tabId === "a" && e.engine === ${jsLiteral(engine)});
        return ac.webviews.get("a") && entry && entry.registrationGeneration !== ${jsLiteral(differentFrom)} ? entry.registrationGeneration : null;
      });`);
      const firstRegistration = await registration("chromium");
      const showOffer = async (id) => {
        const offer = { id, receipt: `a0.${id}`, presentation: String(id), kind: "saveCard", origin: base, title: "Save card?", message: "To pay faster next time", accept: "Save", decline: "No thanks", footer: "", lines: ["Fixture card"] };
        if (!await run(`return pageEvent("onAutofillPrompt", ${jsLiteral(offer)});`))
          throw new Error("the registered page rejected its offer");
        await until("the named offer reaches the compatibility adapter", `return ac.pageState.getState().pages.a?.autofillPrompt?.id === ${jsLiteral(id)} || null;`);
        await untilSnapshot("the named offer renders a card with an answer control", window =>
          window?.paneOverlays?.tabs?.a?.autofill?.controls?.accept, "w1");
      };
      await showOffer(43);
      await run('return expo.modules.SolaraSettings.devEngineCommands("confirm");');
      const toggleEngine = () => run('return expo.modules.SolaraApp.devWorkspaceMenuCommand("w1", "togglePageEngine", null);');
      await toggleEngine();
      const webKitRegistration = await registration("webkit", firstRegistration);
      await toggleEngine();
      const replacement = await registration("chromium", webKitRegistration);
      if (replacement === firstRegistration) throw new Error("the original registration returned");
      await showOffer(44);
      await run('return ac.store.getState().closeTab("a");');
      await until("retirement of the replacement delivery registration", `return expo.modules.SolaraTabPool.livePages().then(p =>
        p.every(e => e.tabId !== "a" && e.registrationGeneration !== ${jsLiteral(replacement)}) || null);`);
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
