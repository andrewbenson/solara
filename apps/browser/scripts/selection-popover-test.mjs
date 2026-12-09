import { copyFileSync, mkdtempSync, rmSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";
import { searchPage } from "../../../scripts/lib/fixture-html.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg) {
  console.error(`usage: node selection-popover-test.mjs <Debug Solara.app> [--keep-data]

The native SelectionBarView over a local page with a local custom search engine, in the native pane overlay,
over a pooled page, and in Little Solara. A mouse selection brings
the bar up 6 above the word (below one near the top), centred and kept 8 inside the page. Every leg checks native
geometry, the search action, and in-process PNG snapshots with React Native off.`);
  process.exit(2);
}
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-selection-popover-"));
const rep = reporter(join(scratch, "selection-popover-test.log"), { name: "selection-popover-test" });

const server = createServer((req, res) => {
  res.writeHead(200, { "content-type": "text/html" });
  if (req.url.startsWith("/search")) return res.end(searchPage(req.url));
  res.end(`<!doctype html><title>WORDS</title><link rel="icon" href="data:,"><body style="margin:0;font:16px sans-serif">
<p style="position:absolute;left:10px;top:4px;margin:0"><span id="top" tabindex="0">topmost</span></p>
<p style="position:absolute;left:300px;top:300px;margin:0">some <span id="mid" tabindex="0">selectable</span> words</p></body>`);
});
await new Promise((r) => server.listen(0, "127.0.0.1", r));
const base = `http://127.0.0.1:${server.address().port}`;
const fixtureWith = (settings) => session({
  windows: [{ id: "w1", frame: [80, 80, 1280, 800], activeTabIds: { default: "a" } }],
  tabs: [{ id: "a", url: `${base}/words`, title: "WORDS" }],
  settings: { warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false, customSearchUrl: `${base}/search?q=%s`, searchEngine: "custom", ...settings },
});
const fixture = fixtureWith({ showSelectionSearch: true });

let app = null;
let page = null;
const windowId = "w1";
const browser = (state) => state.windows.find(({ id }) => id === windowId);
const visibleSelection = (state) => browser(state)?.overlays.find((overlay) =>
  overlay.kind === "selection" && overlay.tabId === "a" && overlay.visible && overlay.opacity === 1);
const nativeFrame = (frame) => frame && [frame.x, frame.y, frame.width, frame.height];
const loadedPage = () => app.waitForSnapshot({ windowId }, (state) =>
  state.tabs.some(({ id, title, url }) => id === "a" && title === "WORDS" && url === `${base}/words`), { timeout: 15000 });
const connectPage = async () => {
  const connection = await app.page((target) => target.url === `${base}/words`);
  try {
    const deadline = Date.now() + 10000;
    while (Date.now() < deadline) {
      if (await connection.eval('document.readyState === "complete" && !!document.getElementById("mid")')) return connection;
      await sleep(100);
    }
    throw new Error("the words document did not finish loading");
  } catch (error) {
    connection.close();
    throw error;
  }
};
const focusPage = () => app.probe("layout.fixture", { action: "focusPage", windowId, tabId: "a" });
const readFocus = async () => browser(await app.snapshot({ windowId, fields: ["windows.firstResponder"] }))?.firstResponder;
const waitForSelection = (accept = () => true) => app.waitForSnapshot({ windowId }, (state) => {
  const overlay = visibleSelection(state);
  return overlay && overlay.frame && overlay.controls[0]?.frame && accept(overlay);
});
const near = (a, b) => a && b && a.length === b.length && a.every((v, i) => Math.abs(v - b[i]) <= 0.5);
const centre = (f) => [Math.round(f[0] + f[2] / 2), Math.round(f[1] + f[3] / 2)];
const select = (id) => page.eval(`(() => {
  const opts = { bubbles: true, button: 0 };
  document.dispatchEvent(new MouseEvent("mousedown", opts));
  const range = document.createRange();
  range.selectNodeContents(document.getElementById(${JSON.stringify(id)}));
  getSelection().removeAllRanges();
  getSelection().addRange(range);
  document.dispatchEvent(new MouseEvent("mouseup", opts));
  const r = range.getBoundingClientRect();
  return [r.left, r.top, r.width, r.height];
})()`);
const got = {};

