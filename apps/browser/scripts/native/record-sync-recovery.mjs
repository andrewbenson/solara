import "../../../../native/SolaraKit/Scripts/legacy-bookmark-harness.mjs";
import assert from "node:assert/strict";
import { writeFileSync } from "node:fs";
import "../../test-fixtures/sync/redesign/switchOn.mjs";

const [output, ...extra] = process.argv.slice(2);
if (!output || extra.length) throw new Error("Pass one output JSON path");

const { reset, onAndSynced, native, launch, settle, S, files, appMac, shell } =
  await import("../../test-fixtures/sync/redesign/repros/guard-review5/harness.mjs");
const { sealedState } = await import("../../test-fixtures/sync/sealedState.mjs");

const now = 1_800_000_000_000;
let at = now;
Date.now = () => at;

reset();
await onAndSynced();
assert.equal(S().settings.appearance, "auto");
const other = appMac("set:");
other.store.set("set:appearance", { v: "light" });
await other.sync();

const read = native.read;
native.read = async (...args) => {
  const listing = await read(...args);
  if (args[1] !== "app") return listing;
  return { ...listing, pending: [...listing.pending, "stuck"], present: [...listing.present, "stuck"] };
};
const key = "set:appearance";
const initial = files().length;
const evidence = (latest) => ({
  appearance: S().settings.appearance,
  published: files().slice(latest).filter(({ file }) => file.device !== "appMac")
    .flatMap(({ file }) => (file.ops ?? []).filter(({ k }) => k === key).map(({ v }) => v.v)),
  unapplied: sealedState(shell.docs).app.unapplied.includes(key),
});

const relaunched = await launch();
relaunched.startSync();
await settle();
await relaunched.syncNow();
await settle();
const waiting = evidence(initial);
assert.deepEqual(waiting, { appearance: "auto", published: [], unapplied: true });

const next = files().length;
at += 120_000;
S().updateSettings({ appearance: "dark" });
await relaunched.syncNow();
await settle();
at = now + 600_001;
await relaunched.syncNow();
await settle();
const released = evidence(next);
assert.deepEqual(released, { appearance: "dark", published: ["dark"], unapplied: false });

writeFileSync(output, JSON.stringify({ now, resumeAt: at, peerValue: "light", waiting, released }, null, 2) + "\n");
