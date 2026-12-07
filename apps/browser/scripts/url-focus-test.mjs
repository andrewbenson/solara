import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, sleep } from "../../../scripts/lib/instance.mjs";

const help = `Checks the native address field's focus and selection in the command panel.

  node apps/browser/scripts/url-focus-test.mjs <Debug Solara.app> [--keep DIR]

Opens the panel with ⌘L and checks the full address and selection against the native
field editor, then presses Right and Left to check the caret. Covers http, https,
long addresses, and light and dark appearance. Records native state snapshots.`;
const argv = process.argv.slice(2);
if (!argv.length || argv.includes("-h") || argv.includes("--help")) {
  console.log(help);
  process.exit(argv.length ? 0 : 2);
}
const app = resolve(argv[0]);
const keep = argv.indexOf("--keep");
assert.ok(keep < 0 || argv[keep + 1], "--keep requires a directory");
const scratch = keep < 0 ? mkdtempSync(join(tmpdir(), "ac-url-focus-")) : resolve(argv[keep + 1]);
mkdirSync(scratch, { recursive: true });
const rep = reporter(join(scratch, "url-focus-test.log"), { name: "url-focus-test" });

const long = `https://url-focus.test/${"segment/".repeat(14)}end?query=${"x".repeat(40)}`;
const cases = [
  { name: "https, light", url: "https://url-focus.test/dashboard", appearance: "light" },
  { name: "https, dark", url: "https://url-focus.test/dashboard", appearance: "dark" },
  { name: "http, light", url: "http://url-focus.test/a/b", appearance: "light" },
  { name: "long URL, light", url: long, appearance: "light" },
  { name: "long URL, dark", url: long, appearance: "dark" },
];

const instance = await launch(app, {
  data: join(scratch, "data"), fresh: true, onboarded: true, probe: true,
  switches: "--host-resolver-rules=MAP url-focus.test ~NOTFOUND",
});
const inApp = (body) => instance.eval(body, { timeout: 10000 });
async function untilWindow(windowId, accept) {
  const deadline = Date.now() + 8000;
  let last;
  while (Date.now() < deadline) {
    const state = await instance.snapshot({ windowId }, { timeout: Math.max(1, deadline - Date.now()) });
    last = state.windows.find((window) => window.id === windowId);
    if (state.consistent && last && accept(last)) return last;
    await sleep(80);
  }
  const { panelOpen, focusedURL, firstResponder, omnibox } = last ?? {};
  assert.fail(JSON.stringify({ windowId, panelOpen, focusedURL, firstResponder, frame: omnibox?.frame }));
}
const press = (windowId, key, keyCode, options) =>
  instance.probe("input.key", { windowId, key, keyCode, modifiers: [], ...options });

try {
  const windowId = await inApp("return Object.keys(ac.store.getState().windows)[0];");
  for (const [index, test] of cases.entries()) {
    await rep.check(test.name, async () => {
      const tabId = await inApp(`
        const store = ac.store.getState(), id = ${JSON.stringify(windowId)};
        store.closePanel(id);
        store.updateSettings({ appearance: ${JSON.stringify(test.appearance)}, addressBar: "toolbar", commandBarPlacement: "field", showFullUrl: false });
        return store.newTab(id, { url: ${JSON.stringify(test.url)} });
      `);
      const host = new URL(test.url).hostname;
      const rest = await untilWindow(windowId, (window) =>
        !window.panelOpen && !window.focusedURL && window.toolbarHosts.some((bar) => bar.tabId === tabId && bar.urlHost === host));
      const { handledBy } = await press(windowId, "l", 37, { modifiers: ["command"], focus: "page" });
      assert.ok(["menu", "window"].includes(handledBy), `⌘L was handled by ${handledBy}`);
      const readEditor = (start, end) => untilWindow(windowId, (window) =>
        window.panelOpen && window.omnibox?.source === "anchor" && window.omnibox.focused &&
        window.focusedURL?.field === "url" && window.focusedURL.value === test.url &&
        window.focusedURL.selection.start === start && window.focusedURL.selection.end === end);
      const opened = await readEditor(0, test.url.length);
      await press(windowId, "\uf703", 124, { responder: true });
      const right = await readEditor(test.url.length, test.url.length);
      await press(windowId, "\uf702", 123, { responder: true });
      const left = await readEditor(test.url.length - 1, test.url.length - 1);
      await press(windowId, "\u001b", 53, { responder: true });
      const closed = await untilWindow(windowId, (window) => !window.panelOpen && !window.focusedURL);
      writeFileSync(join(scratch, `${index}-native.json`), JSON.stringify({ rest, opened, right, left, closed }, null, 2));
      return { value: opened.focusedURL.value, selection: opened.focusedURL.selection, right: right.focusedURL.selection.start, left: left.focusedURL.selection.start };
    });
  }
  process.exitCode = rep.summary() ? 0 : 1;
} finally {
  await instance.quit();
}
