#!/usr/bin/env node
import assert from "node:assert/strict";
import { launch, sleep } from "../../../scripts/lib/instance.mjs";

const app = process.argv[2];
if (!app) throw new Error("usage: tpm-benchmark-check.mjs <Solara.app>");

async function observed(enabled) {
  const instance = await launch(app, {
    onboarded: true,
    env: { SOLARA_CHROMIUM_SWITCHES: enabled ? "--enable-features=SolaraTpmBenchmark" : "" },
  });
  try {
    const browser = await instance.browser();
    try {
      const query = "Crypto.KeyHardwareSupport.Mac";
      const deadline = Date.now() + 90000;
      for (;;) {
        const { histograms } = await browser.send("Browser.getHistograms", { query });
        if (histograms.some(({ name, count }) => name === query && count > 0)) return true;
        if (Date.now() >= deadline) return false;
        await sleep(2000);
      }
    } finally {
      browser.close();
    }
  } finally {
    await instance.quit();
  }
}

assert.equal(await observed(false), false, "the startup benchmark ran by default");
assert.equal(await observed(true), true, "no benchmark sample in the enabled control within 90 seconds");
