#!/usr/bin/env node
import assert from "node:assert/strict";
import { createCipheriv, createHmac, hkdfSync, randomBytes } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, readdirSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { launch, sleep } from "../../../scripts/lib/instance.mjs";
import { syncProbe, syncReady } from "./sync-probe.mjs";
import { base32, seedCommitted } from "./committed-join-fixture.mjs";

const [app, scratch, ...options] = process.argv.slice(2);
if (!app || !scratch) throw new Error("Usage: native-installation-recovery-e2e.mjs <Debug app> <fresh scratch directory> [boundary ...]");
const selected = options;
const pairingSteps = [
  "pairingInitialized", "pairingInitializationAcknowledged", "pairingCheckpointSealed",
  "pairing-binding-persisted", "pairing-applying", "pairingApplied", "pairingReceipt",
  "pairingReplicaSeed", "pairing-ready", "pairingReadyAcknowledged", "pairing-onboarding-completed",
];
const createSteps = ["installationIntent", "installationKey", "installationChain", "installationDocument"];
const stopSteps = ["stopIntent", "installationStopGeneration", "stopDocument", "installationKeyForgotten"];
const deleteSteps = ["beforeMarker", "afterMarker", "markerWritten", "removedChild", "beforeRmdir", "afterRmdir"];
const all = [...pairingSteps, ...createSteps, ...stopSteps, ...deleteSteps, "replacedDelete", "legacyPendingDelete", "legacyDeleteMarker", "installationRemoval", "stopDuringBootstrap"];
assert.ok(selected.every((step) => all.includes(step)), "known recovery boundaries");
const fixtureName = "Native recovery profile";
const extraProfile = "Native removal fixture";
const running = new Set();
mkdirSync(scratch, { recursive: true });

const file = (...segments) => resolve(...segments);
const doc = (data) => {
  const path = file(data, "sync.json");
  return existsSync(path) ? JSON.parse(readFileSync(path, "utf8")) : {};
};

const json = (path, value) => writeFileSync(path, JSON.stringify(value), { mode: 0o600 });
const marker = (data) => file(data, "sync-test-reached");
const sync = (instance) => syncProbe(instance).sync();
const ready = (instance) => syncReady(instance, async (sync) => Number.isInteger((await sync.ownership()).cycles));
async function until(label, predicate, instance, timeout = 35000) {
  const end = Date.now() + timeout;
  do {
    if (instance && !instance.alive) throw new Error(`${label}: process exited`);
    if (await predicate()) return;
    await sleep(150);
  } while (Date.now() < end);
  throw new Error(`${label}: deadline`);
}

function seedOlderChain(data, folder, step) {
  const key = randomBytes(32);
  const derive = (label) => hkdfSync("sha256", key, "netnyahoo-sync/v1", label, 32);
  const nameKey = Buffer.from(derive("name-key"));
  const tagFor = (label) => base32(createHmac("sha256", nameKey).update(label).digest().subarray(0, 16));
  const tag = tagFor("chain");
  const scope = tagFor("scope/app");
  const device = base32(randomBytes(16));
  const record = base32(randomBytes(16));
  const contents = Buffer.from(JSON.stringify({ v: 1, kind: "log", device, seq: 1, at: 1, ops: [] }));
  const plain = Buffer.alloc(Math.ceil((4 + contents.length) / 1024) * 1024);
  plain.writeUInt32BE(contents.length);
  contents.copy(plain, 4);
  const nonce = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", Buffer.from(derive("file-key")), nonce);
  cipher.setAAD(Buffer.from(`NNS1${tag}/${scope}/${record}`));
  const ciphertext = Buffer.concat([Buffer.from("NNS1"), nonce, cipher.update(plain), cipher.final(), cipher.getAuthTag()]);
  const chain = file(folder, tag);
  const batch = file(chain, scope, record + ".nns");
  mkdirSync(file(chain, scope), { recursive: true });
  mkdirSync(data, { recursive: true, mode: 0o700 });
  writeFileSync(file(data, ".solara-probe-scratch"), "", { flag: "wx", mode: 0o600 });
  writeFileSync(batch, ciphertext, { mode: 0o600 });
  writeFileSync(file(data, `sync-key-${device}`), key, { mode: 0o600 });
  const pendingStop = { device, folder, deleteData: true, chainIdentity: "old-filesystem-stamp" };
  const stopped = { v: 1, enabled: false, deviceId: null, folder, stopGeneration: 1, pendingStop };
  if (step === "legacyPendingDelete") {
    json(file(data, "sync.json"), stopped);
  } else {
    json(file(data, "sync.json"), { v: 1, enabled: true, deviceId: device, folder, stopGeneration: 0 });
    json(file(data, "sync-lifecycle.json"), { kind: "stop", device, stopGeneration: 1, deleteData: true, after: stopped });
  }
  return { chain, batch, ciphertext, device };
}

