import assert from "node:assert/strict";
import { mkdirSync, renameSync, writeFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { launch, session } from "../../../scripts/lib/instance.mjs";

const [appPath, outputPath] = process.argv.slice(2);
if (!appPath || !outputPath) throw new Error("usage: node profile-dots-launch-test.mjs <Debug app> <scratch directory>");
const scratch = resolve(outputPath);
mkdirSync(scratch, { recursive: true });
const fixture = session({
  profiles: [{ id: "default", name: "Personal" }, { id: "p-work", name: "Work" }, { id: "p-third", name: "Third" }, { id: "p-fourth", name: "Fourth" }],
  windows: [{ id: "w-smoke", profileId: "p-work", activeTabIds: { "p-work": "t-work" } }],
  tabs: [{ id: "t-work", profileId: "p-work", url: "about:blank", title: "Work" }],
  settings: { warnBeforeClosingWindow: false, warnBeforeClosingLastTab: false, sleepInactiveTabs: false, sidebarIconsOnly: false },
});
const layout = process.env.SOLARA_NATIVE_WINDOW_LAYOUT ?? "1";
let instance;
try {
  instance = await launch(resolve(appPath), {
    data: join(scratch, "data"), fresh: true, session: fixture, onboarded: true,
    env: { SOLARA_NATIVE_WINDOW_LAYOUT: layout },
  });
  const windowId = "w-smoke";
  const { windows: [window] } = await instance.waitForSnapshot({
    windowId, fields: ["windows.shell", "windows.sidebarShell", "windows.profileId"],
  }, ({ windows }) => windows[0]?.sidebarShell?.chrome?.dots?.length === 4);
  const evidence = { shell: { nativeLayout: window.shell?.contract?.nativeLayout },
    column: window.sidebarShell, profileId: window.profileId };
  writeFileSync(join(scratch, "launch.json"), JSON.stringify(evidence, null, 2));
  assert.equal(evidence?.shell?.nativeLayout, layout === "1", "requested window layout");
  assert.equal(evidence?.profileId, "p-work", "restored second profile");
  const dots = evidence?.column?.chrome?.dots;
  assert.deepEqual(dots?.map((dot) => dot.id), fixture.profileOrder);
  for (const dot of dots) {
    assert.ok(Math.abs(dot.opacity - (dot.id === "p-work" ? 1 : 0.65)) < 1e-6, `${dot.id}: ${dot.opacity}`);
  }
  const { artifact } = await instance.probe("view.capture", { windowId });
  assert.match(artifact, /^\.solara-probe-window-[a-f0-9-]+\.png$/);
  renameSync(join(instance.data, artifact), join(scratch, "launch.png"));
  console.log(`PASS restored second-profile dots before any swipe (${scratch})`);
} finally {
  await instance?.quit();
}
