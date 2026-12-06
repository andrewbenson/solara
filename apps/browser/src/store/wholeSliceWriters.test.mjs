import assert from "node:assert/strict";
import { test } from "node:test";
import { registerHooks } from "node:module";

registerHooks({
  resolve(specifier, context, next) {
    if (context.parentURL?.endsWith("/pages/devDrivers.ts") && !["../../store/nativeStore", "@solara/store"].includes(specifier)) {
      return { url: `data:text/javascript,${encodeURIComponent("export const importModule = null, openImport = null, openSettings = null, useBookmarkDialog = null, useBookmarkEditor = null, useMeetingAlert = null, useCalendar = null, useEngineOffers = null, measureRow = null, setSidebarUi = null, useFolderPanel = null, useClearDataRequest = null, openInternalPage = null;")}`, shortCircuit: true };
    }
    return next(specifier, context);
  },
});

const sent = [];
globalThis.acTestNativeModules = {
  SolaraStoreAdapter: {
    status: () => ({ active: true }),
    dispatchCommand: (json) => {
      const command = JSON.parse(json);
      sent.push(command);
      return JSON.stringify({ rev: sent.length, result: command.name === "newTileFolder" ? "folder-native" : null });
    },
  },
};
const { setWindowLayout } = await import("../components/onboarding/state.ts");
const { pagesDrivers } = await import("../components/pages/devDrivers.ts");

test("onboarding sends only the requested native window layout", () => {
  setWindowLayout("w1", "top");
  assert.deepEqual(sent.splice(0), [{ name: "setWindowLayout", args: ["w1", "top"] }]);
});

test("the tile folder driver sends one native command", () => {
  assert.equal(pagesDrivers.tileFolders.make(["one", "two"]), "folder-native");
  assert.deepEqual(sent.splice(0), [{ name: "newTileFolder", args: [["one", "two"]] }]);
});
