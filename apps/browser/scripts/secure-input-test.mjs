import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { once } from "node:events";
import { readFileSync } from "node:fs";
import { createServer } from "node:http";
import { join } from "node:path";
import { launch, quitEnded, session, sleep } from "../../../scripts/lib/instance.mjs";
import { settingsProbe } from "../../../scripts/lib/settings-probe.mjs";
import { stripTools, workspace } from "../../../scripts/lib/workspace-probe.mjs";

const [binary] = process.argv.slice(2);
assert.ok(binary, "usage: node secure-input-test.mjs <Debug Solara.app>");
assert.equal(execFileSync("/usr/libexec/PlistBuddy", ["-c", "Print ACDevBuild", join(binary, "Contents/Info.plist")],
  { encoding: "utf8", timeout: 5000 }).trim(), "YES", "use a development build");
const server = createServer((req, res) => {
  res.writeHead(200, { "Content-Type": "text/html", "Cache-Control": "no-store" });
  res.end(`<!doctype html><title>Keyboard fixture</title>
    <style>input{display:block;width:120px;height:30px;margin-bottom:15px}</style>
    <input id="secret" type="password"><input id="plain"><div id="blank" style="height:100px"></div>
    <script>
      window.focusState = () => ({
        path: location.pathname, activeElement: document.activeElement?.tagName,
        id: document.activeElement?.id, hasFocus: document.hasFocus(),
        visibility: document.visibilityState, click: window.lastClick
      });
      addEventListener("click", e => { window.lastClick = e.target.id }, true);
      addEventListener("pagehide", e => {
        sessionStorage.previous = JSON.stringify({ ...focusState(), persisted: e.persisted });
      });
    </script>`);
});
server.listen(0, "127.0.0.1");
await once(server, "listening");
const base = `http://127.0.0.1:${server.address().port}`;
const traceFile = "secure-input.trace";

function counts(events) {
  let acquire = 0, release = 0;
  for (const event of events) {
    if (event === "+") acquire++;
    else if (event === "-") release++;
    else assert.fail("invalid secure input trace");
    assert.ok(release <= acquire, `release without acquire in ${events}`);
  }
  return { acquire, release, held: acquire - release };
}