async function start(data, folder, boundary = null, wait = true) {
  const instance = await launch(resolve(app), {
    data, keepData: true, onboarded: !existsSync(file(data, "onboarding.json")), ready: false, probe: true,
    env: { SOLARA_SYNC_DEFAULT_FOLDER: folder, SOLARA_SYNC_TEST_BOUNDARY: boundary, SOLARA_TEST_REAUTH: "granted" },
  });
  running.add(instance);
  if (wait) await ready(instance);
  return instance;
}
async function quit(instance) {
  await instance.quit({ timeout: 12000 });
  running.delete(instance);
}

function arm(data) {
  rmSync(marker(data), { force: true });
  mkdirSync(data, { recursive: true });
  writeFileSync(file(data, "sync-test-arm"), "");
}

async function assertMarkedPublication(instance, device, key, tombstone = false) {
  const { files } = await syncProbe(instance).evidence("app");
  const matches = files.filter((batch) => batch.device === device &&
    batch.operations.some((op) => op.key === key && op.deleted === tombstone));
  assert.ok(matches.length > 0, "the expected app record was published");
  assert.ok(matches.every((batch) => batch.publication === 1), "native app publications carry the stable takeover marker");
}

async function crash(instance, data, boundary) {
  await until(boundary, () => existsSync(marker(data)) && readFileSync(marker(data), "utf8") === boundary,
    instance, 35000);
  instance.kill("SIGKILL");
  await until("killed instance exits", () => !instance.alive, null, 8000);
  await quit(instance);
}

async function prepareTrusted(data, folder) {
  mkdirSync(folder, { recursive: true });
  const trusted = await start(data, folder);
  const driver = syncProbe(trusted);
  await driver.drive("rename", { name: fixtureName });
  const { id } = await driver.run("createProfile", { name: extraProfile });
  assert.ok(id);
  const accounting = file(data, "Application Support/sync-pairing/accounting.json");
  await until("trusted app restores pairing accounting before enabling sync", () => existsSync(accounting), trusted);
  await until("trusted app enables sync", async () => {
    const result = await driver.create();
    if (result.ok) return true;
    assert.equal(result.error, "Sync storage is unavailable.");
    return false;
  }, trusted);
  await sync(trusted);
  await until("trusted app publishes its default profile", () => doc(data).profiles?.default?.syncId
    && syncProbe(trusted).state().then((state) => state.status === "updated"), trusted);
  const installation = doc(data);
  await assertMarkedPublication(trusted, installation.deviceId, `prof:${installation.profiles.default.syncId}`);
  return trusted;
}

const create = async (instance) => (await syncProbe(instance).create()).ok;
const stop = (instance, deleteData = false) => syncProbe(instance).run("stop", { deleteData });

async function paired(instance, data, device) {
  await until("the committed join reaches ready", async () => {
    const current = doc(data);
    if (!["ready", "onboarding-completed"].includes(current.bootstrap?.phase)) return false;
    await sync(instance);
    const profile = await profileName(instance);
    const state = await syncProbe(instance).state();
    return state.status === "updated" && profile === fixtureName;
  }, instance);
  assert.ok(doc(data).deviceId === device, "restart preserves the admitted device");
  assert.equal((await instance.probe("storeUnavailable.state")).reactNativeStarted, false, "JS bootstrap never ran");
  await assertMarkedPublication(instance, device, `dev:${device}`);
  const receiptDir = file(data, "Application Support/sync-pairing");
  const receipts = readdirSync(receiptDir).filter((name) => name.startsWith("host-receipt-")).sort();
  assert.ok(receipts.length > 0, "required writes have durable receipts");
  return receipts;
}

async function profileName(instance) {
  return (await syncProbe(instance).drive("state")).profileName;
}

