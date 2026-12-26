#!/usr/bin/env node
import assert from "node:assert/strict";
import { launch, session, sleep } from "../../../scripts/lib/instance.mjs";

const [build] = process.argv.slice(2);
assert.ok(build, "usage: storage-pressure-check.mjs <Solara.app>");
const url = "chrome://quota-internals/";
const app = await launch(build, {
  onboarded: true,
  session: session({ tabs: [{ id: "pressure", url }] }),
});
try {
  const page = await app.page(url);
  try {
    const sent = await page.eval(`(async () => {
      if (document.readyState === "loading") {
        await new Promise(resolve => document.addEventListener("DOMContentLoaded", resolve, { once: true }));
      }
      const { QuotaInternalsBrowserProxy } = await import("./quota_internals_browser_proxy.js");
      const proxy = QuotaInternalsBrowserProxy.getInstance();
      if (!(await proxy.isSimulateStoragePressureAvailable()).available) return false;
      document.querySelector("#origin-to-test").value = "https://example.com";
      proxy.simulateStoragePressure();
      return (await proxy.isSimulateStoragePressureAvailable()).available;
    })()`);
    assert.ok(sent, "pressure simulation unavailable");
    await sleep(500);
    assert.equal(await page.eval("location.href"), url);
    assert.ok(await app.pageTarget(url));
    console.log("PASS  storage pressure leaves the hosted tab responsive");
  } finally {
    page.close();
  }
} finally {
  await app.quit().catch(() => app.kill());
}
