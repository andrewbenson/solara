import assert from "node:assert/strict";
import { mkdirSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { launch, reporter, session, sleep } from "../../../scripts/lib/instance.mjs";

const [appArg, scratchArg] = process.argv.slice(2);
if (!appArg || !scratchArg || resolve(appArg).startsWith("/Applications/")) throw new Error("usage: node extension-search-refresh-test.mjs <Debug app> <scratch>");
const scratch = resolve(scratchArg);
mkdirSync(scratch, { recursive: true });
const rep = reporter(join(scratch, "extension-search-refresh.log"), { name: "extension-search-refresh" });
const manifest = {
  manifest_version: 3, name: "Row 3 Search", version: "1.0",
  chrome_settings_overrides: { search_provider: {
    name: "Row 3 Search", keyword: "row3", search_url: "https://example.test/search?q={searchTerms}",
    favicon_url: "https://example.test/favicon.ico", encoding: "UTF-8", is_default: false,
  } },
};
const retained = { profile: "work", extensionId: "retained", extensionName: "Retained", name: "Retained", keyword: "retained", url: "https://example.test/%s", isDefault: false };
let app;
let id;
const probe = (action) => app.probe("extension.searchFixture", { action });
const state = async () => (await probe("state")).rows ?? [];
const until = async (name, accept) => {
  const deadline = Date.now() + 8000;
  let last;
  while (Date.now() < deadline) {
    if (!app.alive) throw new Error(`${name}: app exited`);
    last = await state();
    if (accept(last)) return last;
    await sleep(80);
  }
  throw new Error(`${name}: timed out ${JSON.stringify(last)}`);
};
try {
  app = await launch(resolve(appArg), { data: join(scratch, "data"), fresh: true, onboarded: true, probe: true,
    session: session({ tabs: [{ id: "a", url: "about:blank" }], settings: { extensionSearchEngines: [retained] } }),
    ready: false });
  await app.waitForSnapshot({}, ({ windows }) => windows.length > 0);
  await until("other profile search fixture", (rows) => rows.some(({ extensionId }) => extensionId === "retained"));
  const directory = join(app.data, "extension");
  mkdirSync(directory);
  writeFileSync(join(directory, "manifest.json"), JSON.stringify(manifest));
  assert.equal((await app.probe("storeUnavailable.state")).reactNativeStarted, false);
  await rep.check("native-install-refresh", async () => {
    const installed = await probe("install");
    assert.ok(installed?.id && !installed.error, JSON.stringify(installed));
    id = installed.id;
    await probe("list");
    const rows = await until("native search engine", (rows) => rows.some((row) => row.extensionId === id));
    const row = rows.find((row) => row.extensionId === id);
    assert.equal(row.profile, "");
    assert.ok(row.url.includes("%s"));
    assert.deepEqual(rows.find((row) => row.profile === "work"), retained);
  });
  await rep.check("native-disable-and-enable", async () => {
    assert.ok(id, "install check must succeed");
    await probe("disable");
    await probe("list");
    await until("disabled search removed", (rows) => !rows.some((row) => row.extensionId === id));
    await probe("enable");
    await probe("list");
    await until("enabled search restored", (rows) => rows.some((row) => row.extensionId === id));
  });
  await rep.check("native-uninstall-keeps-other-profile", async () => {
    assert.ok(id, "install check must succeed");
    await probe("uninstall");
    await probe("list");
    const rows = await until("uninstalled search removed", (rows) => !rows.some((row) => row.extensionId === id));
    assert.deepEqual(rows.find((row) => row.profile === "work"), retained);
  });
} finally {
  if (app) {
    if (id) await probe("uninstall").catch(() => null);
    await app.quit();
  }
}
process.exitCode = rep.summary() ? 0 : 1;
