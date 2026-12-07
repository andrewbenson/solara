import assert from "node:assert/strict";
import { jsLiteral } from "../../../scripts/lib/evalArgs.mjs";
import { mkdtempSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launchWithReactNative as launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const appArg = process.argv[2];
if (!appArg || resolve(appArg).startsWith("/Applications/")) {
  console.error(`usage: node window-close-and-mute-test.mjs <Debug Solara.app under apps/browser/build-*>

In a hidden instance: ⌘W through every regular tab of a window with a pinned tile leaves the window on a New Tab page
and keeps the tile; in a window with no pins, ⌘W on the New Tab page the last tab left closes it; New Window opens on
the profile of the window it's chosen in; and a real page notification from a site is delivered with sound until the
site is muted, then without (the memory notification adapter's delivered row).`);
  process.exit(2);
}
const scratch = mkdtempSync(join(tmpdir(), "ac-window-close-mute-"));
const rep = reporter(join(scratch, "window-close-and-mute-test.log"), { name: "window-close-and-mute-test" });

const server = createServer((req, res) => {
  const path = req.url.split("?")[0].slice(1) || "page";
  res.writeHead(200, { "content-type": "text/html" });
  const text = path.replace(/[&<>"']/g, (c) => `&#${c.charCodeAt(0)};`);
  res.end(`<!doctype html><title>${text}</title><p>${text}</p>`);
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const origin = `http://127.0.0.1:${server.address().port}`;
const url = (n) => `${origin}/${n}`;

const fixture = session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [
    { id: "p", url: url("pinned"), title: "pinned", pinned: true, unloaded: true },
    { id: "a", url: url("one"), title: "one" },
    { id: "b", url: url("two"), title: "two" },
  ],
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
});

const HELPERS = `
const S = () => ac.store.getState();
const regular = (w) => S().windows[w] ? S().windows[w].tabIds.filter((id) => S().tabs[id]?.profileId === S().windows[w].profileId && !S().tabs[id].pinned && !Object.values(S().groups).some((g) => g.pinned && g.tabIds.includes(id))) : null;
const activeOf = (w) => S().windows[w].activeTabIds[S().windows[w].profileId];
const closeActive = (w) => ac.runCommand({ command: "closeTab", arg: null, windowId: w });
const lifecycle = (action = "inventory") => expo.modules.SolaraApp.devWindowLifecycle(action, false);
`;
let app = null;
const run = (body, timeout = 20000) => app.eval(`${HELPERS}\n${body}`, { timeout });
const until = async (what, body, ms = 10000) => {
  const end = performance.now() + ms;
  let last;
  while (performance.now() < end) {
    last = await run(body, Math.ceil(end - performance.now())).catch((e) => ({ error: String(e.message ?? e) }));
    if (performance.now() <= end && last && !last.error) return last;
    await sleep(150);
  }
  throw new Error(`${what}: never true (last ${JSON.stringify(last)})`);
};
const json = JSON.stringify;

try {
  app = await launch(resolve(appArg), {
    data: join(scratch, "data"), fresh: true, session: fixture, onboarded: true, probe: true,
    ready: "return !!ac.store.getState().windows.w1",
  });
  await until("page one", `return S().tabs.a?.title === "one" || null;`, 15000);

  await rep.check("⌘W through every regular tab keeps a window that has a pinned tile, on a New Tab page", async () => {
    const steps = [];
    for (let i = 0; i < 4; i++) {
      const state = await run(`return { open: !!S().windows.w1, urls: regular("w1")?.map((id) => S().tabs[id].url) ?? null, active: S().windows.w1 && activeOf("w1") };`);
      if (!state.open) break;
      if (json(state.urls) === json([""]) && steps.length) break;
      if (state.active === "p") await run(`S().activate(regular("w1").at(-1)); return true;`);
      await run(`closeActive("w1"); return true;`);
      await sleep(500);
      steps.push(await run(`return { open: !!S().windows.w1, urls: regular("w1")?.map((id) => S().tabs[id].url) ?? null };`));
    }
    const empty = await until("New Tab page with the pinned tile kept",
      `const ids = regular("w1"); return ids?.length === 1 && S().tabs[ids[0]].url === "" && ids[0];`);
    await run(`S().activate(${jsLiteral(empty)}); return true;`);
    await run(`closeActive("w1"); return true;`);
    await sleep(800);
    const end = await run(`return { open: !!S().windows.w1, urls: regular("w1")?.map((id) => S().tabs[id].url) ?? null, pinned: S().tabs.p?.windowId };`);
    if (!end.open) throw new Error(`the window closed: ${json({ steps, end })}`);
    if (json(end.urls) !== json([""])) throw new Error(`expected one New Tab page, got ${json({ steps, end })}`);
    if (end.pinned !== "w1") throw new Error(`the pinned tile left: ${json(end)}`);
    const native = await app.snapshot({ windowId: "w1" }).catch((e) => ({ error: e.message }));
    return { steps, end, nativeSnapshot: native.error ? native.error : native.consistent };
  });

  await rep.check("with no pins, ⌘W on the New Tab page left by the last tab closes the window", async () => {
    const w = await run(`const s = S(); const work = s.createProfile({ name: "Work" }); return s.createWindow({ profileId: work, url: ${jsLiteral(url("work"))} });`);
    await until("work page", `return S().tabs[regular(${jsLiteral(w)})[0]]?.title === "work" || null;`, 15000);
    await run(`S().setFocusedWindow(${jsLiteral(w)}); closeActive(${jsLiteral(w)}); return true;`);
    await until("New Tab page", `const r = regular(${jsLiteral(w)}); return r && r.length === 1 && S().tabs[r[0]].url === "" ? true : null;`);
    await run(`closeActive(${jsLiteral(w)}); return true;`);
    await until("window closed", `return S().windows[${jsLiteral(w)}] ? null : true;`);
    return { window: w, firstWindowStillOpen: await run(`return !!S().windows.w1;`) };
  });

  await rep.check("closing the last private tab with its sidebar button releases the window within 20 s", async () => {
    await run(`ac.runCommand({ command: "newIncognitoWindow", arg: null, windowId: "w1" }); return true;`);
    const { id, tab } = await until("new private window", `
      const w = Object.values(S().windows).find((window) => window.incognito && window.tabIds.length === 1);
      return w && { id: w.id, tab: w.tabIds[0] };`);
    const row = await until("private tab row", `return ac.sidebarRows.measureRow(${jsLiteral(id)}, ${jsLiteral(tab)});`);
    const { number } = await until("visible private AppKit window", `
      return lifecycle().then((state) => state.windows.find((w) => w.id === ${jsLiteral(id)} && w.number > 0 && w.visible));`);
    const x = Math.round(row.x + row.width - 17);
    const y = Math.round(row.y + row.height / 2);
    assert.equal(await run(`return ac.shell.devSetPointer(${jsLiteral(id)}, { x: ${x}, y: ${y} });`), true);
    try {
      await until("private tab close button", `return expo.modules.SolaraCEF.devWindow(${number}, "hit:${x},${y}").then((hit) => hit.includes("SidebarIconButton"));`);
      const watched = await run(`return lifecycle(${jsLiteral(`watchClose:${id}`)});`);
      assert.deepEqual(watched.closeObservation, { number, closed: false, visible: true, allocated: true });
      const input = await run(`return ac.shell.devClick(${jsLiteral(id)}, { x: ${x}, y: ${y}, asKey: true, queued: true });`);
      assert.ok(!input.error, JSON.stringify(input));
      await until("private AppKit window closed", `return lifecycle("closeObservation").then(({ closeObservation: w }) => w?.number === ${number} && w.closed && !w.visible && w);`);
      await until("private AppKit window released", `
        return lifecycle("closeObservation").then(({ closeObservation: window }) => {
          if (window?.number === ${number} && !window.allocated) return window;
          return expo.modules.SolaraApp.devPostModifiers("w1").then(() => null);
        });
      `, 20000);
      assert.equal(await run(`return S().windows[${jsLiteral(id)}] == null;`), true, "private workspace is gone");
      assert.equal(await run(`return !!S().windows.w1;`), true, "the normal window survives");
    } finally {
      await run(`return ac.shell.devSetPointer(${jsLiteral(id)}, null);`);
    }
  });

  await rep.check("New Window opens on the profile of the window it's chosen in", async () => {
    const work = await run(`return S().profileOrder.find((id) => S().profiles[id].name === "Work");`);
    const w = await run(`return S().createWindow({ profileId: ${jsLiteral(work)} });`);
    await run(`S().setFocusedWindow(${jsLiteral(w)}); return true;`);
    const before = await run(`return Object.keys(S().windows);`);
    await run(`ac.runCommand({ command: "newWindow", arg: null, windowId: ${jsLiteral(w)} }); return true;`);
    const made = await until("new window", `const ids = Object.keys(S().windows).filter((id) => !${jsLiteral(before)}.includes(id)); return ids.length ? ids[0] : null;`);
    const profile = await run(`return S().windows[${jsLiteral(made)}].profileId;`);
    if (profile !== work) throw new Error(`new window is on ${profile}, not ${work}`);
    await run(`S().closeWindow(${jsLiteral(made)}); S().closeWindow(${jsLiteral(w)}); return true;`);
    return { work, made };
  });

  await rep.check("a muted site's notification is delivered without sound, an unmuted one with sound", async () => {
    const mode = (await run(`return globalThis.expo.modules.SolaraCEF.notificationDebugSnapshot();`))?.hub?.mode;
    await run(`return globalThis.expo.modules.SolaraCEF.setSiteSetting("", ${jsLiteral(origin)}, "notifications", "allow").then(() => true);`);
    const post = async (title) => {
      const id = await run(`return S().newTab("w1", { url: ${jsLiteral(url(title))} });`);
      await until(`${title} page`, `return S().tabs[${jsLiteral(id)}]?.title === ${jsLiteral(title)} || null;`, 15000);
      return id;
    };
    const deliver = async (title) => {
      const target = await app.page((t) => t.url === url(title), { timeout: 15000 });
      await target.eval(`new Notification(${jsLiteral(title)}, { body: ${jsLiteral(title)} }); true`);
      return until(`delivered ${title}`, `return globalThis.expo.modules.SolaraCEF.notificationDebugSnapshot().then((v) => v.hub?.delivered?.find((r) => r.title === ${jsLiteral(title)}) ?? null);`, 15000);
    };
    await post("loud");
    const loudRow = await deliver("loud");
    const quiet = await post("quiet");
    await run(`S().setSiteMuted(${jsLiteral(quiet)}, true); return true;`);
    await until("muted", `return S().tabs[${jsLiteral(quiet)}].muted === true || null;`);
    const quietRow = await deliver("quiet");
    if (loudRow.sound !== true) throw new Error(`unmuted site delivered without sound: ${json(loudRow)}`);
    if (quietRow.sound !== false) throw new Error(`muted site delivered with sound: ${json(quietRow)}`);
    return { mode, loud: loudRow.sound, quiet: quietRow.sound, profile: quietRow.profile };
  });
} finally {
  if (app) await app.quit().catch(() => app.kill());
  server.close();
}
process.exit(rep.summary() ? 0 : 1);