async function run(name) {
  const secondWindow = ["window", "sheet"].includes(name);
  const app = await launch(binary, {
    probe: true, onboarded: true, files: { [traceFile]: "" },
    session: session({
      profiles: ["Personal", "Work"],
      windows: secondWindow ? [{ id: "w1" }, { id: "w2" }] : [{}],
      tabs: [
        { id: "a", url: base + "/a" }, { id: "b", url: base + "/b" },
        { id: "c", profileId: "work", url: base + "/c" },
        ...(secondWindow ? [{ id: "d", windowId: "w2", url: base + "/d" }] : []),
      ],
      settings: { warnBeforeClosingWindow: name === "sheet", warnBeforeQuitting: false, tabLayout: "sidebar",
        addressBar: "toolbar", commandBarPlacement: "field" },
    }),
  });
  const connections = [];
  const trace = () => readFileSync(join(app.data, traceFile), "utf8");
  const probe = (command, action, args = {}) => app.probe(command, { action, windowId: "w1", ...args });
  const layout = (action, args) => probe("layout.fixture", action, args);
  const sidebar = (action, args) => probe("sidebar.groupFixture", action, args);
  const drive = (action, args) => probe("driver.b", action, args);
  const clickAt = (x, y) => app.probe("input.click", { windowId: "w1", x, y }).then(result => assert.ok(result.delivered));
  const clickCenter = ([x, y, width, height]) => clickAt(x + width / 2, y + height / 2);
  const activate = tabId => probe("page.driver", "activate", { tabId });
  let lastWindow;
  const windowIs = (accept, windowId = "w1") => until("window " + windowId, async () => {
    const snapshot = await app.snapshot({ windowId }, { timeout: 3000 }).catch(error => {
      if (!["notReady", "windowGone"].includes(error.code)) throw error;
    });
    if (!snapshot?.consistent) return false;
    const w = snapshot.windows.find(w => w.id === windowId);
    if (!w) return false;
    lastWindow = { windowId, key: w.key, selected: w.selectedTabId, panel: w.panelOpen,
      open: w.omnibox?.open, focused: w.omnibox?.focused, field: w.focusedURL?.field, responder: w.firstResponder };
    return accept(w);
  });
  const until = async (label, check) => {
    const deadline = Date.now() + 15000;
    do {
      assert.ok(app.alive, "hidden instance exited");
      const result = await check();
      if (result) return result;
      await sleep(60);
    } while (Date.now() < deadline);
    assert.fail(`timed out waiting for ${label}, trace=${trace()}`);
  };
  const page = async path => {
    const connection = await app.page(t => t.url === base + path);
    connections.push(connection);
    await until(path, () => connection.eval("document.readyState === 'complete' && !!document.querySelector('#secret')"));
    return connection;
  };
  const record = async (connection, action) => {
    const state = await connection.eval("focusState()", { timeout: 2000 });
    console.log(`FOCUS ${name} ${action} trace=${trace()} ${JSON.stringify(state)}`);
    return state;
  };
  const report = async action => {
    for (const connection of connections) {
      if (connection.closed) {
        console.log(`FOCUS ${name} ${action} target closed`);
        continue;
      }
      await record(connection, action).catch(error => console.log(`FOCUS ${name} ${action} unavailable: ${error.message}`));
    }
  };
  const balanced = async () => {
    await until("release", () => counts(trace()).held === 0);
    await sleep(300);
    assert.ok(app.alive);
    assert.equal(counts(trace()).held, 0, trace());
  };
  let start;
  const begin = () => {
    const before = trace();
    start = before.length;
    assert.equal(counts(before).held, 0, "already held before focus");
  };
  const held = (end) => assert.ok(counts(trace().slice(start, end)).held > 0, `no outstanding acquisition during focus, trace=${trace()}`);
  let sheet;
  try {
    await windowIs(w => w.shell?.contract && w.selectedTabId === "a");
    if (name.startsWith("native-")) {
      const settings = settingsProbe(app);
      if (name.endsWith("sheet")) {
        await settings.open("general");
        await until("Settings", async () => (await settings.ui("state")).visible);
      }
      begin();
      const result = await settings.ui("secureFieldProbe", name);
      assert.ok(result.focused && result.editing && result.isKey, `native editor did not take focus: ${result.responder}`);
      assert.ok(result.traceOffset >= start && result.traceOffset <= trace().length);
      held(result.traceOffset);
    } else {
      if (secondWindow) {
        await windowIs(w => w.visible, "w2");
        await drive("focusWindow");
      }
      await windowIs(w => w.key);
      let tabId = "a";
      if (name === "split") {
        assert.ok((await drive("splitTabs", { ids: ["a", "b"] })).id);
        await activate("a");
        await until("both panes", async () => {
          const panes = (await layout("describe")).layout?.panes;
          return panes?.a && panes.b;
        });
      }
      if (name === "peek-close") {
        tabId = (await layout("openPeek", { tabId, url: base + "/peek" })).id;
        assert.ok(tabId);
      }
      if (name === "sheet") assert.equal((await sidebar("enableSheets")).enabled, true);
      const source = await page(name === "peek-close" ? "/peek" : "/a");
      await until("page responder", async () => (await layout("focusPage", { tabId })).focused);
      await until("document focus", () => source.eval("document.hasFocus()"));
      await record(source, "page");
      const click = async id => {
        const [x, y] = await source.eval(`(() => { const r = document.getElementById('${id}').getBoundingClientRect(); return [r.x+r.width/2,r.y+r.height/2] })()`);
        for (const type of ["mousePressed", "mouseReleased"]) await source.send("Input.dispatchMouseEvent", { type, x, y, button: "left", clickCount: 1 });
      };
      const passwordFocused = () => source.eval("document.hasFocus() && document.activeElement.id === 'secret'");
      begin();
      if (name === "sleep") await source.eval("document.getElementById('secret').focus()");
      else await click("secret");
      await until("password focus", passwordFocused);
      await until("secure input acquire", () => counts(trace()).held > 0);
      await sleep(150);
      assert.ok(await passwordFocused());
      held();
      await record(source, "password");
      switch (name) {
        case "blank":
        case "plain":
          await click(name);
          assert.equal((await record(source, "click")).click, name);
          await until(name, () => source.eval(name === "blank" ? "document.activeElement === document.body" : "document.activeElement.id === 'plain'"));
          assert.ok((await record(source, "settled")).hasFocus);
          break;
        case "sidebar": {
          const { frame } = await app.probe("sidebar.row", { windowId: "w1", id: "b" });
          const x = Math.round(frame.x + Math.min(frame.width / 2, 60));
          const y = Math.round(frame.y + frame.height / 2);
          await clickAt(x, y + 150);
          await sleep(150);
          await record(source, "sidebar-space");
          if (await passwordFocused()) held();
          else await balanced();
          await clickAt(x, y);
          await windowIs(w => w.selectedTabId === "b");
          break;
        }
        case "sidebar-editor":
          assert.ok((await sidebar("beginRename", { kind: "tab", id: "a" })).accepted);
          await until("rename", async () => (await sidebar("editing")).id === "a" && !await passwordFocused());
          break;
        case "command": {
          const key = await app.probe("input.key", { windowId: "w1", key: "l", keyCode: 37, modifiers: ["command"], send: true });
          assert.equal(key.handledBy, "sent");
          await until("page gave up the keyboard", async () => !(await record(source, "command-bar")).hasFocus);
          break;
        }
        case "tab":
        case "sleep":
        case "split":
          if (name === "split") {
            const other = await page("/b");
            await windowIs(w => w.selectedTabId === "a" && w.split?.leaves?.b);
            const { card, split } = await drive("shellGeometry");
            const [x, y, width, height] = split.panes.b;
            const click = await drive("windowClick", {
              x: Math.round(card[0] + x + width / 2), y: Math.round(card[1] + y + height * 0.6),
            });
            assert.match(String(click.hit), /RenderWidgetHostViewCocoa|WebContentsViewCocoa/);
            await report("pane-click");
            await until("other pane focused", () => other.eval("document.hasFocus()"));
            assert.equal(await source.eval("document.visibilityState"), "visible");
          } else await activate("b");
          await windowIs(w => w.selectedTabId === "b");
          if (name === "sleep") {
            await balanced();
            assert.equal((await record(source, "background")).hasFocus, false);
            const reasons = () => drive("fixturePage", { tabId, method: "reasonsNotToSleep", arguments: [] });
            console.log("SLEEP attached", (await reasons()).value);
            source.close();
            await until("DevTools detach", () => source.closed);
            let blockers;
            await until("discard eligibility", async () => {
              const { value } = await reasons();
              const facts = (await drive("sleepFixture", { operation: "facts", tabId })).value;
              const status = JSON.stringify({ reasons: value, known: facts.known, selected: facts.selected });
              if (status !== blockers) console.log("SLEEP", status);
              blockers = status;
              return facts.known && !facts.selected && value?.length === 0;
            });
            await until("discard", async () => (await drive("sleepFixture", { operation: "sleep", tabId })).value === true);
            await until("sleeping tab", async () => (await workspace(app)).live[tabId]?.discarded);
          }
          break;
        case "profile":
          await probe("settings.workspace", "switchProfile", { profileId: "work" });
          await windowIs(w => w.profileId === "work" && w.selectedTabId === "c");
          break;
        case "window":
          await drive("focusWindow", { windowId: "w2" });
          await windowIs(w => w.key, "w2");
          await windowIs(w => !w.key);
          break;
        case "app":
          assert.equal(await stripTools(app).act("w1", "fakeAppActive:0"), "0");
          await windowIs(w => !w.key);
          break;
        case "close":
          await probe("page.driver", "closeTab", { tabId });
          await windowIs(w => !w.tabIds.includes(tabId) && w.selectedTabId === "b");
          break;
        case "navigate": {
          const navigation = await source.send("Page.navigate", { url: base + "/next" });
          assert.ok(navigation.loaderId && !navigation.errorText, navigation.errorText);
          await until("replacement document", () => source.eval("location.pathname === '/next' && document.readyState === 'complete' && !!window.focusState")
            .catch(error => {
              if (!/context.*destroyed|Cannot find context/i.test(error.message)) throw error;
              return false;
            }));
          console.log("PAGEHIDE", await source.eval("sessionStorage.previous ?? 'not observed'"));
          const next = await record(source, "replacement");
          assert.equal(next.path, "/next");
          assert.equal(next.activeElement, "BODY");
          assert.equal(next.hasFocus, true);
          break;
        }
        case "peek-open": {
          const peek = (await layout("openPeek", { tabId, url: base + "/peek" })).id;
          assert.ok(peek);
          const other = await page("/peek");
          const rect = await until("Peek placement", async () => {
            const { slot } = await probe("peek.fixture", "sample");
            return slot?.tabId === peek && slot.slot && slot.page;
          });
          await clickCenter(rect);
          await until("Peek focused", () => other.eval("document.hasFocus()"));
          break;
        }
        case "peek-close":
          assert.ok((await drive("peekAction", { tabId, operation: "dismiss" })).ok);
          await until("Peek gone", async () => !(await workspace(app)).tabs[tabId]);
          break;
        case "crash":
          await source.send("Page.crash", {}, { timeout: 2000 }).catch(() => {});
          await windowIs(w => w.overlays?.some(o => o.tabId === tabId && o.kind === "sadTab" && o.visible && o.mode === "crashed"));
          break;
        case "sheet":
          await sidebar("windowMenu");
          sheet = await until("close sheet", async () => (await sidebar("sheet")).sheetWindow);
          break;
        default:
          assert.fail(name);
      }
      await report("after");
    }
    await balanced();
    const { acquire, release } = counts(trace().slice(start));
    assert.ok(acquire > 0 && acquire === release);
    console.log(`PASS ${name} acquire=${acquire} release=${release}`);
  } catch (error) {
    console.error(`FAIL ${name} trace=${trace()} data=${app.data}`, lastWindow);
    await report("failure");
    throw error;
  } finally {
    for (const connection of connections) connection.close();
    try {
      if (sheet) await sidebar("escape", { sheetWindow: sheet });
      if (name === "app" && app.alive) await stripTools(app).act("w1", "fakeAppActive:1");
    } finally {
      assert.ok(quitEnded(await app.quit()));
    }
  }
}

try {
  for (const name of ["blank", "plain", "sidebar", "sidebar-editor", "command", "tab", "profile", "window", "app",
    "close", "sleep", "navigate", "split", "peek-open", "peek-close", "crash", "sheet",
    "native-window", "native-sheet", "native-swiftui-window", "native-swiftui-sheet"]) {
    try { await run(name); }
    catch (error) {
      console.error(name, error);
      process.exitCode = 1;
    }
  }
} finally {
  server.close();
}
