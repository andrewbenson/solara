import assert from "node:assert/strict";
import { windowFixture } from "../../../scripts/lib/window-fixture.mjs";
import { jsLiteral } from "../../../scripts/lib/evalArgs.mjs";
import { mkdtempSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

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

let app;
const state = () => app.probe("workspace.commands", { action: "state" });
const probe = (action, args = {}) => app.probe("window.closeDriver", { action, ...args });
const regular = async (windowId) => {
  const { windows, tabs, groups } = await state();
  const w = windows[windowId];
  const ids = w?.tabIds.filter((id) => tabs[id].profileId === w.profileId && !tabs[id].pinned &&
    !Object.values(groups).some((g) => g.pinned && g.tabIds.includes(id)));
  return { ids, open: !!w, urls: ids?.map((id) => tabs[id].url) ?? null, active: w?.activeTabIds[w.profileId], pinned: tabs.p?.windowId };
};
const blank = async (id) => {
  const view = await regular(id);
  return view.urls?.length === 1 && view.urls[0] === "" && view.ids[0];
};
const closeActive = (windowId) => probe("closeTab", { windowId });
const until = async (what, body, ms = 10000) => {
  const end = performance.now() + ms;
  let last;
  while (performance.now() < end) {
    last = await body().catch((e) => ({ error: String(e.message ?? e) }));
    if (performance.now() <= end && last && !last.error) return last;
    await sleep(150);
  }
  throw new Error(`${what}: never true (last ${JSON.stringify(last)})`);
};
const json = JSON.stringify;

try {
  app = await launch(resolve(appArg), {
    data: join(scratch, "data"), fresh: true, session: fixture, onboarded: true, probe: true,
  });
  await app.waitForSnapshot({ windowId: "w1" }, (s) => s.tabs.some((t) => t.id === "a" && t.title === "one"));
  const first = windowFixture(app, "w1");

  await rep.check("⌘W through every regular tab keeps a window that has a pinned tile, on a New Tab page", async () => {
    const steps = [];
    for (let i = 0; i < 4; i++) {
      const view = await regular("w1");
      if (!view.open || (json(view.urls) === json([""]) && steps.length)) break;
      if (view.active === "p") await first.activate(view.ids.at(-1));
      await closeActive("w1");
      await sleep(500);
      steps.push(await regular("w1"));
    }
    const empty = await until("New Tab page with the pinned tile kept", () => blank("w1"));
    await first.activate(empty);
    await closeActive("w1");
    await sleep(800);
    const end = await regular("w1");
    if (!end.open) throw new Error(`the window closed: ${json({ steps, end })}`);
    if (json(end.urls) !== json([""])) throw new Error(`expected one New Tab page, got ${json({ steps, end })}`);
    if (end.pinned !== "w1") throw new Error(`the pinned tile left: ${json(end)}`);
    const native = await app.snapshot({ windowId: "w1" }).catch((e) => ({ error: e.message }));
    return { steps, end, nativeSnapshot: native.error ? native.error : native.consistent };
  });

  await rep.check("with no pins, ⌘W on the New Tab page left by the last tab closes the window", async () => {
    const { id: w } = await probe("workWindow", { origin });
    await until("work page", async () => (await state()).tabs[(await regular(w)).ids[0]]?.title === "work", 15000);
    await probe("focus", { windowId: w });
    await closeActive(w);
    await until("New Tab page", () => blank(w));
    await closeActive(w);
    await until("window closed", async () => !(await state()).windows[w]);
    return { window: w, firstWindowStillOpen: !!(await state()).windows.w1 };
  });

  await rep.check("closing the last private tab with its sidebar button releases the window within 20 s", async () => {
    await probe("newIncognitoWindow", { windowId: "w1" });
    const { id, tabIds: [tab] } = await until("new private window", async () =>
      Object.values((await state()).windows).find((w) => w.incognito && w.tabIds.length === 1));
    const row = await until("private tab row", async () => (await app.probe("window.closeDriver", { action: "privateCloseRow", windowId: id, tabId: tab })).frame);
    const { number } = await until("visible private AppKit window", async () =>
      (await probe("inventory")).windows.find((w) => w.id === id && w.number > 0 && w.visible));
    const x = Math.round(row.x + row.width - 17);
    const y = Math.round(row.y + row.height / 2);
    await app.probe("sidebar.driver", { windowId: id, action: "pointer", x, y });
    await until("private tab close button", async () =>
      (await probe("event", { number, event: `hit:${x},${y}` })).value.includes("SidebarIconButton"));
    const watched = await probe(`watchClose:${id}`);
    assert.deepEqual(watched.closeObservation, { number, closed: false, visible: true, allocated: true });
    const input = await app.probe("input.click", { windowId: id, x, y, asKey: true });
    assert.ok(!input.error, JSON.stringify(input));
    await until("private AppKit window closed", async () => {
      const { closeObservation: w } = await probe("closeObservation");
      return w?.number === number && w.closed && !w.visible;
    });
    await until("private AppKit window released", async () => {
      const { closeObservation: w } = await probe("closeObservation");
      if (w?.number === number && !w.allocated) return w;
      await probe("postModifiers", { windowId: "w1" });
    }, 20000);
    assert.ok(!(await state()).windows[id], "private workspace is gone");
    assert.ok((await state()).windows.w1, "the normal window survives");
  });

  await rep.check("New Window opens on the profile of the window it's chosen in", async () => {
    const s = await state();
    const work = s.profileOrder.find((id) => s.profiles[id].name === "Work");
    const { id: w } = await probe("profileWindow", { profileId: work });
    await probe("focus", { windowId: w });
    const before = Object.keys((await state()).windows);
    await probe("newWindow", { windowId: w });
    const made = await until("new window", async () => Object.keys((await state()).windows).find((id) => !before.includes(id)));
    const profile = (await state()).windows[made].profileId;
    if (profile !== work) throw new Error(`new window is on ${profile}, expected ${work}`);
    for (const windowId of [made, w]) await windowFixture(app, windowId).command("closeWindow");
    return { work, made };
  });

  await rep.check("a muted site's notification is delivered without sound, an unmuted one with sound", async () => {
    const notifications = () => app.probe("window.notifications");
    const { mode } = await notifications();
    await probe("allowNotifications", { origin });
    const post = async (title) => {
      const id = await first.open({ url: url(title) });
      await until(`${title} page`, async () => (await state()).tabs[id]?.title === title, 15000);
      return id;
    };
    const deliver = async (title) => {
      const target = await app.page((t) => t.url === url(title), { timeout: 15000 });
      await target.eval(`new Notification(${jsLiteral(title)}, { body: ${jsLiteral(title)} }); true`);
      return until(`delivered ${title}`, async () => (await notifications()).delivered.find((r) => r.title === title), 15000);
    };
    await post("loud");
    const loudRow = await deliver("loud");
    const quiet = await post("quiet");
    await probe("mute", { tabId: quiet });
    await until("muted", async () => (await state()).tabs[quiet].muted === true);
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
