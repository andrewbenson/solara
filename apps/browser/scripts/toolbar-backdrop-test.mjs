import assert from "node:assert/strict";
import { copyFileSync, mkdirSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { join, resolve } from "node:path";
import { launch, session } from "../../../scripts/lib/instance.mjs";
import { windowFixture } from "../../../scripts/lib/window-fixture.mjs";

const [bundle, evidenceDir] = process.argv.slice(2);
if (!bundle || !evidenceDir || process.argv.length !== 4) {
  console.error("usage: node toolbar-backdrop-test.mjs <Debug app> <evidence dir>");
  process.exit(2);
}
const out = resolve(evidenceDir);
mkdirSync(out, { recursive: true });
const server = createServer((_req, res) => {
  res.writeHead(200, { "content-type": "text/html" });
  res.end('<title>Toolbar fixture</title><meta name="theme-color" content="#2471A3"><body style="background:#2471A3">Toolbar fixture</body>');
});
await new Promise((done) => server.listen(0, "127.0.0.1", done));
const url = `http://127.0.0.1:${server.address().port}/toolbar`;
let app;
const evidence = [];
try {
  app = await launch(resolve(bundle), {
    data: join(out, "data"), onboarded: true, probe: true, ready: false,
    session: session({
      windows: [{ id: "w1", frame: [100, 100, 1200, 800], activeTabIds: { default: "toolbar" } }],
      tabs: [{ id: "toolbar", url, title: "Toolbar fixture" }],
      settings: { extendWebsiteColor: true, hideToolbarWhileScrolling: false, warnBeforeClosingLastTab: false, warnBeforeClosingWindow: false },
    }),
  });
  const window = windowFixture(app, "w1");
  await window.until("toolbar fixture is selected", (state) => state.active === "toolbar");
  for (const appearance of ["light", "dark"]) {
    for (const developer of [false, true]) {
      await window.settings({ appearance, developerMode: { default: {
        on: developer ? ["127.0.0.1"] : [], off: developer ? [] : ["127.0.0.1"], reload: "reload",
      } } });
      assert.equal((await window.command("toolbarBackdrop", { tabId: "toolbar", dark: appearance === "dark" })).mounted, true);
      const name = `${appearance}-${developer ? "developer" : "tinted"}`;
      const state = await window.until(name, (value) => {
        const live = value.live.toolbar;
        const host = value.backdrops.find(({ tabId }) => tabId === "toolbar");
        return live?.themeColor?.toUpperCase() === "#2471A3" && host?.frame[2] > 0 &&
          host.frame[3] === 41 && !host.interceptsInput && host.hairline && Boolean(host.stripes) === developer &&
          (developer || host.background?.toUpperCase() === "#2471A3") && value;
      });
      const { artifact } = await app.probe("view.capture", { windowId: "w1" });
      const path = join(out, `${name}.png`);
      copyFileSync(join(app.data, artifact), path);
      evidence.push({ name, path, native: state.backdrops, projection: state.live.toolbar });
      console.log(`PASS ${name}: native passive backdrop captured`);
    }
  }
  const blank = await window.open();
  await window.until("blank tab is selected", (value) => value.active === blank);
  assert.equal((await window.command("toolbarBackdrop", { tabId: blank, dark: true })).mounted, true);
  await window.until("blank tab divider disappears", (value) =>
    value.backdrops.some((entry) => entry.tabId === blank) && value.backdrops.every((entry) => !entry.hairline));
  writeFileSync(join(out, "results.json"), JSON.stringify(evidence, null, 2));
} finally {
  if (app) await app.quit();
  server.closeAllConnections();
  await new Promise((done) => server.close(done));
}
