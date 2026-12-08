#!/usr/bin/env node
// The native Settings window, opened, closed and opened again, in a hidden instance: each window is key, has its
// toolbar (title and back/forward), and takes typing; a query typed before closing comes back selected, so the next key
// replaces it. Both opens go through the pre-built controller, as they do after launch.
//
//   node packages/settings/scripts/settings-reopen-test.mjs <Solara.app under apps/browser/build-*> [--keep-data]
import assert from "node:assert/strict";
import { settingsProbe } from "../../../scripts/lib/settings-probe.mjs";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { launch, reporter, sleep } from "../../../scripts/lib/instance.mjs";

const args = process.argv.slice(2);
const appArg = args.find((a) => !a.startsWith("--"));
if (!appArg || resolve(appArg).startsWith("/Applications/")) {
  console.error("usage: node settings-reopen-test.mjs <Solara.app under apps/browser/build-*> [--keep-data]");
  process.exit(2);
}
const keep = args.includes("--keep-data");
const scratch = mkdtempSync(join(tmpdir(), "ac-settings-reopen-"));
const data = join(scratch, "data");
const rep = reporter(join(scratch, "settings-reopen-test.log"), { name: "settings-reopen-test" });
let app = null;
const opened = async (driver) => {
  await driver.open("privacy");
  await sleep(1500);
  return driver.ui("state");
};

try {
  app = await launch(resolve(appArg), { data, onboarded: true });
  const driver = settingsProbe(app);
  await sleep(7000);

  await rep.check("the first window is key, has its toolbar and takes typing", async () => {
    const first = await opened(driver);
    assert.equal(first.key, true, "key");
    assert.ok(first.toolbarItems > 0, `toolbar items: ${first.toolbarItems}`);
    await driver.ui("focusSearch");
    await sleep(300);
    const typed = await driver.ui("type", "cookie");
    assert.equal(typed.query, "cookie", `first responder: ${typed.firstResponder}`);
    return typed.firstResponder;
  });

  await rep.check("a reopened window is key, has its toolbar, and the next key replaces the kept query", async () => {
    await driver.ui("close");
    await sleep(1000);
    assert.equal((await driver.ui("state")).window, false, "closed");
    const again = await opened(driver);
    assert.equal(again.key, true, "key");
    assert.ok(again.toolbarItems > 0, `toolbar items: ${again.toolbarItems}`);
    assert.equal(again.query, "cookie", "the kept query");
    const typed = await driver.ui("type", "x");
    assert.equal(typed.query, "x", `first responder: ${typed.firstResponder}`);
    return typed.firstResponder;
  });
} finally {
  await app?.quit();
  if (!keep) rmSync(data, { recursive: true, force: true });
  else rep.say(`data: ${data}`);
}
process.exit(rep.summary() ? 0 : 1);
