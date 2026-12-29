import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync } from "node:fs";
import { join, resolve } from "node:path";
import { launch, session, sleep } from "../../../scripts/lib/instance.mjs";

const [app, output] = process.argv.slice(2);
if (!app || !output) throw new Error("usage: node profile-caption-restore-test.mjs <Debug app> <scratch>");
mkdirSync(output, { recursive: true });
const windowId = "w1";
let instance;

async function sample(stage, ready, inspect = () => {}, id = windowId) {
  let last;
  for (const end = Date.now() + 15000; Date.now() < end; await sleep(30)) {
    assert.ok(instance.alive, stage);
    try {
      last = await instance.probe("window.caption", { windowId: id }, { timeout: 1500 });
    } catch (error) {
      if (["notReady", "windowGone"].includes(error.code)) continue;
      throw error;
    }
    if (!last.layout) continue;
    inspect(last);
    if (ready(last)) {
      console.log(stage, last.profileName, last.trafficLights);
      return last;
    }
  }
  assert.fail(stage + JSON.stringify(last));
}

function clearsLights({ trafficLights, profileName }) {
  assert.ok(profileName?.[2] > 0 && profileName[3] > 0);
  assert.equal(trafficLights.length, 3);
  for (const { rect: [x, y, width, height], hidden } of trafficLights) {
    assert.ok(!hidden && width > 0 && height > 0);
    assert.ok(profileName[0] > x + width, JSON.stringify({ profileName, trafficLights }));
    assert.ok(profileName[1] < y + height && y < profileName[1] + profileName[3]);
  }
}

const windowed = s => s.layout.current && !s.layout.windowTransitioning && !s.layout.windowFullscreen && !s.savedFullscreen && s.profileName;
const full = s => s.layout.current && !s.layout.windowTransitioning && s.layout.windowFullscreen && s.savedFullscreen && s.profileName;
for (const tabLayout of ["sidebar", "top"]) {
  const data = join(mkdtempSync(join(resolve(output), tabLayout)), "data");
  const fixture = session({
    profiles: ["Personal", "Work"],
    windows: [{ id: windowId, profileId: "work", sidebarOpen: true }, { id: "w2", profileId: "default" }],
    tabs: [{ id: "a", url: "about:blank" }, { id: "b", windowId: "w2", url: "about:blank" }],
    settings: { tabLayout, addressBar: "toolbar", sidebarPosition: "left", sidebarIconsOnly: false, warnBeforeQuitting: false },
  });
  try {
    instance = await launch(app, { data, session: fixture, onboarded: true });
    clearsLights(await sample(tabLayout, windowed));
    await instance.probe("window.fullscreen", { windowId, enabled: true });
    const entered = await sample("saved", full);
    assert.equal(entered.profileName[0], tabLayout === "top" ? 17 : 15);
    assert.equal((await instance.quit()).how, "quit");
    instance = null;
    instance = await launch(app, { data, env: { SOLARA_FAKE_FULLSCREEN_MS: "1800" } });
    let pending = false;
    const restored = await sample("restored", full, s => {
      if (s.savedFullscreen && s.layout.windowTransitioning) pending = true;
      if (s.profileName) assert.equal(s.profileName[0], entered.profileName[0], "visible name moved during restore");
    });
    assert.ok(pending, "missed the delayed restore transition");
    assert.equal(restored.layout.topTabs, tabLayout === "top");
    assert.equal(restored.layout.profileId, "work");
    clearsLights(await sample("second window", windowed, undefined, "w2"));
    await instance.probe("window.fullscreen", { windowId, enabled: false });
    clearsLights(await sample("exit", windowed));
    await instance.probe("window.fullscreen", { windowId, phase: "willEnter" });
    const interrupted = await sample("interrupted", s => s.layout.windowTransitioning);
    await sleep(300);
    const repeated = await sample("unchanged", s => s.layout.windowTransitioning);
    clearsLights(interrupted);
    clearsLights(repeated);
    clearsLights(await sample("recovered", windowed));
    await instance.probe("window.fullscreen", { windowId, enabled: true });
    await instance.probe("window.fullscreen", { windowId, enabled: false });
  } finally {
    await instance?.quit();
    instance = null;
  }
}