try {
  app = await launch(resolve(appArg), {
    data: join(scratch, "data-default"), fresh: true, session: fixtureWith({}), onboarded: true, probe: true,
  });
  await loadedPage();
  page = await connectPage();
  await rep.check("default-off", async () => {
    if ((await app.probe("workspace.commands", { action: "state" })).settings.showSelectionSearch !== false) throw new Error("showSelectionSearch is not off by default");
    await select("mid");
    await sleep(1500);
    const shown = Boolean(visibleSelection(await app.snapshot({ windowId })));
    if (shown) throw new Error("the Search bubble showed with the setting at its default");
    return { shown };
  });
  page.close();
  page = null;
  await app.quit();
  app = null;

  for (const tag of ["native", "prompts", "little"]) {
    app = await launch(resolve(appArg), {
      data: join(scratch, `data-${tag}`), fresh: true,
      session: tag === "little" ? { ...fixture, windows: fixture.windows.map((window) => ({ ...window, kind: "small", sidebarOpen: false })) } : fixture,
      onboarded: true, probe: true,
      env: tag === "prompts"
        ? { SOLARA_NATIVE_PAGES_POOL: "1", SOLARA_SHELL_PANES: "1", SOLARA_TAB_POOL: "1" } : {},
    });
    await loadedPage();
    page = await connectPage();

    for (const [id, above] of [["mid", true], ["top", false]]) {
      await rep.check(`${tag}-${id}`, async () => {
        if (!(await focusPage()).focused) throw new Error("the selection fixture page did not accept focus");
        await page.eval(`document.getElementById(${JSON.stringify(id)}).focus(); true`);
        const responderBefore = await readFocus();
        if (!responderBefore?.includes("RenderWidgetHostViewCocoa")) throw new Error(`page is not first responder: ${responderBefore}`);
        const word = await select(id);
        const overlay = visibleSelection(await waitForSelection((value) => value.above === above));
        const bar = nativeFrame(overlay.frame);
        const button = nativeFrame(overlay.controls[0].frame);
        const area = nativeFrame(overlay.area);
        const wordTop = area[1] + word[1];
        const wantY = above ? wordTop - 6 - 32 : wordTop + word[3] + 6;
        const wantX = area[0] + Math.max(8, Math.min(word[0] + word[2] / 2 - bar[2] / 2, area[2] - bar[2] - 8));
        if (Math.abs(bar[1] - wantY) > 0.5 || Math.abs(bar[0] - wantX) > 0.5) throw new Error(`bar ${bar} for word ${word} in ${area}`);
        const responderAfter = await readFocus();
        const focusedElement = await page.eval('document.activeElement.id');
        if (responderAfter !== responderBefore || focusedElement !== id) throw new Error(`selection presentation changed page focus: ${responderBefore} -> ${responderAfter}, element ${focusedElement}`);
        got[`${tag}-${id}`] = [bar, button];
        const { artifact } = await app.probe("view.capture", { windowId });
        copyFileSync(join(app.data, artifact), join(scratch, `${tag}-${id}.png`));
        await page.eval(`getSelection().removeAllRanges(); document.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, button: 0 })); document.dispatchEvent(new MouseEvent("mouseup", { bubbles: true, button: 0 })); true`);
        await sleep(300);
        return { bar, button, responderBefore, responderAfter, focusedElement };
      });
    }

    {
      await rep.check(`${tag}-search-click`, async () => {
        await select("mid");
        const overlay = visibleSelection(await waitForSelection());
        const [x, y] = centre(nativeFrame(overlay.controls[0].frame));
        await app.probe("input.click", { windowId, x, y, asKey: true });
        const snapshot = await app.waitForSnapshot({}, (state) =>
          state.tabs.some((tab) => tab.url.includes("/search?q=selectable") && tab.title === "RESULTS") &&
          !visibleSelection(state));
        const searched = snapshot.tabs.find((tab) => tab.title === "RESULTS").url;
        return { searched };
      });
    }
    page.close();
    page = null;
    await app.quit();
    app = null;
  }
  await rep.check("pooled and default native overlays use the same geometry", async () => {
    for (const id of ["mid", "top"]) {
      const [poolBar, poolButton] = got[`prompts-${id}`];
      const [nativeBar, nativeButton] = got[`native-${id}`];
      if (!near(poolBar, nativeBar) || !near(poolButton, nativeButton)) {
        throw new Error(`#${id}: pooled ${poolBar} / ${poolButton}, default ${nativeBar} / ${nativeButton}`);
      }
    }
    return got;
  });
} catch (e) {
  rep.record("run", { error: e });
} finally {
  page?.close();
  await app?.quit().catch(() => {});
  server.close();
  if (!keep && rep.disposable) rmSync(scratch, { recursive: true, force: true });
}
const failed = rep.results.filter((r) => !r.ok);
console.log(`${rep.results.length - failed.length}/${rep.results.length} passed${failed.length ? `; log ${rep.logFile}` : ""}`);
process.exit(failed.length ? 1 : 0);
