import assert from "node:assert/strict";
import { test } from "node:test";

const { useBrowser } = await import("../../test-fixtures/workspace/legacyWorkspace.ts");
const { startHistory, readSyncHistory } = await import("./history.ts");
const stub = await import("../test-native/index.ts");
const { emitHistoryMigrationEvaluated, historyMigrationTestState } = await import("../test-native/expo.ts");

const S = () => ({ ...useBrowser.getState(), ...readSyncHistory() });
const settle = async () => { for (let i = 0; i < 12; i++) await new Promise(setImmediate); };

test("the history bridge reflects a retired shared alias and the surviving engine without replaying its source", async () => {
  S().hydrate({});
  stub.docs.clear();
  stub.historyDbs.clear();
  const alias = S().createProfile({ name: "Shared alias", shareWith: "default" });
  const kept = "https://kept.test/";
  const removed = "https://removed.test/";
  const source = JSON.stringify({ history: { [alias]: [{ url: removed, lastVisit: 123 }], default: [{ url: kept, lastVisit: 124 }] } });
  stub.docs.set("history.json", source);
  stub.chromeVisit("", kept, "Keep", 124);
  stub.chromeVisit("", removed, "Remove", 123);
  historyMigrationTestState.status = () => ({ evaluated: [""], ready: [] });
  const stop = startHistory();
  try {
    await settle();
    assert.equal(S().historyReady.default, undefined);
    assert.deepEqual(S().history[alias].map((entry) => entry.url), [kept, removed]);

    S().removeHistory("default", [removed]);
    useBrowser.setState((state) => ({
      profiles: Object.fromEntries(Object.entries(state.profiles).filter(([id]) => id !== alias)),
      history: { default: state.history.default },
    }));
    historyMigrationTestState.status = () => ({ evaluated: [""], ready: [""] });
    emitHistoryMigrationEvaluated();
    await settle();

    assert.deepEqual(S().history.default.map((entry) => entry.url), [kept]);
    assert.equal(S().history[alias], undefined);
    assert.equal(S().historyReady.default, true);
    assert.equal(S().historyReady[alias], undefined);
    assert.equal(stub.chromeHistory("").has(removed), false);
    assert.equal(stub.docs.get("history.json"), source);
  } finally {
    stop();
    historyMigrationTestState.status = null;
  }
});
