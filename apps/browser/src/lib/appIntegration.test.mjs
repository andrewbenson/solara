import assert from "node:assert/strict";
import { registerHooks } from "node:module";
import { after, test } from "node:test";

const appURL = new URL("./appIntegration.ts", import.meta.url).href;
const f = globalThis.appIntegrationTest = {
  state: {}, startup: [], help: [], cancelled: [],
};
const fake = (source) => ({ url: `data:text/javascript,${encodeURIComponent(source)}`, shortCircuit: true });
const sources = {
  "@solara/settings": `
    const f = globalThis.appIntegrationTest;
    export const hostedKinds = () => f.hostOff ? [] : ["onboarding"];
    export const cancelNativeOnboardingReplay = async (id) => { f.cancelled.push(id); };
    export const onAppIntegrationPresentation = (fn) => { f.presentation = fn; };
    export const startNativeAppStartup = async (options) => {
      f.options = options;
      return await new Promise((resolve) => { f.resolveStartup = resolve; });
    };
    export const completeNativeAppStartup = async () => { f.startup.push(["complete"]); };
  `,
  "../components/onboarding/state": `
    const f = globalThis.appIntegrationTest;
    export const startOnboarding = (id, step, requestId) => { if (f.startError) throw new Error("failed mount"); f.help.push(["onboarding", id, step, requestId]); };
    export const resumeOnboarding = (saved) => { f.startup.push(["resume", saved]); };
  `,
  "../components/onboarding/tour/state": `export const endToolTour = () => {}; export const startToolTour = async (id) => { globalThis.appIntegrationTest.help.push(["tool", id]); };`,
  "../store/browser": `export const useBrowser = { getState: () => globalThis.appIntegrationTest.state };`,
  "../store/model": `export const resolveWindowId = () => globalThis.appIntegrationTest.noWindow ? null : "w";`,
  "../store/nativeStore": `export const nativeSafeMode = () => true;`,
  "./persistLatch": `export const persistenceRefused = () => false;`,
  "./actions": `export const openUrls = (urls, id) => { globalThis.appIntegrationTest.help.push(["urls", urls, id]); };`,
};
const hooks = registerHooks({
  resolve(specifier, context, next) {
    if (context.parentURL === appURL && specifier in sources) return fake(sources[specifier]);
    return next(specifier, context);
  },
});
globalThis.__DEV__ = true;
const integration = await import("./appIntegration.ts");
after(() => { hooks.deregister(); delete globalThis.appIntegrationTest; delete globalThis.__DEV__; });

test("native launch guards and presentation report completion after onboarding", async () => {
  const startup = integration.startAppIntegrationPresentation();
  integration.startAppIntegrationPresentation();
  assert.equal("startAppIntegration" in integration, false);
  assert.deepEqual(f.options, { development: true, persistenceRefused: false, safeMode: true, hostedOnboarding: true });
  await Promise.resolve();
  assert.deepEqual(f.startup, []);
  f.resolveStartup({ onboarding: "resume", savedJSON: '{"startedAt":1,"step":"tabs"}' });
  await startup;
  assert.deepEqual(f.startup, [["resume", { startedAt: 1, step: "tabs" }], ["complete"]]);
});

test("native presentation retains onboarding, tour and unowned URL effects", () => {
  f.presentation({ action: "showOnboarding", windowId: "w", requestId: "replay-1" });
  f.presentation({ action: "toolTour", windowId: "w" });
  f.presentation({ action: "openURL", windowId: "w", url: "https://example.com" });
  assert.deepEqual(f.help, [["onboarding", "w", "intro", "replay-1"], ["tool", "w"], ["urls", ["https://example.com"], "w"]]);
});

for (const failure of ["hostOff", "noWindow", "startError"]) {
  test(`failed presentation clears its replay when ${failure}`, () => {
    const warn = console.warn;
    console.warn = () => {};
    f[failure] = true;
    try {
      f.presentation({ action: "showOnboarding", windowId: "w", requestId: failure });
      assert.equal(f.cancelled.at(-1), failure);
    } finally {
      f[failure] = false;
      console.warn = warn;
    }
  });
}