try {
  for (const step of selected.length ? selected : all) {
    const root = resolve(scratch, step);
    const data = file(root, "data");
    const folder = file(root, "remote");
    const trustedData = file(root, "trusted");
    if (pairingSteps.includes(step) || step === "stopDuringBootstrap" || step === "installationRemoval") {
      const trusted = await prepareTrusted(trustedData, folder);
      await quit(trusted);
      mkdirSync(data, { recursive: true, mode: 0o700 });
      writeFileSync(file(data, ".solara-probe-scratch"), "", { flag: "wx", mode: 0o600 });
      const device = seedCommitted(data, folder, trustedData);
      if (step === "stopDuringBootstrap") {
        const boundary = "pairing-binding-persisted";
        arm(data);
        const interrupted = await start(data, folder, boundary, false);
        await crash(interrupted, data, boundary);
        const binding = doc(data).bootstrap;
        assert.equal(binding.phase, "binding-persisted");
        const namespace = `sync-pairing-${doc(data).joinTransaction}-`;
        const state = file(data, namespace + "sync-state.nns");
        const part = file(data, namespace + "sync-checkpoint-part-" + "a".repeat(26) + ".nns");
        const unrelated = file(data, "sync-checkpoint-part-" + "b".repeat(26) + ".nns");
        for (const path of [state, part, unrelated]) writeFileSync(path, "synthetic checkpoint");
        const offline = file(root, "offline");
        renameSync(folder, offline);
        const joining = await start(data, folder);
        assert.deepEqual(await stop(joining, true), { ok: true, result: "deletionRefusedDuringPairing" });
        const stopped = doc(data);
        assert.equal(stopped.syncDeleteNotices, undefined);
        assert.equal(stopped.bootstrap?.phase, "stopped");
        assert.ok(stopped.stopGeneration > binding.generation);
        await until("the pairing checkpoint is cleared", () => !existsSync(state) && !existsSync(part), joining);
        assert.equal(existsSync(unrelated), true);
        await quit(joining);
        renameSync(offline, folder);
        const restarted = await start(data, folder);
        await sync(restarted);
        assert.equal(doc(data).enabled, false);
        assert.equal(doc(data).stopGeneration, stopped.stopGeneration);
        assert.equal(doc(data).bootstrap?.checkpoint, undefined);
        assert.equal(readdirSync(file(data, "Application Support/sync-pairing")).some((name) => name.startsWith("host-receipt-")), false);
        assert.notEqual(await profileName(restarted), fixtureName);
        await quit(restarted);
      } else {
        arm(data);
        const joining = await start(data, folder, step, false);
        let removed;
        if (step === "installationRemoval") {
          await ready(joining);
          await paired(joining, data, device);
          const driver = syncProbe(joining);
          await until("the native replica is idle", () => driver.ownership().then((state) => !state.inFlight), joining);
          const row = (await driver.state()).remoteProfiles.find(({ name }) => name === extraProfile);
          removed = row && { id: row.syncId, token: row.removal.token };
          assert.ok(removed?.id);
          void driver.run("removeProfile", removed).catch(() => {});
        } else if (step === "pairing-onboarding-completed") {
          await ready(joining);
          await paired(joining, data, device);
          void syncProbe(joining).run("completePairing").catch(() => {});
        }
        await crash(joining, data, step);
        const restarted = await start(data, folder);
        const receipts = await paired(restarted, data, device);
        if (removed) {
          await until("retiring the remote profile completes", async () =>
            !(await syncProbe(restarted).state()).remoteProfiles.some(({ name }) => name === extraProfile), restarted);
          await assertMarkedPublication(restarted, device, `prof:${removed.id}`, true);
        }
        if (step === "pairing-onboarding-completed") assert.equal(doc(data).bootstrap?.phase, "onboarding-completed");
        assert.deepEqual(await paired(restarted, data, device), receipts, "another cycle does not create extra receipts");
        await quit(restarted);
      }
    } else if (step === "legacyPendingDelete" || step === "legacyDeleteMarker") {
      const { chain, batch, ciphertext, device } = seedOlderChain(data, folder, step);
      const restarted = await start(data, folder);
      const driver = syncProbe(restarted);
      await until("the old request becomes a notice", async () =>
        (await driver.state()).syncDeleteNotices?.length === 1, restarted);
      const [{ id }] = (await driver.state()).syncDeleteNotices;
      assert.equal(doc(data).enabled, false);
      assert.equal(existsSync(chain), true);
      assert.equal((await driver.run("retryDelete", { id })).ok, false);
      assert.deepEqual(readFileSync(batch), ciphertext);
      assert.equal(existsSync(file(chain, ".chain-id")), false);
      assert.equal(existsSync(file(data, `sync-chain-${device}.json`)), false);
      assert.match((await driver.state()).syncDeleteNotices[0].error, /couldn’t verify/);
      assert.equal((await driver.run("dismissDelete", { id })).ok, true);
      assert.deepEqual((await driver.state()).syncDeleteNotices, []);
      await quit(restarted);
    } else if (deleteSteps.includes(step) || step === "replacedDelete") {
      const boundary = step === "replacedDelete" ? "beforeMarker" : step;
      mkdirSync(folder, { recursive: true });
      const owner = await start(data, folder, boundary);
      assert.equal(await create(owner), true);
      await sync(owner);
      const device = doc(data).deviceId;
      const [tag] = readdirSync(folder).filter((name) => /^[a-z2-7]{26}$/.test(name));
      assert.ok(tag);
      arm(data);
      void stop(owner, true).catch(() => {});
      await crash(owner, data, boundary);
      const visible = file(folder, tag);
      const [retiredName] = readdirSync(folder).filter((name) => name.startsWith(".deleted-" + tag + "-") && !name.endsWith(".marker"));
      const retired = retiredName && file(folder, retiredName);
      if (step === "replacedDelete") {
        const previous = readFileSync(file(visible, ".chain-id"), "utf8");
        writeFileSync(file(visible, ".chain-id"), previous === "a".repeat(26) ? "b".repeat(26) : "a".repeat(26));
        writeFileSync(file(visible, "replacement"), "replacement contents");
      }
      const restarted = await start(data, folder);
      const driver = syncProbe(restarted);
      await until("an interrupted delete is visible in Settings", async () =>
        (await driver.state()).syncDeleteNotices?.length === 1, restarted);
      const [{ id }] = (await driver.state()).syncDeleteNotices;
      assert.equal(doc(data).enabled, false);
      assert.equal(existsSync(file(data, `sync-key-${device}`)), false);
      assert.equal(existsSync(visible), boundary === "beforeMarker");
      assert.equal(!!retired, boundary !== "beforeMarker" && boundary !== "afterRmdir");
      if (existsSync(visible)) assert.equal(existsSync(file(visible, ".sync-data-deleted")), false);
      if (boundary === "afterRmdir") assert.ok(readdirSync(folder).some((name) => name.endsWith(".complete.marker")));
      if (step === "replacedDelete") {
        assert.equal((await driver.run("retryDelete", { id })).ok, false);
        assert.match((await driver.state()).syncDeleteNotices[0].error, /different sync chain/);
        assert.equal(readFileSync(file(visible, "replacement"), "utf8"), "replacement contents");
      } else {
        assert.equal((await driver.run("retryDelete", { id })).ok, true);
        assert.equal(existsSync(visible) || !!retired && existsSync(retired), false);
        assert.deepEqual((await driver.state()).syncDeleteNotices, []);
      }
      await quit(restarted);
    } else {
      mkdirSync(folder, { recursive: true });
      const stopping = stopSteps.includes(step);
      const boundary = step === "stopIntent" ? "stopBeforeDocument" : step === "stopDocument" ? "installationDocument" : step;
      const owner = await start(data, folder, boundary);
      if (stopping) assert.equal(await create(owner), true);
      const original = doc(data).deviceId;
      arm(data);
      void (stopping ? stop(owner) : create(owner)).catch(() => {});
      await crash(owner, data, boundary);
      const restarted = await start(data, folder);
      await until("the local install record settles", () => {
        const intent = file(data, "sync-install.json");
        return !existsSync(intent) || readFileSync(intent, "utf8") === "";
      }, restarted);
      if (step === "stopIntent") {
        assert.equal(doc(data).enabled, true);
        assert.equal((await stop(restarted)).ok, true);
      }
      if (step === "installationIntent") {
        assert.equal(doc(data).enabled === true, false, "no key or chain exists before the first commit");
        assert.equal(await create(restarted), true);
      }
      if (stopping) {
        assert.equal(doc(data).enabled, false);
        assert.ok(doc(data).stopGeneration > 0);
        await until("the stopped key is gone", () => !existsSync(file(data, `sync-key-${original}`)), restarted);
      } else {
        assert.equal(doc(data).enabled, true);
        assert.equal(readdirSync(data).filter((name) => name.startsWith("sync-key-")).length, 1, "exactly one installed key");
        assert.equal(readdirSync(folder).filter((name) => /^[a-z2-7]{26}$/.test(name)).length, 1, "exactly one chain");
      }
      await quit(restarted);
    }
    console.log(`PASS ${step}: the installation and its durable evidence reconcile once`);
  }
} finally {
  for (const instance of running) await quit(instance);
}
