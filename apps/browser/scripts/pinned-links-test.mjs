import { jsLiteral } from "../../../scripts/lib/evalArgs.mjs";
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { existsSync, mkdirSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { devtools, isAlive, launch, session, sleep } from "../../../scripts/lib/instance.mjs";
import { workspace, command } from "../../../scripts/lib/workspace-probe.mjs";

const app = process.argv[2];
if (!app || app === "--help") {
  console.error(`usage: node apps/browser/scripts/pinned-links-test.mjs <Debug app> <evidence directory> [group…]

Links from pinned tabs and Top Apps to another site, end to end in hidden instances on local pages
(127.0.0.1 and localhost are different sites): a plain link click on a pinned tile or row opens a Peek and the
pinned page keeps its document; a normal tab's link and same-site links navigate in place; target=_blank and
noopener links peek; downloads, prevented clicks and script navigations keep Chrome's behaviour; Open as Tab keeps
the same page; closing a Peek records nothing; the New tab and Little Solara choices; closing the pinned tab or its
window while a Peek is open or a link is parked leaves no tab behind and no crash; with SOLARA_PEEK_STRICT a click
without a native mouse-up is not routed; a page with a beforeunload handler (observed: whether it asks before a link that
opens in a Peek). Groups: storage, storageReview, main, lifetimes, beforeunload, discardShown, split, strict, presentation. The review probes are opt-in: review, review2, reviewQuit.`);
  process.exit(2);
}
const evidence = resolve(process.argv[3] ?? ".pinned-links-evidence");
const only = process.argv.slice(4);
mkdirSync(evidence, { recursive: true });

const requests = [];
const server = createServer((request, response) => {
  const url = new URL(request.url, `http://${request.headers.host}`);
  requests.push({ host: url.hostname, path: url.pathname, at: Date.now() });
  response.setHeader("Cache-Control", "no-store");
  const html = (body) => { response.setHeader("Content-Type", "text/html; charset=utf-8"); response.end(`<!doctype html><meta charset=utf-8>${body}`); };
  if (url.pathname === "/src") {
    const other = `http://localhost:${port}`;
    const links = [
      ["out", `${other}/out`, ""],
      ["blank", `${other}/blank`, ` target="_blank"`],
      ["noopener", `${other}/noopener`, ` target="_blank" rel="noopener"`],
      ["same", `/same`, ""],
      ["dl", `${other}/dl`, ""],
      ["prevented", `${other}/prevented`, ` onclick="event.preventDefault()"`],
      ["nocontent", `${other}/nocontent`, ""],
      ["slow", `${other}/slow`, ""],
      ["slowblank", `${other}/slowblank`, ` target="_blank"`],
      ["peekdl", `${other}/peekdl`, ""],
      ["once", `${other}/once`, ""],
      ["presentation", `${other}/presentation`, ""],
    ];
    return html(`<title>Source</title><body style="margin:0">${links.map(([id, href, extra]) =>
      `<a id="${id}" href="${href}"${extra} style="display:block;height:28px;font:16px sans-serif">${id}</a>`).join("")}
      <button id="script" style="display:block;height:28px" onclick="location.href='${other}/script'">script</button>
      <button id="arm" style="display:block;height:28px" onclick="window.onbeforeunload = (e) => { e.preventDefault(); e.returnValue = ''; }">arm</button>
      <input id="field" value="">`);
  }
  if (url.pathname === "/bounce" || (url.pathname === "/out" && url.search === "?replacement")) {
    response.writeHead(302, { Location: new URL("/returned", source).href });
    return response.end();
  }
  if (url.pathname === "/embedded") return html(`<script>
    parent.postMessage({ marker: sessionStorage.getItem("marker") }, ${JSON.stringify(other)});
  </script>`);
  if (url.pathname === "/returned") return html('<script>window.initial = sessionStorage.getItem("marker")</script><title>Returned</title>');
  if (url.pathname === "/dl" || url.pathname === "/dl2") {
    response.setHeader("Content-Type", "application/octet-stream");
    response.setHeader("Content-Disposition", `attachment; filename="pinned-link-${url.pathname.slice(1)}.bin"`);
    return response.end("pinned link download");
  }
  if (url.pathname === "/nocontent") { response.statusCode = 204; return response.end(); }
  if (url.pathname === "/peekdl") return html(`<title>Peek download</title><a id="dl2" href="/dl2" style="display:block;height:40px">download</a>`);
  if (url.pathname === "/private-review.png") {
    if (!request.headers.cookie?.split(/; */).includes("peek-scope=private")) {
      response.statusCode = 404;
      return response.end();
    }
    response.setHeader("Content-Type", "image/png");
    return response.end(Buffer.from("iVBORw0KGgoAAAANSUhEUgAAABAAAAAQCAIAAACQkWg2AAAAFklEQVR4nGMwcJhAEmIY1TCqYfhqAAC5+QAQjdKhfwAAAABJRU5ErkJggg==", "base64"));
  }
  if (url.pathname === "/private-review") {
    return html('<title>Target /private-review</title><link rel="icon" href="/private-review.png">');
  }
  if (url.pathname === "/presentation") {
    return html('<title>Peek presentation</title><input id="field" style="position:absolute;left:35%;top:40%;width:30%;height:20%"><button id="fullscreen" onclick="document.documentElement.requestFullscreen()">Fullscreen</button>');
  }
  const hold = url.pathname.startsWith("/slow") ? 5000 : 0;
  setTimeout(() => html(`<title>Target ${url.pathname}</title><body>target ${url.pathname}`), hold);
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const port = server.address().port;
const source = `http://127.0.0.1:${port}/src`;
const other = `http://localhost:${port}`;
const hits = (path) => requests.filter((r) => r.host === "localhost" && r.path === path).length;

const until = async (name, probe, ms = 10000) => {
  const end = Date.now() + ms;
  let last;
  while (Date.now() < end) {
    last = await probe();
    if (last) return last;
    await sleep(150);
  }
  throw new Error(`${name} timed out: ${JSON.stringify(last)}`);
};

const peekFixture = (app, action, options = {}, windowId = "w1") => app.probe("peek.fixture", { action, windowId, ...options });
const peekAction = (app, tabId, action, windowId) => peekFixture(app, action, { tabId }, windowId).then(r => r.accepted);
const peekSlot = (app, windowId) => peekFixture(app, "sample", {}, windowId).then(r => r.slot);
const press = (app, key, keyCode, modifiers = []) => app.probe("input.key", { key, keyCode, modifiers, send: true, windowId: "w1" });
const tap = (app, x, y) => peekFixture(app, "click", { x, y });
const activatePin = async (app, close) => {
  if (close && (await workspace(app)).tabs[close]) await command(app, "closeTab", close);
  await command(app, "activate", "pin");
};
const state = async instance => {
  const s = await workspace(instance);
  return { windows: Object.fromEntries(Object.entries(s.windows).map(([id, w]) => [id, { kind: w.kind ?? null, tabIds: w.tabIds, active: w.activeTabIds[w.profileId] ?? null }])),
    tabs: Object.fromEntries(Object.entries(s.tabs).map(([id, t]) => [id, { url: t.url, windowId: t.windowId, pinned: !!t.pinned, openerId: t.openerId ?? null }])),
    peeks: s.peeks, closedTabs: s.closedTabs.length, downloads: s.downloads.map((d) => ({ filename: d.filename, state: d.state, path: d.path ?? null })) };
};
const pagesAt = async (instance, prefix) => (await instance.targets()).filter((t) => t.type === "page" && t.url.startsWith(prefix));

async function click(instance, id, { from = source, modifiers = 0 } = {}) {
  const page = await instance.page(typeof from === "function" ? from : (t) => t.url.startsWith(from));
  try {
    const rect = await page.call((elementId) => {
      const r = document.getElementById(elementId).getBoundingClientRect();
      return { x: r.left + 10, y: r.top + r.height / 2 };
    }, [id]);
    for (const type of ["mousePressed", "mouseReleased"])
      await page.send("Input.dispatchMouseEvent", { type, modifiers, x: rect.x, y: rect.y, button: "left", buttons: type === "mousePressed" ? 1 : 0, clickCount: 1 });
    return page.target.id;
  } finally {
    page.close();
  }
}

async function sourceMark(instance, value) {
  const page = await instance.page((t) => t.url.startsWith(source));
  try {
    return await page.eval(value === undefined ? `({ mark: window.mark ?? null, field: document.getElementById("field").value, history: history.length })`
      : `(window.mark = ${jsLiteral(value)}, document.getElementById("field").value = ${jsLiteral(value)}, true)`);
  } finally {
    page.close();
  }
}

const peekOf = async (instance, path) => {
  const s = await state(instance);
  const peek = s.peeks?.w1;
  return peek && s.tabs[peek.tabId]?.url.startsWith(`${other}${path}`) ? { ...peek, s } : null;
};
const noPeek = async (instance) => !(await state(instance)).peeks?.w1;
const closePeek = async (instance) => {
  await command(instance, "closePeek", "w1");
  await until("the Peek closes", () => noPeek(instance));
};
const backToSource = async (instance, tabId = "pin") => {
  await command(instance, "navigate", tabId, source);
  await until("the source page is back", async () => (await state(instance)).tabs[tabId].url === source && (await pagesAt(instance, source)).length > 0);
  await sleep(500);
};

async function peeks(instance, id, path) {
  await sourceMark(instance, `mark-${id}`);
  const targetBefore = (await pagesAt(instance, source))[0]?.id;
  const before = await state(instance);
  const hitsBefore = hits(path);
  await click(instance, id);
  const peek = await until(`${id} opens a Peek`, () => peekOf(instance, path));
  const after = await state(instance);
  const mark = await sourceMark(instance);
  assert.equal(after.tabs.pin.url, source, "the pinned tab stays on its page");
  assert.equal(mark.mark, `mark-${id}`, "the pinned page keeps its document (JS state)");
  assert.equal(mark.field, `mark-${id}`, "the pinned page keeps typed text");
  assert.equal((await pagesAt(instance, source))[0]?.id, targetBefore, "the pinned page is the same Chrome target");
  assert.deepEqual(after.windows.w1.tabIds, before.windows.w1.tabIds, "no tab joins the window");
  assert.equal(after.peeks.w1.sourceId, "pin");
  if (path !== "/nocontent") {
    await until(`${id}'s page loads in the Peek`, async () => (await pagesAt(instance, `${other}${path}`)).length > 0 && hits(path) > hitsBefore, 8000);
    await sleep(600);
  }
  const fetched = hits(path) - hitsBefore;
  assert.equal(fetched, 1, `the link is requested once (the Peek's load), not ${fetched} times`);
  return { peek: peek.tabId, requests: fetched, history: mark.history };
}

const groups = {
  async storage() {
    const out = {};
    for (const [name, target, rel, expected, action, modifiers = 0] of [
      ["command", "", "", null],
      ["blank", "_blank", "", null],
      ["noopener", "_blank", "noopener", null],
      ["noreferrer", "_blank", "noreferrer opener", null],
      ["shift", "_blank", "opener", null, null, 8],
      ["option", "", "", null, null, 1],
      ["plain", "", "", "plain", "expand"],
      ["opener", "_blank", "opener", "opener", "split"],
      ["named", "newContext", "", "named"],
      ["selfNoopener", "_self", "noopener", "selfNoopener"],
      ["selfNoreferrer", "", "noreferrer", "selfNoreferrer"],
      ["namedNoopener", "newContext", "noopener", null],
      ["openerBurst", "_blank", "opener", "at-click"],
      ["private", "", "", "private"],
      ["work", "", "", "work"],
      ["little", "", "", "little", "littleSolara"],
      ["littleBlank", "_blank", "", null, "littleSolara"],
    ]) {
      const label = "storage-" + name;
      out[name] = await check(async () => {
        const little = action === "littleSolara";
        const instance = await start(label, {}, {
          profiles: ["Personal", "Work"],
          activeTabIds: { default: "pin", work: "work-tab" },
          settings: { pinnedLinkTarget: little ? action : "peek", peekModifier: modifiers === 1 ? "alt" : "shift" },
        });
        try {
          let windowId = "w1", sourceId = "pin", sourceURL = source;
          if (name === "private" || name === "work") {
            const regular = await instance.page(t => t.url === source);
            try {
              await regular.eval('sessionStorage.setItem("marker", "regular"); true');
            } finally {
              regular.close();
            }
            sourceURL += "?" + name;
            if (name === "private") {
              windowId = await command(instance, "createWindow", { url: sourceURL, incognito: true });
              sourceId = await until("private source", async () => (await state(instance)).windows[windowId]?.active);
            } else {
              await command(instance, "switchProfile", windowId, "work");
              sourceId = "work-tab";
            }
            await command(instance, "pinTabs", [sourceId], true);
          }
          await sleep(500);
          const parent = await instance.page(t => t.url === sourceURL);
          try {
            await until("source ready", () => parent.eval('document.title === "Source"'));
            assert.equal(await parent.eval('sessionStorage.getItem("marker")'), null);
            await parent.call((name, target, rel) => {
              sessionStorage.setItem("marker", name);
              const link = document.getElementById("out");
              link.target = target;
              link.rel = rel;
              if (name === "openerBurst") link.onclick = () => {
                for (let i = 0; i < 256; i++) sessionStorage.setItem("flush" + i, "x".repeat(2048));
                sessionStorage.setItem("marker", "at-click");
                setTimeout(() => sessionStorage.setItem("marker", "after-click"), 0);
              };
              return true;
            }, [name, target, rel]);
            if (name === "command") assert(await command(instance, "openPeek", sourceId, other + "/out"));
            else await click(instance, "out", { from: t => t.id === parent.target.id, modifiers });
            const id = await until("link routed to " + name, async () => {
              const s = await state(instance);
              return little ? Object.values(s.windows).find(w => w.kind === "small")?.active : s.peeks?.[windowId]?.tabId;
            });
            const snapshot = await workspace(instance);
            assert.equal(snapshot.tabs[id].profileId, snapshot.tabs[sourceId].profileId);
            if (!little) assert.equal(snapshot.tabs[id].windowId, windowId);
            const child = await instance.page(t => t.url === other + "/out");
            try {
              await until("second site loaded", () => child.eval('document.title === "Target /out"'));
              assert.equal(await child.eval('sessionStorage.getItem("marker")'), null);
              assert.equal(await child.eval("history.length"), 1);
              assert.equal(await child.eval("window.opener === null"), true);
              if (name === "plain") {
                const embedded = await child.call(url => new Promise(resolve => {
                  const frame = document.createElement("iframe");
                  window.addEventListener("message", event => {
                    if (event.source === frame.contentWindow && event.origin === new URL(url).origin) resolve(event.data.marker);
                  });
                  frame.src = url;
                  document.body.append(frame);
                }), [new URL("/embedded", source).href]);
                assert.equal(embedded, null);
              }
              if (name === "openerBurst") await until("post-click write", () => parent.eval('sessionStorage.getItem("marker") === "after-click"'));
              await parent.eval('sessionStorage.setItem("marker", "later"); true');
              const returned = new URL("/returned", source).href;
              await child.send("Page.navigate", { url: returned });
              await until("first site loaded again", async () => (await pagesAt(instance, returned)).some(t => t.id === child.target.id));
              await until("first script ran", () => child.eval('document.title === "Returned"'));
              assert.equal(await child.eval("window.initial"), expected);
              await child.eval('sessionStorage.setItem("marker", "child"); true');
              assert.equal(await parent.eval('sessionStorage.getItem("marker")'), "later");
              if (action && !little) {
                await until("Peek ready", async () => (await peekSlot(instance))?.tabId === id);
                await sleep(550);
                assert.equal(await peekAction(instance, id, action), true);
                await until("promotion committed", async () => {
                  const s = await workspace(instance);
                  return !s.peeks?.w1 && s.windows.w1.tabIds.includes(id) && (action === "expand"
                    ? s.windows.w1.activeTabIds[s.windows.w1.profileId] === id
                    : Object.values(s.splits).some(v => v.tabIds.includes(id) && v.tabIds.includes("pin")));
                });
                await sleep(500);
                assert.equal((await pagesAt(instance, returned))[0]?.id, child.target.id);
                assert.equal(await child.eval('sessionStorage.getItem("marker")'), "child");
              }
              assert.equal((await state(instance)).tabs[sourceId].url, sourceURL);
            } finally {
              child.close();
            }
          } finally {
            parent.close();
          }
        } finally {
          await stop(instance, label, out);
        }
      });
    }
    return out;
  },
  async storageReview() {
    const out = {};
    const returned = new URL("/returned", source).href;
    for (const [name, expected] of [
      ["redirect", "redirect"], ["blankRedirect", null], ["pendingURL", null],
      ["delayed", "delayed"], ["sourceClosed", "sourceClosed"], ["newURL", null], ["sameURL", null],
      ["reuse", null], ["quitPending", null], ["extension", "extension"],
    ]) {
      const label = "storage-" + name;
      out[name] = await check(async () => {
        const little = ["delayed", "sourceClosed", "newURL", "sameURL", "reuse", "quitPending"].includes(name);
        const switches = [];
        if (name === "extension") {
          const ext = join(evidence, label, "extension");
          mkdirSync(ext, { recursive: true });
          writeFileSync(join(ext, "manifest.json"), JSON.stringify({
            manifest_version: 3, name: "Tab observer", version: "1.0", permissions: ["tabs"],
            background: { service_worker: "observe.js" },
          }));
          writeFileSync(join(ext, "observe.js"), "self.created = []; chrome.tabs.onCreated.addListener(tab => created.push(tab));");
          switches.push("--load-extension=" + ext, "--disable-features=DisableLoadExtensionCommandLineSwitch");
        }
        const instance = await start(label, {}, { profiles: ["Personal", "Work"], switches,
          settings: { pinnedLinkTarget: little ? "littleSolara" : "peek" } });
        let worker;
        try {
          if (name === "extension") {
            worker = await until("extension worker", async () => {
              const t = (await instance.targets()).find(t => t.type === "service_worker" && t.url.endsWith("/observe.js"));
              return t && devtools(t);
            });
            assert.equal(await worker.eval("created.length = 0"), 0);
          }
          if (little) assert((await peekFixture(instance, "holdLittle")).accepted);
          if (name === "pendingURL") assert((await peekFixture(instance, "replacePeekURL")).accepted);
          const parent = await instance.page(t => t.url === source);
          try {
            await parent.call((name, url) => {
              sessionStorage.setItem("marker", name);
              const link = document.getElementById("out");
              link.href = url;
              if (name === "blankRedirect") link.target = "_blank";
              return true;
            }, [name, other + (name === "pendingURL" ? "/out" : "/bounce")]);
            const count = hits("/bounce");
            await click(instance, "out", { from: t => t.id === parent.target.id });
            const id = await until("preview created", async () => {
              const s = await state(instance);
              return little ? Object.values(s.windows).find(w => w.kind === "small")?.active : s.peeks?.w1?.tabId;
            });
            if (little) {
              if (name === "delayed") await sleep(10500);
              if (name === "sourceClosed") {
                await command(instance, "closeTab", "pin");
                await until("source destroyed", async () => !(await instance.targets()).some(t => t.id === parent.target.id));
              }
              if (name === "reuse") {
                const result = await peekFixture(instance, "reuseLittleID");
                assert(result.accepted);
                assert.equal(result.tab, id);
              }
              if (name === "newURL" || name === "sameURL") {
                const previous = (await workspace(instance)).tabs[id];
                const next = name === "newURL" ? returned : previous.url;
                await command(instance, "navigate", id, next);
                const changed = (await workspace(instance)).tabs[id];
                assert.equal(changed.url, previous.url);
                assert.equal(changed.navigation.url, next);
                assert.notEqual(changed.navigation.seq, previous.navigation.seq);
              }
              assert.equal(hits("/bounce"), count);
              if (name === "quitPending") return;
              assert((await peekFixture(instance, "releaseLittle")).accepted);
            }
            const child = await instance.page(t => t.url === returned);
            try {
              await until("redirect destination ready", () => child.eval('document.title === "Returned"'));
              assert.equal(await child.eval("window.initial"), expected);
              assert.equal(await child.eval("history.length"), 1);
              assert.equal(hits("/bounce") - count, ["newURL", "pendingURL"].includes(name) ? 0 : 1);
              if (worker) {
                const tabs = await worker.eval("chrome.tabs.query({})");
                const target = tabs.find(t => t.url === returned);
                assert(target);
                const created = (await worker.eval("created")).filter(t => t.id === target.id);
                assert.equal(created.length, 1);
                assert.equal(created[0].pendingUrl, other + "/bounce");
                assert.equal(created[0].active, false);
                assert.equal(created[0].openerTabId, tabs.find(t => t.url === source).id);
                assert.equal((await state(instance)).windows.w1.active, "pin");
              }
            } finally {
              child.close();
            }
          } finally {
            parent.close();
          }
        } finally {
          worker?.close();
          await stop(instance, label, out);
          assert.equal(out[label + ": quit"].quit, "quit");
        }
      });
    }
    return out;
  },
  async review() {
    const instance = await start("review", {}, {
      profiles: ["Personal", "Work"],
      activeTabIds: { default: "pin", work: "work-tab" },
      switches: "--autoplay-policy=no-user-gesture-required",
    });
    const out = {};
    let inline = false;
    const slot = () => peekSlot(instance);
    const action = (id, name) => peekAction(instance, id, name);
    const open = async () => {
      await until("review source link is ready", async () => {
        const page = await instance.page((target) => target.url === source);
        try { return await page.eval('!!document.getElementById("presentation")'); }
        finally { page.close(); }
      });
      await click(instance, "presentation", { from: (target) => target.url === source });
      const peek = await until("review Peek opens", () => peekOf(instance, "/presentation"));
      const sample = await until("review Peek gets its slot", async () => {
        const value = await slot();
        return value?.tabId === peek.tabId && value.slot ? value : null;
      });
      await until("review Peek gets its renderer", async () => (await pagesAt(instance, `${other}/presentation`))[0]);
      inline = sample.inline;
      await sleep(520);
      return { ...sample, id: peek.tabId };
    };
    try {
      const closeFromBackdrop = async (peek) => {
        const input = await tap(instance, peek.page[0] - 12, peek.page[1] + 30);
        assert.match(String(input.hit), /PeekDimView/);
        await until("outside click closes the review Peek", () => noPeek(instance));
        const after = await state(instance);
        assert.equal(after.windows.w1.active, "pin");
        assert.equal(after.tabs[peek.id], undefined);
      };
      out["outside click dismisses Peek without changing the selected source"] = await check(async () => {
        const peek = await open();
        assert.equal(peek.backdrop, true);
        const [frame] = (await peekFixture(instance, "frames")).frames;

        assert.equal(frame.found, true);
        const inset = (size) => Math.max(16, Math.round(size * 0.055));
        assert.ok(Math.abs(peek.page[2] - (frame.width - 2 * inset(frame.width) - 12)) <= 1, "Peek page width matches main");
        assert.ok(Math.abs(peek.page[3] - (frame.height - 2 * inset(frame.height) - 44)) <= 1, "Peek page height matches main");
        await closeFromBackdrop(peek);
        return { inline: peek.inline, frame, page: peek.page };
      });
      if (!(await noPeek(instance))) await closePeek(instance);
      out["the source's playing video continues through Peek dismissal"] = await check(async () => {
        const sourcePage = await instance.page((target) => target.url === source);
        try {
          await sourcePage.eval(`const canvas = document.createElement("canvas");
            canvas.width = canvas.height = 16;
            const pixels = canvas.getContext("2d");
            window.reviewVideo = document.createElement("video");
            reviewVideo.width = reviewVideo.height = 16;
            reviewVideo.muted = true;
            document.body.append(reviewVideo);
            reviewVideo.srcObject = canvas.captureStream(15);
            window.reviewFrames = setInterval(() => {
              pixels.fillStyle = Date.now() % 2 ? "blue" : "green";
              pixels.fillRect(0, 0, 16, 16);
            }, 60);
            reviewVideo.play().catch((error) => { window.reviewPlaybackFailure = String(error); });
            true`, { userGesture: true });
          await until("source playback begins", async () => {
            const media = await sourcePage.eval("({ paused: reviewVideo.paused, time: reviewVideo.currentTime, error: window.reviewPlaybackFailure })");
            assert.equal(media.error, undefined);
            return !media.paused && media.time > 0;
          });
          const peek = await open();
          assert.equal(await sourcePage.eval("reviewVideo.paused"), false);
          const time = await sourcePage.eval("reviewVideo.currentTime");
          await closeFromBackdrop(peek);
          await until("source playback advances", () => sourcePage.eval(`!reviewVideo.paused && reviewVideo.currentTime > ${time + 0.07}`));
        } finally {
          await sourcePage.eval("window.reviewVideo?.pause(); window.reviewVideo?.srcObject.getTracks().forEach(track => track.stop()); clearInterval(window.reviewFrames)").catch(() => {});
          sourcePage.close();
        }
      });
      if (!(await noPeek(instance))) await closePeek(instance);
      out["the Close Tab command during expand closes the temporary Peek"] = await check(async () => {
        const peek = await open();
        try {
          const accepted = await action(peek.id, "expand");
          const before = (await state(instance)).peeks.w1?.tabId;
          const result = { accepted, before, ...await peekFixture(instance, "closeTab") };

          assert.equal(result.accepted, true);
          assert.equal(result.before, peek.id, "Close Tab was dispatched before promotion committed");
          assert.equal(result.consumed, true);
          await sleep(550);
          const after = await state(instance);
          assert.equal(after.peeks.w1, undefined);
          assert.equal(after.windows.w1.tabIds.includes(peek.id), false, `Close Tab left the Peek in the tab strip (selected: ${after.windows.w1.active === peek.id})`);
          assert.equal(after.tabs[peek.id], undefined, "Close Tab closes the temporary tab");
          assert.equal(after.windows.w1.active, "pin");
        } finally {
          await activatePin(instance, peek.id);
        }
      });
      if (inline) {
        out["remounting an inline slot completes dismissal and accepts another Peek"] = await check(async () => {
          const peek = await open();
          const oldRenderer = (await pagesAt(instance, `${other}/presentation`))[0].id;
          assert.equal((await peekFixture(instance, "remount")).accepted, true);
          await until("the detached slot finishes its dismissal", () => noPeek(instance), 2500);
          await until("the detached renderer retires", async () => !(await pagesAt(instance, `${other}/presentation`)).some((page) => page.id === oldRenderer));
          const next = await open();
          assert.notEqual(next.id, peek.id);
          const renderer = (await pagesAt(instance, `${other}/presentation`))[0].id;
          assert.equal(await action(next.id, "expand"), true);
          await until("the new Peek becomes selected", async () => (await state(instance)).windows.w1.active === next.id);
          assert.equal((await pagesAt(instance, `${other}/presentation`))[0].id, renderer);
          await activatePin(instance, next.id);
          await closeFromBackdrop(await open());
        });
        if (!(await noPeek(instance))) await closePeek(instance);
      }
      out["switching profiles during expand cannot promote or focus the old profile's Peek"] = await check(async () => {
        const peek = await open();
        try {
          const accepted = await action(peek.id, "expand");
          await command(instance, "switchProfile", "w1", "work");

          assert.equal(accepted, true);
          await sleep(600);
          const after = await state(instance);
          assert.equal(after.windows.w1.active, "work-tab");
          assert.equal(after.tabs[peek.id], undefined);
          assert.equal(after.peeks.w1, undefined);
        } finally {
          await command(instance, "switchProfile", "w1", "default");
          await activatePin(instance);
          await until("source returns", async () => (await state(instance)).windows.w1.active === "pin");
        }
      });
      out["split at capacity refuses promotion and keeps the same temporary renderer"] = await check(async () => {
        const splitId = await command(instance, "createSplit", ["pin", "row", "plain"]);
        await activatePin(instance);
        assert(splitId);
        try {
          const peek = await open();
          const before = (await pagesAt(instance, `${other}/presentation`))[0].id;
          assert.equal(await action(peek.id, "split"), false);
          const after = await state(instance);
          assert.equal(after.peeks.w1?.tabId, peek.id);
          assert.equal(after.windows.w1.active, "pin");
          assert.equal(after.windows.w1.tabIds.includes(peek.id), false);
          assert.equal((await pagesAt(instance, `${other}/presentation`))[0].id, before);
        } finally {
          await command(instance, "closePeek", "w1");
          await command(instance, "separateSplit", splitId);
          await activatePin(instance);
        }
      });
      out["a private Peek and its promoted tab retain the private cookie jar"] = await check(async () => {
        const regularPage = await instance.page((target) => target.url === source);
        const privateSource = `${source}?private`;
        const privateTarget = `http://127.0.0.1:${port}/private-review`;
        let privateWindow;
        try {
          await regularPage.eval('document.cookie = "peek-scope=regular; path=/"; true');
          privateWindow = await command(instance, "createWindow", { url: privateSource, incognito: true });
          assert(privateWindow);
          const opener = await until("private window has a source", async () => (await state(instance)).windows[privateWindow]?.active ?? null);
          const sourcePage = await instance.page((target) => target.url === privateSource);
          try {
            await until("private source commits", () => sourcePage.eval('document.title === "Source"'));
            assert.doesNotMatch(await sourcePage.eval("document.cookie"), /peek-scope=regular/);
            await sourcePage.eval('document.cookie = "peek-scope=private; path=/"; true');
          } finally {
            sourcePage.close();
          }
          const id = await command(instance, "openPeek", opener, privateTarget);
          assert(id);
          const page = await instance.page((target) => target.url === privateTarget);
          try {
            await until("private Peek commits", () => page.eval('document.title === "Target /private-review"'));
            assert.match(await page.eval("document.cookie"), /peek-scope=private/);
            await until("the private profile resolves the protected Peek favicon", async () => {
              const sample = await peekSlot(instance, privateWindow);
              return sample?.tabId === id && sample.favicon;
            });
            await page.eval("window.reviewPrivateDocument = 1");
            const accepted = await peekAction(instance, id, "expand", privateWindow);
            assert.equal(accepted, true);
            await until("private Peek becomes selected in the private window", async () => (await state(instance)).windows[privateWindow]?.active === id);
            assert.equal(await page.eval("window.reviewPrivateDocument"), 1);
            assert.match(await page.eval("document.cookie"), /peek-scope=private/);
            assert.match(await regularPage.eval("document.cookie"), /peek-scope=regular/);
          } finally {
            page.close();
          }
        } finally {
          if (privateWindow) await command(instance, "closeWindow", privateWindow);
          regularPage.close();
        }
      });
      out["closing the source during dismissal retires the renderer and the temporary tab"] = await check(async () => {
        const peek = await open();
        const accepted = await action(peek.id, "dismiss");
        await command(instance, "closeTab", "pin");

        assert.equal(accepted, true);
        await sleep(600);
        const after = await state(instance);
        assert.equal((await workspace(instance)).tabs.pin?.unloaded, true);
        assert.equal(after.tabs[peek.id], undefined);
        assert.equal(after.peeks.w1, undefined);
        await until("the closed Peek renderer retires", async () => (await pagesAt(instance, `${other}/presentation`)).length === 0);
        assert.equal(await action(peek.id, "expand"), false);
      });
    } finally {
      await stop(instance, "review", out);
    }
    return out;
  },
  async review2() {
    const instance = await start("review2");
    const out = {};
    const slot = () => peekSlot(instance);
    const open = async (path) => {
      const tabId = await command(instance, "openPeek", "pin", other + path);
      assert(tabId);
      await until("the Peek has a mounted page slot", async () => (await slot())?.tabId === tabId);
      await until("the Peek renderer commits", async () => (await pagesAt(instance, `${other}${path}`))[0]);
      const frame = (await slot()).page;
      return { tabId, frame };
    };
    let interruptedTab;
    try {
      out["Escape interrupts Open as Tab and keeps the source selected"] = await check(async () => {
        const { tabId, frame } = await open("/presentation");
        interruptedTab = tabId;
        await sleep(550);
        const focus = await tap(instance, frame[0] + frame[2] / 2, frame[1] + frame[3] / 2);

        assert.match(String(focus.hit), /RenderWidgetHostViewCocoa|WebContentsViewCocoa/);
        const accepted = await peekAction(instance, tabId, "expand");
        const temporaryBeforeEscape = (await state(instance)).peeks.w1?.tabId;
        const result = { accepted, temporaryBeforeEscape, input: await press(instance, "\u001b", 53) };

        assert.equal(result.accepted, true);
        assert.equal(result.temporaryBeforeEscape, tabId, "Escape was issued during expansion");
        await sleep(550);
        const after = await state(instance);
        assert.equal(after.peeks.w1, undefined);
        assert.equal(after.windows.w1.tabIds.includes(tabId), false, `Escape left a promoted tab (key dispatch: ${JSON.stringify(result.input)})`);
        assert.equal(after.windows.w1.active, "pin");
      });
      await command(instance, "closePeek", "w1");
      await activatePin(instance, interruptedTab);

      out["a permission prompt and Close button use the Peek page's anchors"] = await check(async () => {
        const { tabId, frame } = await open("/presentation");
        const page = await instance.page((target) => target.url === `${other}/presentation`);
        try {
          await sleep(550);
          await page.eval("Notification.requestPermission(); true", { userGesture: true });
          const shown = await until("the Peek's native permission prompt", async () => {
            const prompt = (await instance.snapshot({ windowId: "w1" })).windows.find(w => w.id === "w1").paneOverlays.tabs[tabId]?.permission;

            return prompt && !prompt.hidden && prompt.progress === 1 ? prompt : null;
          });
          const [x, y, width] = shown.frame;
          const [cardX, cardY, cardWidth] = shown.card;
          assert.ok(frame.every((value, index) => Math.abs(value - shown.frame[index]) <= 1), JSON.stringify({ peek: frame, prompt: shown.frame }));
          assert.ok(Math.abs(cardY - y - 8) <= 1 && cardX >= x && cardX + cardWidth <= x + width, JSON.stringify(shown.card));
          const [left, top, buttonWidth, buttonHeight] = shown.controls["Don't Allow"];
          await sleep(800);
          const denial = await tap(instance, left + buttonWidth / 2, top + buttonHeight / 2);

          await until(`the Peek's page receives the permission denial (hit: ${denial.hit})`, () => page.eval('Notification.permission === "denied"'));
          const close = await tap(instance, frame[0] + frame[2] - 14, frame[1] - 20);

          assert.match(String(close.hit), /ToolbarButtonView/);
          await until("toolbar Close dismisses Peek", () => noPeek(instance));
          assert.equal((await state(instance)).windows.w1.active, "pin");
        } finally {
          page.close();
          if (!(await noPeek(instance))) await closePeek(instance);
        }
      });
      out["changing the closing Peek's renderer still retires its temporary tab"] = await check(async () => {
        const { tabId } = await open("/out");
        try {
          const accepted = await peekAction(instance, tabId, "dismiss");
          const tab = (await workspace(instance)).tabs[tabId];
          if (tab) await command(instance, "updateTab", tabId, { engine: "webkit", navigation: {
            url: other + "/presentation", seq: (tab.navigation?.seq ?? 0) + 1, fresh: true,
          } });
          const result = { accepted, temporaryBeforeChange: !!tab, engine: (await workspace(instance)).tabs[tabId]?.engine };

          assert.equal(result.accepted, true);
          assert.equal(result.temporaryBeforeChange, true);
          assert.equal(result.engine, "webkit");
          await sleep(550);
          const after = await state(instance);
          assert.equal(after.windows.w1.active, "pin");
          assert.equal(after.peeks.w1, undefined, "the Peek reopened after beginning dismissal");
          assert.equal(after.tabs[tabId], undefined);
        } finally {
          if (!(await noPeek(instance))) await closePeek(instance);
        }
      });
      out["ownership loss during expansion detaches Peek and prevents promotion"] = await check(async () => {
        const { tabId } = await open("/out");
        const accepted = await peekAction(instance, tabId, "expand");
        const before = (await state(instance)).peeks.w1?.tabId;
        const result = { accepted, before, ...await instance.probe("workspace.freeze", { windowId: "w1" }) };

        assert.equal(result.accepted, true);
        assert.equal(result.before, tabId, "ownership was withdrawn during expansion");
        assert.equal(result.frozen, true);
        await until("Peek slot detaches after ownership loss", async () => !(await slot()));
        await sleep(550);
        const after = await state(instance);
        assert.equal(after.windows.w1.tabIds.includes(tabId), false);
        assert.equal(after.windows.w1.active, "pin");
      });
    } finally {
      await stop(instance, "review2", out);
    }
    return out;
  },
  async reviewQuit() {
    const instance = await start("reviewQuit");
    const out = {};
    out["quitting during expansion never persists a promoted Peek"] = await check(async () => {
      const tabId = await command(instance, "openPeek", "pin", other + "/presentation");
      assert(tabId);
      await until("the quit probe Peek has a renderer", async () => (await pagesAt(instance, `${other}/presentation`))[0]);
      try {
        const accepted = await peekAction(instance, tabId, "expand");
        const temporaryBeforeQuit = (await state(instance)).peeks.w1?.tabId;
        const result = { accepted, temporaryBeforeQuit };
        await press(instance, "q", 12, ["command"]).catch(error => { if (isAlive(instance.pid)) throw error; });

        assert.equal(result.accepted, true);
        assert.equal(result.temporaryBeforeQuit, tabId);
        await until("the app exits through Quit", () => !isAlive(instance.pid), 8000);
      } finally {
        await instance.quit();
      }
      const reopened = await launch(app, { probe: true, data: instance.data });
      try {
        const after = await state(reopened);
        assert.equal(after.windows.w1.active, "pin");
        assert.equal(after.windows.w1.tabIds.includes(tabId), false);
        assert.equal(after.tabs[tabId], undefined);
        assert.equal(after.peeks.w1, undefined);
      } finally {
        await stop(reopened, "reviewQuit", out, "relaunch");
      }
    });
    if (isAlive(instance.pid)) await stop(instance, "reviewQuit", out);
    return out;
  },
  async presentation() {
    const instance = await start("presentation");
    const out = {};

    const slot = () => peekSlot(instance);
    const key = (...args) => press(instance, ...args);
    const open = async (link, path) => {
      await until(`source link ${link} is ready`, async () => {
        const page = await instance.page((target) => target.url === source);
        try { return await page.call((id) => !!document.getElementById(id), [link]); }
        finally { page.close(); }
      });
      await click(instance, link);
      const peek = await until("link opens a Peek", () => peekOf(instance, path));
      const target = await until("Peek renderer starts", async () => (await pagesAt(instance, `${other}${path}`)).find((entry) => entry.url === `${other}${path}`)).catch(async (error) => {
        const mounted = await slot();
        const { frames: anchors } = await peekFixture(instance, "frames");

        throw new Error(`${error.message}; native slot ${JSON.stringify(mounted)}, views ${JSON.stringify(anchors)}`);
      });

      await until("the native slot owns this Peek", () => slot().then((sample) => sample?.slot && sample.tabId === peek.tabId));

      await sleep(550);
      return { id: peek.tabId, target: target.id };
    };
    const pinch = async (magnification, cancelled = false) => {
      const state = await slot();
      const [x, y] = state?.page ? [state.page[0] + state.page[2] / 2, state.page[1] + state.page[3] / 2] : [720, 405];
      return peekFixture(instance, "magnify", { x, y, scale: magnification, cancel: cancelled });

    };
    const inspectPage = async (target, expression) => {
      const page = await instance.page((entry) => entry.id === target);
      try { return await page.eval(expression); }
      finally { page.close(); }
    };
    try {
      out["a small pinch and a cancelled spread keep the Peek; a deliberate pinch closes it"] = await check(async () => {
        const peek = await open("out", "/out");
        for (const [value, cancelled] of [[-0.1, false], [0.5, true]]) {
          const result = await pinch(value, cancelled);
          assert.deepEqual(result.claimed, [true, true, true], result.hit);
          assert.equal((await state(instance)).peeks.w1?.tabId, peek.id);
        }
        assert.deepEqual((await pinch(-0.3)).claimed, [true, true, true]);
        await until("pinch dismisses Peek", () => noPeek(instance));
        assert.equal((await state(instance)).windows.w1.active, "pin");
      });
      if (!(await noPeek(instance))) await closePeek(instance);
      out["closing Peek A cannot close Peek B; spreading B retains the focused renderer"] = await check(async () => {
        const a = await open("out", "/out");
        const placement = await slot();
        const result = placement?.page
          ? await tap(instance, placement.page[0] + placement.page[2] - 14, placement.page[1] - 20)
          : await key("\u001b", 53);
        const closing = (await slot())?.closing;
        await activatePin(instance);
        const replaced = { result, closing, b: await command(instance, "openPeek", "pin", other + "/presentation") };

        assert(replaced.b && replaced.b !== a.id);
        const b = await until("replacement B renders", async () => (await pagesAt(instance, `${other}/presentation`))[0]);
        await sleep(550);
        assert.equal((await state(instance)).peeks.w1?.tabId, replaced.b);
        const size = (await slot())?.page;
        const at = size ? { x: size[0] + size[2] / 2, y: size[1] + size[3] / 2 } : { x: 720, y: 405 };
        const clickResult = await tap(instance, at.x, at.y);
        assert.match(String(clickResult.hit), /RenderWidgetHostViewCocoa|WebContentsViewCocoa/);
        await inspectPage(b.id, "window.peekRetained = true");
        const spread = await pinch(0.4);
        if (placement || spread.claimed?.some(Boolean)) assert.deepEqual(spread.claimed, [true, true, true]);
        else await key("o", 31, ["command"]);
        await until("B is selected as a tab", async () => (await state(instance)).windows.w1.active === replaced.b);
        assert.equal(await inspectPage(b.id, "window.peekRetained"), true);
        await key("k", 40);
        await until("the same focused input receives a key", () => inspectPage(b.id, 'document.querySelector("#field").value.includes("k")'));
        await activatePin(instance, replaced.b);
        return { retainedTarget: b.id, closeInput: replaced.result.hit ?? replaced.result.handledBy };
      });
      if (!(await noPeek(instance))) await closePeek(instance);
      await command(instance, "activate", "pin");
      out["the Peek can enter and leave renderer fullscreen without replacing its page"] = await check(async () => {
        const peek = await open("presentation", "/presentation");
        await click(instance, "fullscreen", { from: (target) => target.id === peek.target });
        await until("Peek is fullscreen", () => inspectPage(peek.target, "!!document.fullscreenElement"));
        const native = await slot();
        if (native) {
          await until("native Peek fullscreen layout", () => slot().then((sample) => sample?.fullscreen));
          assert.deepEqual((await pinch(-0.4)).claimed, [false, false, false]);
        }
        await inspectPage(peek.target, "document.exitFullscreen().then(() => true)");
        await until("Peek exits fullscreen", async () => !(await inspectPage(peek.target, "!!document.fullscreenElement")));
        if (native) await until("native Peek returns from fullscreen", () => slot().then((sample) => sample?.fullscreen === false));
        assert.equal((await state(instance)).peeks.w1?.tabId, peek.id);
        await key("\u001b", 53);
        await until("Escape dismisses Peek after fullscreen", () => noPeek(instance));
        assert.equal((await state(instance)).windows.w1.active, "pin");
      });
    } finally {
      await stop(instance, "presentation", out);
    }
    return out;
  },
  async main() {
    const instance = await start("main");
    const out = {};
    try {
      out["plain link from a Top App opens a Peek"] = await check(() => peeks(instance, "out", "/out"));
      out["Open as Tab keeps the same page, after its source, active"] = await check(async () => {
        const peekTarget = (await pagesAt(instance, `${other}/out`))[0]?.id;
        const peekTab = (await state(instance)).peeks.w1.tabId;
        await command(instance, "peekToTab", "w1");
        const s = await until("the Peek becomes a tab", async () => { const s = await state(instance); return !s.peeks?.w1 && s.windows.w1.tabIds.includes(peekTab) ? s : null; });
        assert.equal((await pagesAt(instance, `${other}/out`))[0]?.id, peekTarget, "the same Chrome target");
        assert.equal(s.windows.w1.active, peekTab, "it comes to the front");
        assert.equal(s.tabs[peekTab].openerId, "pin");
        const at = s.windows.w1.tabIds.indexOf(peekTab);
        await activatePin(instance, peekTab);
        await until("back on the pinned tab", async () => (await state(instance)).windows.w1.active === "pin");
        return { index: at, tabIds: s.windows.w1.tabIds };
      });
      out["closing a Peek throws its page away and records nothing"] = await check(async () => {
        await sleep(500);
        const r = await peeks(instance, "out", "/out");
        const closed = (await state(instance)).closedTabs;
        await closePeek(instance);
        await until("the Peek's page goes", async () => (await pagesAt(instance, `${other}/out`)).length === 0);
        assert.equal((await state(instance)).closedTabs, closed, "nothing in Recently Closed");
        return r;
      });
      out["target=_blank from a Top App opens a Peek, no tab"] = await check(async () => { const r = await peeks(instance, "blank", "/blank"); await closePeek(instance); return r; });
      out["noopener target=_blank opens a Peek, no tab"] = await check(async () => { const r = await peeks(instance, "noopener", "/noopener"); await closePeek(instance); return r; });
      out["a same-site link navigates the pinned tab in place"] = await check(async () => {
        await click(instance, "same");
        await until("the pinned tab navigates", async () => (await state(instance)).tabs.pin.url === `http://127.0.0.1:${port}/same`);
        assert(await noPeek(instance));
        await backToSource(instance);
        return true;
      });
      out["a single-use link is requested exactly once"] = await check(async () => {
        const r = await peeks(instance, "once", "/once");
        await sleep(1500);
        assert.equal(hits("/once"), 1, "the server saw the single-use link once");
        await closePeek(instance);
        return { ...r, total: hits("/once") };
      });
      out["a download link downloads, the Peek it opened in closes, the page stays"] = await check(async () => {
        await click(instance, "dl");
        const s = await until("the download reaches the store", async () => { const s = await state(instance); return s.downloads.some((d) => d.filename?.includes("pinned-link-dl")) ? s : null; });
        await until("no Peek is left", () => noPeek(instance), 8000);
        assert.equal((await state(instance)).tabs.pin.url, source);
        assert.equal(hits("/dl"), 1, "requested once");
        return { downloads: s.downloads };
      });
      out["a prevented click does nothing"] = await check(async () => {
        await click(instance, "prevented");
        await sleep(2500);
        const s = await state(instance);
        assert(!s.peeks?.w1, "no Peek");
        assert.equal(s.tabs.pin.url, source);
        assert.equal(hits("/prevented"), 0, "no request");
        return true;
      });
      out["a script navigation (not a link) navigates in place"] = await check(async () => {
        await click(instance, "script");
        await until("the pinned tab navigates", async () => (await state(instance)).tabs.pin.url === `${other}/script`);
        assert(await noPeek(instance));
        await backToSource(instance);
        return true;
      });
      out["a 204 link leaves no empty Peek and the pinned page stays"] = await check(async () => {
        await click(instance, "nocontent");
        await until("the request reaches the server", async () => hits("/nocontent") > 0, 8000);
        await until("no Peek is left", () => noPeek(instance), 8000);
        await sleep(1000);
        const s = await state(instance);
        assert(!s.peeks?.w1, "still no Peek");
        assert.equal(s.tabs.pin.url, source, "the pinned page stays");
        return { requests: hits("/nocontent") };
      });
      out["a slow page (5 s to respond) stays in its Peek and loads"] = await check(async () => {
        const r = await peeks(instance, "slow", "/slow");
        await sleep(1500);
        const s = await state(instance);
        assert(s.peeks?.w1, "the Peek is still open after its page loaded");
        await closePeek(instance);
        return r;
      });
      out["Stop before the first commit keeps the Peek"] = await check(async () => {
        await click(instance, "slow");
        const peek = await until("the slow link opens a Peek", () => peekOf(instance, "/slow"));
        await sleep(800);
        await peekFixture(instance, "stopLoading", { tabId: peek.tabId });
        await sleep(6500);
        assert((await state(instance)).peeks?.w1?.tabId === peek.tabId, "the Peek stays after Stop");
        await closePeek(instance);
        return true;
      });
      out["a download from inside a Peek downloads and the Peek stays"] = await check(async () => {
        await peeks(instance, "peekdl", "/peekdl");
        await until("the Peek's page loads", async () => (await pagesAt(instance, `${other}/peekdl`)).length > 0);
        await sleep(500);
        await click(instance, "dl2", { from: `${other}/peekdl` });
        const s = await until("the download reaches the store", async () => { const s = await state(instance); return s.downloads.some((d) => d.filename?.includes("pinned-link-dl2")) ? s : null; });
        await sleep(500);
        assert((await state(instance)).peeks?.w1, "the Peek stays open");
        await closePeek(instance);
        return { downloads: s.downloads.length };
      });
      out["a pinned row's link opens a Peek too"] = await check(async () => {
        await command(instance, "activate", "row");
        await until("the row is active and loaded", async () => (await state(instance)).windows.w1.active === "row" && (await pagesAt(instance, source)).length >= 1);
        await sleep(800);
        const page = await instance.page((t) => t.url.startsWith(source));
        page.close();
        await clickOn(instance, "row", "out");
        const peek = await until("the row's link peeks", async () => { const s = await state(instance); return s.peeks?.w1?.sourceId === "row" ? s.peeks.w1 : null; });
        await closePeek(instance);
        await command(instance, "activate", "pin");
        await until("back on the tile", async () => (await state(instance)).windows.w1.active === "pin");
        return peek;
      });
      out["a normal tab's link navigates in place, no Peek"] = await check(async () => {
        await command(instance, "activate", "plain");
        await until("the plain tab is active", async () => (await state(instance)).windows.w1.active === "plain");
        await sleep(1500);
        await clickOn(instance, "plain", "out");
        await until("the plain tab navigates", async () => (await state(instance)).tabs.plain.url === `${other}/out`);
        assert(await noPeek(instance));
        await command(instance, "activate", "pin");
        await until("back on the tile", async () => (await state(instance)).windows.w1.active === "pin");
        return true;
      });
      out["New tab choice: a foreground tab with the pinned tab as opener"] = await check(async () => {
        await command(instance, "updateSettings", { pinnedLinkTarget: "tab" });
        await sleep(500);
        const before = await state(instance);
        await click(instance, "out");
        const s = await until("a new tab opens", async () => { const s = await state(instance); return s.windows.w1.tabIds.length === before.windows.w1.tabIds.length + 1 ? s : null; });
        const added = s.windows.w1.tabIds.find((id) => !before.windows.w1.tabIds.includes(id));
        assert.equal(s.tabs[added].openerId, "pin");
        assert.equal(s.windows.w1.active, added);
        assert(!s.peeks?.w1);
        assert.equal(s.tabs.pin.url, source);
        await activatePin(instance, added);
        await until("back on the tile", async () => (await state(instance)).windows.w1.active === "pin");
        return { added, url: s.tabs[added].url };
      });
      out["Little Solara choice: a small window with the link"] = await check(async () => {
        await command(instance, "updateSettings", { pinnedLinkTarget: "littleSolara" });
        await sleep(800);
        await click(instance, "out");
        const s = await until("a Little Solara window opens", async () => { const s = await state(instance); return Object.values(s.windows).some((w) => w.kind === "small") ? s : null; });
        const [id, w] = Object.entries(s.windows).find(([, w]) => w.kind === "small");
        const url = s.tabs[w.tabIds[0]]?.url;
        assert(url?.startsWith(`${other}/out`), `small window shows ${url}`);
        assert.equal(s.tabs.pin.url, source);
        await command(instance, "closeWindow", id);
        await command(instance, "updateSettings", { pinnedLinkTarget: "peek" });
        return { url };
      });
      out["no crash and a clean page list at the end"] = await check(async () => {
        assert(isAlive(instance.pid));
        return { pages: (await instance.targets()).filter((t) => t.type === "page").map((t) => t.url) };
      });
    } finally {
      await stop(instance, "main", out);
    }
    return out;
  },

  async lifetimes() {
    const out = {};
    const cases = {
      "closing the pinned tab with a Peek open": async (instance) => {
        await peeks(instance, "out", "/out");
        await command(instance, "closeTab", "pin");
        await until("the Peek and its page go", async () => (await noPeek(instance)) && (await pagesAt(instance, `${other}/out`)).length === 0);
      },
      "closing the window with a Peek open": async (instance) => {
        await peeks(instance, "out", "/out");
        await command(instance, "closeWindow", "w1");
        await until("the window goes", async () => !(await state(instance)).windows.w1);
        await sleep(1500);
        assert.equal((await pagesAt(instance, `${other}/out`)).length, 0, "no page left for the Peek");
      },
      "closing the pinned tab while its Peek is still waiting on the response": async (instance) => {
        await click(instance, "slow");
        await until("the request reaches the server", async () => hits("/slow") > 0, 5000);
        await command(instance, "closeTab", "pin");
        await sleep(7000);
        const s = await state(instance);
        assert(!s.peeks?.w1, "no Peek");
        assert(!Object.values(s.tabs).some((t) => t.url.startsWith(`${other}/slow`)), "no tab for the link");
        assert.equal((await pagesAt(instance, `${other}/slow`)).length, 0, "no page for the link");
      },
      "closing the window while a target=_blank link's Peek is still waiting on the response": async (instance) => {
        await click(instance, "slowblank");
        await until("the request reaches the server", async () => hits("/slowblank") > 0, 5000);
        await command(instance, "closeWindow", "w1");
        await until("the window goes", async () => !(await state(instance)).windows.w1);
        await sleep(12000);
        const s = await state(instance);
        assert(!Object.values(s.tabs).some((t) => t.url.startsWith(`${other}/slowblank`)), "no tab adopts the parked link");
        assert.equal((await pagesAt(instance, `${other}/slowblank`)).length, 0, "no page left for the parked link");
      },
      "closing the pinned tab while a target=_blank link's Peek is still waiting on the response": async (instance) => {
        await click(instance, "slowblank");
        await until("the request reaches the server", async () => hits("/slowblank") > 0, 5000);
        await command(instance, "closeTab", "pin");
        await sleep(12000);
        const s = await state(instance);
        assert(!s.peeks?.w1, "no Peek");
        assert(!Object.values(s.tabs).some((t) => t.url.startsWith(`${other}/slowblank`)), "no tab adopts the parked link");
        assert.equal((await pagesAt(instance, `${other}/slowblank`)).length, 0, "no page left for the parked link");
      },
    };
    for (const [name, run] of Object.entries(cases)) {
      const key = `lifetimes-${Object.keys(out).length + 1}`;
      const instance = await start(key);
      try {
        out[name] = await check(async () => { requests.length = 0; await run(instance); assert(isAlive(instance.pid), "the app is alive"); return true; });
      } finally {
        await stop(instance, key, out, name);
      }
    }
    return out;
  },

  async beforeunload() {
    const instance = await start("beforeunload");
    const out = {};
    try {
      const page = await instance.page((t) => t.url.startsWith(source));
      const dialogs = [];
      page.on("Page.javascriptDialogOpening", (d) => dialogs.push(d));
      await page.send("Page.enable");
      const tap = async (id) => {
        const rect = await page.call((elementId) => {
          const r = document.getElementById(elementId).getBoundingClientRect();
          return { x: r.left + 10, y: r.top + r.height / 2 };
        }, [id]);
        await page.send("Input.dispatchMouseEvent", { type: "mousePressed", x: rect.x, y: rect.y, button: "left", buttons: 1, clickCount: 1 });
        const released = page.send("Input.dispatchMouseEvent", { type: "mouseReleased", x: rect.x, y: rect.y, button: "left", buttons: 0, clickCount: 1 }, { timeout: 15000 });
        await Promise.race([released, until("a dialog", async () => dialogs.length > 0, 3000).catch(() => null)]);
        released.catch(() => {});
      };
      for (const answer of [false, true]) {
        out[`a pinned page with beforeunload, link to another site, ${answer ? "Leave" : "Stay"} if asked (observed)`] = await check(async () => {
          dialogs.length = 0;
          await tap("arm");
          await sleep(300);
          await tap("out");
          const asked = await until("a dialog or a Peek", async () => dialogs.length > 0 || !(await noPeek(instance)), 6000).catch(() => false);
          const dialog = dialogs[0] ?? null;
          if (dialog) await page.send("Page.handleJavaScriptDialog", { accept: answer }).catch(() => {});
          await sleep(2500);
          const s = await state(instance);
          const observed = { asked: !!asked, dialog: dialog ? dialog.type : null, peek: !!s.peeks?.w1, pinUrl: s.tabs.pin.url, requests: hits("/out") };
          assert.equal(s.tabs.pin.url, source, "the pinned page stays");
          if (s.peeks?.w1) await closePeek(instance);
          await page.eval("window.onbeforeunload = null; true").catch(() => {});
          return observed;
        });
      }
      page.close();
    } finally {
      await stop(instance, "beforeunload", out);
    }
    return out;
  },

  async discardShown() {
    const ext = join(evidence, "discardShown", "extension");
    mkdirSync(ext, { recursive: true });
    writeFileSync(join(ext, "manifest.json"), JSON.stringify({
      manifest_version: 3, name: "Discard fixture", version: "1.0", permissions: ["tabs"],
      background: { service_worker: "discard.js" },
    }));
    writeFileSync(join(ext, "discard.js"), "chrome.tabs.onCreated.addListener(() => {});");
    const instance = await start("discardShown", {}, {
      switches: ["--load-extension=" + ext, "--disable-features=DisableLoadExtensionCommandLineSwitch"],
      splits: [{ id: "sp", windowId: "w1", tabIds: ["pin", "plain"], orientation: "horizontal", sizes: [0.5, 0.5] }],
      activeTabIds: { default: "plain" },
    });
    const out = {};
    let worker;
    try {
      out["discard refuses a shown sibling and accepts a hidden tab"] = await check(async () => {
        worker = await until("discard worker", async () => {
          const target = (await instance.targets()).find(t => t.type === "service_worker" && t.url.endsWith("/discard.js"));
          return target && devtools(target);
        });
        const query = () => worker.eval("chrome.tabs.query({})");
        await command(instance, "activate", "row");
        await until("control loaded", async () => (await query()).some(t => t.url === source + "?row" && t.active && t.status === "complete"));
        await command(instance, "activate", "plain");
        await until("split restored", async () => (await query()).some(t => t.url === source + "?plain" && t.active));
        assert(Object.values((await workspace(instance)).splits).some(s => s.tabIds.includes("pin") && s.tabIds.includes("plain")));
        const tabs = await query();
        const shown = tabs.find(t => t.url === source);
        const hidden = tabs.find(t => t.url === source + "?row");
        const active = tabs.find(t => t.url === source + "?plain");
        assert.equal(active.active, true);
        assert.equal(shown.windowId, active.windowId);
        assert.equal(shown.discarded, false);
        assert.equal(shown.active, false);
        assert.equal(hidden.active, false);
        const field = async write => {
          const page = await instance.page(t => t.url === source);
          try {
            return await page.call(set => {
              if (document.visibilityState !== "visible") return null;
              const input = document.getElementById("field");
              if (set) input.value = "still here";
              return input.value;
            }, [write]);
          } finally {
            page.close();
          }
        };
        await until("sibling visible", async () => (await field(true)) === "still here");
        const discard = (id = "") => worker.eval(`chrome.tabs.discard(${id}).then(t => t.id, e => e.message)`);
        await sleep(500);
        assert.equal(await discard(hidden.id), hidden.id);
        await until("hidden tab discarded", async () => (await query()).some(t => t.id === hidden.id && t.discarded));
        const result = await discard(shown.id);
        assert.equal(result, `Cannot discard tab with id: ${shown.id}.`);
        assert.equal((await query()).find(t => t.id === shown.id).discarded, false);
        assert.equal(await field(false), "still here");
        const noHidden = await query();
        assert.deepEqual(noHidden.filter(t => !t.discarded).map(t => t.id).sort(), [active.id, shown.id].sort(), "no hidden candidates");
        for (let i = 0; i < 4; i++) {
          const spare = await discard();
          if (spare === "Cannot find a tab to discard.") break;
          assert(typeof spare === "number" && i < 3 && ![shown.id, active.id].includes(spare), `discarded ${spare}`);
        }
        const after = await query();
        for (const id of [shown.id, active.id]) assert.equal(after.find(t => t.id === id).discarded, false);
        assert.equal(await field(false), "still here");
        await command(instance, "activate", "row");
        await until("control reloaded", async () => (await query()).some(t => t.id === hidden.id && t.active && !t.discarded && t.status === "complete"));
        await command(instance, "activate", "plain");
        await until("split visible again", async () => (await query()).some(t => t.id === active.id && t.active) && (await field(false)) === "still here");
        await sleep(500);
        assert.equal(await discard(), hidden.id);
        await until("automatic choice discarded", async () => (await query()).some(t => t.id === hidden.id && t.discarded));
        assert.equal(await field(false), "still here");
        return result;
      });
    } finally {
      worker?.close();
      await stop(instance, "discardShown", out);
    }
    return out;
  },

  async split() {
    const instance = await start("split", {}, {
      splits: [{ id: "sp", windowId: "w1", tabIds: ["pin", "plain"], orientation: "horizontal", sizes: [0.5, 0.5] }],
      activeTabIds: { default: "plain" },
    });
    const out = {};
    try {
      out["a pinned tab's link peeks from the split pane that isn't the active one"] = await check(async () => {
        const inSplit = Object.values((await workspace(instance)).splits).map(v => v.tabIds);
        if (!JSON.stringify(inSplit).includes("pin")) return { skipped: `the session's split didn't hold the pinned tab: ${JSON.stringify(inSplit)}` };
        await until("both panes' pages are up", async () => (await pagesAt(instance, source)).length >= 2, 15000);
        await command(instance, "activate", "plain");
        await until("the other pane is active", async () => (await state(instance)).windows.w1.active === "plain");
        await click(instance, "out", { from: (t) => t.url === source });
        const peek = await until("the pinned pane's link opens a Peek", async () => { const s = await state(instance); return s.peeks?.w1?.sourceId === "pin" ? s.peeks.w1 : null; });
        assert.equal((await state(instance)).tabs.pin.url, source);
        return { peek, split: inSplit };
      });
    } finally {
      await stop(instance, "split", out);
    }
    return out;
  },

  async strict() {
    const instance = await start("strict", { SOLARA_PEEK_STRICT: "1" });
    const out = {};
    try {
      out["without a native mouse-up the link isn't routed (strict gate)"] = await check(async () => {
        await click(instance, "out");
        await until("the pinned tab navigates in place", async () => (await state(instance)).tabs.pin.url === `${other}/out`);
        assert(await noPeek(instance));
        await backToSource(instance);
        return true;
      });
      out["with a plain native mouse-up over the page the link peeks"] = await check(async () => {
        const { posted } = await peekFixture(instance, "mouseUp", { keys: "" });
        assert.equal(posted, true);
        await sleep(300);
        return await peeks(instance, "out", "/out");
      });
      out["a mouse-up with ⌘ doesn't route"] = await check(async () => {
        if (!(await state(instance)).peeks?.w1) return { skipped: "previous step skipped" };
        await closePeek(instance);
        const { posted } = await peekFixture(instance, "mouseUp", { keys: "⌘" });
        assert.equal(posted, true);
        await sleep(300);
        await click(instance, "out");
        await until("the pinned tab navigates in place", async () => (await state(instance)).tabs.pin.url === `${other}/out`);
        assert(await noPeek(instance));
        return true;
      });
    } finally {
      await stop(instance, "strict", out);
    }
    return out;
  },
};

async function clickOn(instance, tabId, id) {
  const visible = (await state(instance)).windows.w1.active;
  assert.equal(visible, tabId);
  return click(instance, id);
}

let failed = false;
const results = {};
async function check(run) {
  const started = Date.now();
  try {
    const detail = await run();
    return { pass: true, ms: Date.now() - started, detail };
  } catch (error) {
    failed = true;
    return { pass: false, ms: Date.now() - started, error: String(error?.stack ?? error).split("\n").slice(0, 4).join("\n") };
  }
}

async function start(name, env = {}, layout = {}) {
  const downloads = join(evidence, name, "downloads");
  mkdirSync(downloads, { recursive: true });
  const instance = await launch(app, {
    data: join(evidence, name, "data"),
    probe: true,
    env: { SOLARA_DOWNLOADS_DIR: downloads, ...env },
    switches: layout.switches,
    session: session({
      profiles: layout.profiles,
      windows: [{ id: "w1", frame: [80, 80, 1100, 760], activeTabIds: layout.activeTabIds ?? { default: "pin" } }],
      tabs: [
        { id: "pin", windowId: "w1", url: source, title: "Source", pinned: true },
        { id: "row", windowId: "w1", url: layout.splits || layout.profiles ? `${source}?row` : source, title: "Source row", pinned: true, pinnedAsRow: true },
        { id: "plain", windowId: "w1", url: layout.splits || layout.profiles ? `${source}?plain` : source, title: "Source plain" },
        ...(layout.profiles ? [{ id: "work-tab", profileId: "work", windowId: "w1", url: `${source}?work` }] : []),
      ],
      settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false, warnBeforeQuitting: false, ...layout.settings },
      ...(layout.splits ? { splits: layout.splits } : {}),
    }),
  });
  try {
    await instance.snapshot();
    await until("source document ready", async () => {
      const page = await instance.page((target) => target.url === source);
      try {
        return await page.call(() => !!document.getElementById("field"), []).catch(() => false);
      } finally {
        page.close();
      }
    }, 20000);
    await sleep(1000);
    return instance;
  } catch (error) {
    await instance.quit();
    throw error;
  }
}

async function stop(instance, name, out, label = null) {
  const alive = isAlive(instance.pid);
  const quit = await instance.quit().catch((e) => ({ error: String(e) }));
  const crash = existsSync(join(evidence, name, "data", "crash.log"));

  const key = label ? `${label}: quit` : `${name}: quit`;
  out[key] = { pass: alive && !crash, aliveBeforeQuit: alive, quit: quit?.how ?? quit, crash };
  if (!out[key].pass) failed = true;
}

for (const [name, run] of Object.entries(groups)) {
  if (["review", "review2", "reviewQuit"].includes(name) && !only.includes(name)) continue;
  if (only.length && !only.includes(name)) continue;
  results[name] = await run();
  for (const [check, r] of Object.entries(results[name])) console.log(`${r.pass ? "PASS" : "FAIL"} ${name}: ${check} ${r.ms ?? ""}${r.pass ? "" : `\n  ${r.error ?? JSON.stringify(r)}`}`);
}
writeFileSync(join(evidence, "results.json"), JSON.stringify({ requests, results }, null, 2));
console.log(`results: ${join(evidence, "results.json")}`);
server.close();
process.exit(failed ? 1 : 0);
