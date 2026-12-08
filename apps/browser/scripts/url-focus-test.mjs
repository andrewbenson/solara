import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, session } from "../../../scripts/lib/instance.mjs";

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

const windowId = "w1";
const tabId = "focus";
for (const [index, test] of cases.entries()) {
  await rep.check(test.name, async () => {
    const instance = await launch(app, {
      data: join(scratch, `case-${index}`), fresh: true, onboarded: true,
      switches: "--host-resolver-rules=MAP url-focus.test ~NOTFOUND",
      session: session({
        windows: [{ id: windowId, activeTabIds: { default: tabId } }],
        tabs: [{ id: tabId, url: test.url }],
        settings: { appearance: test.appearance, addressBar: "toolbar", commandBarPlacement: "field", showFullUrl: false },
      }),
    });
    const press = (key, keyCode, options) =>
      instance.probe("input.key", { windowId, key, keyCode, modifiers: [], ...options });
    const untilWindow = async (accept) => {
      const snapshot = await instance.waitForSnapshot({
        windowId, fields: ["windows.panelOpen", "windows.focusedURL", "windows.firstResponder", "windows.omnibox", "windows.toolbarHosts"],
      }, ({ windows }) => windows[0] && accept(windows[0]), { timeout: 8000 });
      return snapshot.windows[0];
    };
    try {
      const host = new URL(test.url).hostname;
      const rest = await untilWindow((window) =>
        !window.panelOpen && !window.focusedURL && window.toolbarHosts.some((bar) => bar.tabId === tabId && bar.urlHost === host));
      const { handledBy } = await press("l", 37, { modifiers: ["command"], focus: "page" });
      assert.ok(["menu", "window"].includes(handledBy), `⌘L was handled by ${handledBy}`);
      const readEditor = (start, end) => untilWindow((window) =>
        window.panelOpen && window.omnibox?.source === "anchor" && window.omnibox.focused &&
        window.focusedURL?.field === "url" && window.focusedURL.value === test.url &&
        window.focusedURL.selection.start === start && window.focusedURL.selection.end === end);
      const opened = await readEditor(0, test.url.length);
      await press("\uf703", 124, { responder: true });
      const right = await readEditor(test.url.length, test.url.length);
      await press("\uf702", 123, { responder: true });
      const left = await readEditor(test.url.length - 1, test.url.length - 1);
      await press("\u001b", 53, { responder: true });
      const closed = await untilWindow((window) => !window.panelOpen && !window.focusedURL);
      writeFileSync(join(scratch, `${index}-native.json`), JSON.stringify({ rest, opened, right, left, closed }, null, 2));
      return { value: opened.focusedURL.value, selection: opened.focusedURL.selection, right: right.focusedURL.selection.start, left: left.focusedURL.selection.start };
    } finally {
      await instance.quit();
    }
  });
}
process.exitCode = rep.summary() ? 0 : 1;
