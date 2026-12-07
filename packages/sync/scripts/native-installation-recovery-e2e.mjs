#!/usr/bin/env node
import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, readdirSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { basename, resolve } from "node:path";
import { execFileSync } from "node:child_process";
import { evalWithArgs } from "../../../scripts/lib/evalArgs.mjs";
import { launch, sleep } from "../../../scripts/lib/instance.mjs";
import { listSyncFiles } from "./e2e-files.mjs";

const [app, scratch, ...options] = process.argv.slice(2);
if (!app || !scratch) throw new Error("Usage: native-installation-recovery-e2e.mjs <Debug app> <fresh scratch directory> [--stable-app=<Debug app run with SOLARA_NATIVE_SYNC=0>] [--pairing-stable] [--from-js] [--bundled] [boundary ...]");
const stableApp = options.find((option) => option.startsWith("--stable-app="))?.slice("--stable-app=".length);
const pairingStable = options.includes("--pairing-stable");
const fromJs = options.includes("--from-js");
const js = options.includes("--bundled") ? "none" : undefined;
const selected = options.filter((option) => !option.startsWith("--stable-app=") && !["--pairing-stable", "--bundled", "--from-js"].includes(option));
const jsPhases = ["committed"];
const pairingSteps = [
  "pairingInitialized", "pairingInitializationAcknowledged", "pairingCheckpointSealed",
  ...(pairingStable ? ["pairing-awaiting-profile"] : []),
  "pairing-binding-persisted", "pairing-applying", "pairingApplied", "pairingReceipt",
  "pairingReplicaSeed", "pairing-ready", "pairingReadyAcknowledged", "pairing-onboarding-completed",
];
const createSteps = ["installationIntent", "installationKey", "installationChain", "installationDocument"];
const stopSteps = ["stopIntent", "installationStopGeneration", "stopDocument", "installationKeyForgotten"];
const rollbackSteps = new Map([
  ["rollbackBeforeKey", "installationIntent"],
  ["rollbackAfterKey", "installationKey"],
  ["rollbackAfterStopGeneration", "installationStopGeneration"],
  ["rollbackAfterStopDocument", "installationDocument"],
]);
const all = [...pairingSteps, ...createSteps, ...stopSteps, "installationRemoval", "stopDuringBootstrap",
  ...(stableApp ? rollbackSteps.keys() : [])];
assert.ok(selected.every((step) => (fromJs ? jsPhases : all).includes(step)), "known recovery boundaries");
assert.ok(!fromJs || (!stableApp && !pairingStable), "--from-js runs one app: JS with SOLARA_NATIVE_SYNC=0, then Swift");
if (pairingStable) {
  assert.ok(stableApp, "--pairing-stable needs --stable-app");
  assert.equal(process.env.SOLARA_NATIVE_SYNC, undefined);
  const channel = (bundle) => execFileSync("/usr/libexec/PlistBuddy", ["-c", "Print :ACUpdateChannel",
    resolve(bundle, "Contents", "Info.plist")], { encoding: "utf8", timeout: 5000 }).trim();
  assert.equal(channel(app), "nightly");
  assert.equal(channel(stableApp), "stable");
  assert.ok(selected.every((step) => pairingSteps.includes(step)));
}
const fixtureName = "Native recovery profile";
const extraProfile = "Native removal fixture";
const running = new Set();
mkdirSync(scratch, { recursive: true });

const file = (data, name) => resolve(data, name);
const doc = (data) => {
  const path = file(data, "sync.json");
  return existsSync(path) ? JSON.parse(readFileSync(path, "utf8")) : {};
};

const json = (path, value) => writeFileSync(path, JSON.stringify(value), { mode: 0o600 });
const marker = (data) => file(data, "sync-test-reached");
const evaluate = (instance, body, timeout = 6000) => instance.eval(body, { timeout });
const sync = (instance) => evaluate(instance, "void acSync.syncNow(); return true");
const acReady = { timeout: 45000, test: 'return globalThis.acSync?.ownership().owner === "native"' };
const base32 = (data) => {
  const alphabet = "abcdefghijklmnopqrstuvwxyz234567";
  let bits = 0;
  let value = 0;
  let result = "";
  for (const byte of data) {
    value = (value << 8) | byte;
    bits += 8;
    while (bits >= 5) { bits -= 5; result += alphabet[(value >> bits) & 31]; }
  }
  return bits ? result + alphabet[(value << (5 - bits)) & 31] : result;
};

async function until(label, predicate, instance, timeout = 35000) {
  const end = Date.now() + timeout;
  do {
    if (instance && !instance.alive) throw new Error(`${label}: process exited`);
    if (await predicate()) return;
    await sleep(150);
  } while (Date.now() < end);
  throw new Error(`${label}: deadline`);
}

async function start(data, folder, boundary = null, ready = acReady, binary = app, nativeOverride = pairingStable ? null : "1") {
  const instance = await launch(resolve(binary), {
    data, keepData: true, onboarded: !existsSync(file(data, "onboarding.json")), ready, js,
    env: { SOLARA_NATIVE_SYNC: nativeOverride, SOLARA_SYNC_DEFAULT_FOLDER: folder,
      SOLARA_SYNC_TEST_BOUNDARY: boundary, SOLARA_TEST_REAUTH: "granted" },
  });
  running.add(instance);
  return instance;
}

async function quit(instance) {
  await instance.quit({ timeout: 12000 });
  running.delete(instance);
}

function arm(data) {
  rmSync(marker(data), { force: true });
  writeFileSync(file(data, "sync-test-arm"), "");
}

async function assertMarkedPublication(instance, device, key, tombstone = false, jsMayHavePublished = false) {
  const markers = await evaluate(instance, `return acSync.native.read(acSync.doc().folder, "app", []).then(({ files }) =>
    files.map(({ payload }) => JSON.parse(payload)).filter((batch) =>
      batch.device === ${JSON.stringify(device)} && batch.ops?.some((op) =>
        op.k === ${JSON.stringify(key)} && (op.v === null) === ${tombstone})).map((batch) => batch.publication ?? null));`);
  assert.ok(markers.length > 0, "the expected app record was published");
  if (!jsMayHavePublished) assert.ok(markers.every((marker) => marker === 1), "native app publications carry the stable takeover marker");
}

async function crash(instance, data, boundary) {
  await until(boundary, () => existsSync(marker(data)) && readFileSync(marker(data), "utf8") === boundary,
    instance, pairingStable ? 90000 : 35000);
  instance.kill("SIGKILL");
  await until("killed instance exits", () => !instance.alive, null, 8000);
  await quit(instance);
}

async function prepareTrusted(data, folder) {
  mkdirSync(folder, { recursive: true });
  const trusted = await start(data, folder);
  await evaluate(trusted, `const s = ac.store.getState(); s.updateProfile("default", { name: ${JSON.stringify(fixtureName)} }); s.createProfile({ name: ${JSON.stringify(extraProfile)} }); return true;`);
  assert.equal(await evaluate(trusted, `return acSync.turnOnSync(${JSON.stringify(folder)}).then((result) => result.ok === true)`, 20000), true);
  await sync(trusted);
  await until("trusted app publishes its default profile", () => doc(data).profiles?.default?.syncId
    && evaluate(trusted, 'return acSync.useSync.getState().status === "updated"'), trusted);
  const installation = doc(data);
  await assertMarkedPublication(trusted, installation.deviceId, `prof:${installation.profiles.default.syncId}`);
  return trusted;
}

async function publishWithoutDefault(trusted, folder) {
  return evaluate(trusted, `
    const folder = ${JSON.stringify(folder)};
    return acSync.native.pauseNativeSync(false).then(() => acSync.native.read(folder, "app", [])).then(({ files }) => {
      const batches = files.map(({ payload }) => JSON.parse(payload));
      const entry = batches.find(({ ops }) => ops?.some(({ k, v }) => k.startsWith("prof:") && v?.n === ${JSON.stringify(extraProfile)}));
      if (!entry) throw new Error("The trusted app has no secondary profile batch");
      const ops = entry.ops.filter(({ k, v }) => k.startsWith("prof:") && v?.n === ${JSON.stringify(extraProfile)});
      const synthetic = { ...entry, device: ${JSON.stringify(base32(randomBytes(16)))}, seq: 1, ops };
      return acSync.native.write(folder, "app", JSON.stringify(synthetic))
        .then((id) => ({ original: files.map(({ id }) => id), partial: id }));
    });`);
}

function withholdDefault(folder, root, publications) {
  const original = new Set(publications.original.map((id) => `${id}.nns`));
  const files = listSyncFiles(folder);
  const hidden = files.filter((path) => original.has(basename(path)));
  assert.equal(hidden.length, original.size);
  const partial = files.find((path) => basename(path) === `${publications.partial}.nns`);
  assert.ok(partial, "the partial app batch exists");
  const saved = file(root, "initial-app-files");
  mkdirSync(saved);
  for (const path of hidden) renameSync(path, file(saved, basename(path)));
  return () => {
    rmSync(partial);
    for (const path of hidden) renameSync(file(saved, basename(path)), path);
  };
}

function seedCommitted(data, folder, trusted) {
  const directory = file(data, "Application Support/sync-pairing");
  mkdirSync(directory, { recursive: true });
  const cid = readdirSync(folder).find((name) => /^[a-z2-7]{26}$/.test(name));
  assert.ok(cid, "the trusted chain exists");
  const stats = statSync(folder, { bigint: true });
  const transaction = randomBytes(32);
  const device = base32(randomBytes(16));
  const installation = {
    transaction: transaction.toString("base64"), cid, device,
    folderIdentity: Buffer.from(`${stats.dev}:${stats.ino}`).toString("base64"),
    generation: 1,
  };
  const decisionName = `installation-${base32(createHash("sha256").update(transaction).digest())}-1.json`;
  json(file(directory, decisionName), { installation, disposition: "admitted" });
  json(file(directory, "host-installation.json"), {
    version: 1, installation, folder, route: "onboarding", priorState: "0:ztntfp",
    stopGeneration: 0, handle: randomBytes(16).toString("hex"), keySaved: true, initialized: false, ready: false,
  });
  const key = readFileSync(file(trusted, `sync-key-${doc(trusted).deviceId}`));
  assert.equal(key.length, 32, "fixture key has the expected size");
  writeFileSync(file(data, `sync-key-${device}`), key, { mode: 0o600 });
  key.fill(0);
  return device;
}

const create = (instance, folder) => evaluate(instance, `return acSync.turnOnSync(${JSON.stringify(folder)}).then((result) => result.ok === true)`, 25000);
const stop = (instance) => evaluate(instance, "return acSync.stopSync().then(() => true)", 30000);

async function paired(instance, data, device, jsMayHavePublished = false) {
  await until("the committed join reaches ready", async () => {
    const current = doc(data);
    if (!["ready", "onboarding-completed"].includes(current.bootstrap?.phase)) return false;
    await sync(instance);
    return evaluate(instance, `return acSync.useSync.getState().status === "updated" && ac.store.getState().profiles.default.name === ${JSON.stringify(fixtureName)}`);
  }, instance);
  assert.ok(doc(data).deviceId === device, "restart preserves the admitted device");
  assert.equal(await evaluate(instance, "return acSync.replicaEntries().bootstrapCycles"), 0, "JS bootstrap never ran");
  await assertMarkedPublication(instance, device, `dev:${device}`, false, jsMayHavePublished);
  const receiptDir = file(data, "Application Support/sync-pairing");
  const receipts = readdirSync(receiptDir).filter((name) => name.startsWith("host-receipt-")).sort();
  assert.ok(receipts.length > 0, "required writes have durable receipts");
  return receipts;
}

async function stablePairing(data, folder, step, installed, trusted) {
  const pairingDirectory = file(data, "Application Support/sync-pairing");
  const receiptFiles = () => readdirSync(pairingDirectory).filter((name) => name.startsWith("host-receipt-")).sort();
  const previousReceipts = receiptFiles();
  const stable = await start(data, folder, null, {
    timeout: 45000, test: 'return globalThis.acSync?.ownership().owner === "legacy"',
  }, stableApp, "0");
  assert.equal(await evaluate(stable, "return acSync.nativeReplicaSelected()"), false);
  let status = "starting";
  try {
    await until("stable JS resumes the committed join and syncs", async () => {
      await sync(stable);
      const settled = await evaluate(stable, `return { status: acSync.useSync.getState().status,
        profileApplied: ac.store.getState().profiles.default.name === ${JSON.stringify(fixtureName)} }`);
      status = settled.status;
      return status === "updated" && settled.profileApplied;
    }, stable, 45000);
  } catch (error) {
    throw new Error(`${error.message} (status: ${status}; phase: ${doc(data).bootstrap?.phase ?? "none"})`);
  }
  const recovered = doc(data);
  assert.equal(recovered.enabled, true);
  assert.ok(recovered.deviceId === installed.deviceId && recovered.joinTransaction === installed.joinTransaction,
    "stable preserves the admitted device and transaction");
  assert.equal(recovered.bootstrap.phase, step === "pairing-onboarding-completed" ? "onboarding-completed" : "ready");
  assert.deepEqual(readdirSync(data).filter((name) => name.startsWith("sync-key-")), [`sync-key-${recovered.deviceId}`]);
  assert.equal(readdirSync(folder).filter((name) => /^[a-z2-7]{26}$/.test(name)).length, 1);
  assert.equal(Object.keys(recovered.profiles).length, 1, "stable has one local profile binding");
  assert.ok(recovered.profiles.default.syncId === trusted.profiles.default.syncId, "stable links the trusted default profile");
  const devices = await evaluate(stable, "return acSync.useSync.getState().devices.map(({ id }) => id)");
  assert.ok(devices.length === 2 && devices.includes(trusted.deviceId) && devices.includes(installed.deviceId),
    "the original trusted Mac and admitted joiner are the only devices");
  const installations = readdirSync(pairingDirectory);
  assert.equal(installations.filter((name) => name.startsWith("installation-")).length, 1);
  const receipts = receiptFiles();
  assert.ok(receipts.length > 0, "stable has durable applied receipts");
  if (["ready", "onboarding-completed"].includes(installed.bootstrap.phase)) {
    assert.ok(receipts.length === previousReceipts.length && receipts.every((name, index) => name === previousReceipts[index]),
      "stable retains the completed bootstrap receipts without replaying them");
  }
  await quit(stable);
}

async function rollback(step, data, folder) {
  const stopping = step === "rollbackAfterStopGeneration" || step === "rollbackAfterStopDocument";
  const boundary = rollbackSteps.get(step);
  mkdirSync(folder, { recursive: true });
  const nightly = await start(data, folder, boundary, acReady, app, null);
  assert.equal(await evaluate(nightly, "return acSync.nativeReplicaSelected()"), true);
  if (stopping) assert.equal(await create(nightly, folder), true);
  const before = doc(data);
  let observer;
  if (step === "rollbackAfterStopGeneration") {
    await sync(nightly);
    await until("the stopping device is published", () =>
      evaluate(nightly, 'return acSync.useSync.getState().status === "updated"'), nightly);
    await assertMarkedPublication(nightly, before.deviceId, `dev:${before.deviceId}`);
    observer = await start(file(data, "../observer"), folder);
    const phrase = await evaluate(nightly, 'return acSync.native.recoveryWords().then((words) => words.join(" "));')
      .catch(() => { throw new Error("Could not read the synthetic recovery phrase"); });
    const joined = await evaluate(observer, `return acSync.enterRecoveryPhrase(${JSON.stringify(folder)}, ${JSON.stringify(phrase)}).then((result) => result.ok === true);`)
      .catch(() => { throw new Error("Could not join with the synthetic recovery phrase"); });
    assert.equal(joined, true);
  }
  arm(data);
  void (stopping ? stop(nightly) : create(nightly, folder)).catch(() => {});
  await crash(nightly, data, boundary);

  const intentPath = file(data, "sync-lifecycle.json");
  const intent = JSON.parse(readFileSync(intentPath, "utf8"));
  const stopGeneration = stopping
    ? JSON.parse(readFileSync(file(data, "Application Support/sync-pairing/host-stop.json"), "utf8"))
    : null;
  const stable = await start(data, folder, null, {
    timeout: 45000, test: 'return globalThis.acSync?.ownership().owner === "legacy"',
  }, stableApp, "0");
  assert.equal(await evaluate(stable, "return acSync.nativeReplicaSelected()"), false);
  assert.equal(readFileSync(intentPath, "utf8"), "", "the native intent is reconciled before JS starts");
  if (stopping) {
    assert.equal(await evaluate(stable, "return acSync.doc().enabled"), false);
    assert.equal(doc(data).enabled, false);
    assert.ok(stopGeneration > (before.stopGeneration ?? 0));
    assert.equal(doc(data).stopGeneration, stopGeneration, "the durable native Stop generation survives the rollback");
    assert.equal(existsSync(file(data, `sync-key-${before.deviceId}`)), false);
  } else if (step === "rollbackBeforeKey") {
    assert.equal(await evaluate(stable, "return acSync.doc().enabled"), false);
    await until("JS can create after the empty native intent is cleared", () => create(stable, folder), stable);
  } else {
    assert.equal(doc(data).enabled, true);
    assert.ok(doc(data).deviceId === intent.after.deviceId, "the original native device is installed");
    await sync(stable);
    await until("JS syncs the recovered installation", () => evaluate(stable, 'return acSync.useSync.getState().status === "updated"'), stable);
  }
  assert.equal(readdirSync(data).filter((name) => name.startsWith("sync-key-")).length, stopping ? 0 : 1);
  assert.equal(readdirSync(folder).filter((name) => /^[a-z2-7]{26}$/.test(name)).length, 1);
  if (observer) {
    await assertMarkedPublication(observer, before.deviceId, `dev:${before.deviceId}`, true);
    await quit(observer);
  }
  await quit(stable);
}

async function jsBootstrapThenSwift(step, data, folder, trustedData) {
  const trusted = await prepareTrusted(trustedData, folder);
  await quit(trusted);
  const device = seedCommitted(data, folder, trustedData);
  const legacy = await start(data, folder, null, {
    timeout: 45000, test: 'return globalThis.acSync?.ownership().owner === "legacy"',
  }, app, "0");
  assert.equal(await evaluate(legacy, "return acSync.nativeReplicaSelected()"), false);
  legacy.kill("SIGKILL");
  await until("killed instance exits", () => !legacy.alive, null, 8000);
  await quit(legacy);
  const killedAt = doc(data).bootstrap?.phase ?? "none";
  const restarted = await start(data, folder, null, acReady, app, null);
  assert.equal(await evaluate(restarted, "return acSync.nativeReplicaSelected()"), true);
  const receipts = await paired(restarted, data, device, true);
  assert.deepEqual(await paired(restarted, data, device, true), receipts, "another cycle does not create extra receipts");
  assert.deepEqual(readdirSync(data).filter((name) => name.startsWith("sync-key-")), [`sync-key-${device}`]);
  assert.equal(readdirSync(folder).filter((name) => /^[a-z2-7]{26}$/.test(name)).length, 1);
  const devices = await evaluate(restarted, "return acSync.useSync.getState().devices.map(({ id }) => id)");
  assert.ok(devices.length === 2 && devices.includes(device) && devices.includes(doc(trustedData).deviceId),
    "the trusted Mac and the joiner are the only devices");
  await quit(restarted);
  console.log(`PASS ${step}: a join committed under JS, killed at phase ${killedAt}, then Swift finished the one installation`);
}

try {
  for (const step of selected.length ? selected : fromJs ? jsPhases : pairingStable ? pairingSteps : all) {
    const root = resolve(scratch, step);
    const data = file(root, "data");
    const folder = file(root, "remote");
    const trustedData = file(root, "trusted");
    if (fromJs) {
      await jsBootstrapThenSwift(step, data, folder, trustedData);
      continue;
    }
    if (rollbackSteps.has(step)) {
      await rollback(step, data, folder);
    } else if (pairingSteps.includes(step) || step === "stopDuringBootstrap" || step === "installationRemoval") {
      const trusted = await prepareTrusted(trustedData, folder);
      const partial = step === "pairing-awaiting-profile" ? await publishWithoutDefault(trusted, folder) : null;
      await quit(trusted);
      const restore = partial ? withholdDefault(folder, root, partial) : null;
      const device = seedCommitted(data, folder, trustedData);
      if (step === "stopDuringBootstrap") {
        const boundary = "pairing-binding-persisted";
        arm(data);
        const interrupted = await start(data, folder, boundary, false);
        await crash(interrupted, data, boundary);
        const binding = doc(data).bootstrap;
        assert.equal(binding.phase, "binding-persisted");
        const offline = file(root, "offline");
        renameSync(folder, offline);
        const joining = await start(data, folder);
        await stop(joining);
        const stopped = doc(data);
        assert.equal(stopped.bootstrap?.phase, "stopped");
        assert.ok(stopped.stopGeneration > binding.generation);
        await quit(joining);
        renameSync(offline, folder);
        const restarted = await start(data, folder);
        await sync(restarted);
        assert.equal(doc(data).enabled, false);
        assert.equal(doc(data).stopGeneration, stopped.stopGeneration);
        assert.equal(doc(data).bootstrap?.checkpoint, undefined);
        assert.equal(readdirSync(file(data, "Application Support/sync-pairing")).some((name) => name.startsWith("host-receipt-")), false);
        assert.equal(await evaluate(restarted, `return ac.store.getState().profiles.default.name === ${JSON.stringify(fixtureName)}`), false);
        await quit(restarted);
      } else {
        arm(data);
        const joining = await start(data, folder, step, false);
        let removed;
        if (step === "installationRemoval") {
          await joining.ready(acReady);
          await paired(joining, data, device);
          await until("the native replica is idle", () => evaluate(joining, "return acSync.native.nativeSyncOwnership().then((status) => !status.inFlight)"), joining);
          removed = await evaluate(joining, evalWithArgs((profile) => {
            const row = acSync.useSync.getState().remoteProfiles.find(({ name }) => name === profile);
            return row && { id: row.syncId, token: row.removal.token };
          }, extraProfile));
          assert.ok(removed?.id);
          void evaluate(joining, evalWithArgs(({ id, token }) => acSync.removeRemoteProfile(id, token), removed), 30000).catch(() => {});
        } else if (step === "pairing-onboarding-completed") {
          await joining.ready(acReady);
          await paired(joining, data, device);
          void evaluate(joining, "return acSync.completePairingOnboarding(acSync.doc().joinTransaction)", 30000).catch(() => {});
        }
        try {
          await crash(joining, data, step);
        } finally {
          restore?.();
        }
        if (pairingStable) {
          await stablePairing(data, folder, step, doc(data), doc(trustedData));
          console.log(`PASS ${step}: SIGKILL then stable JS finished one installation`);
          continue;
        }
        const restarted = await start(data, folder);
        const receipts = await paired(restarted, data, device);
        if (removed) {
          await until("retiring the remote profile completes", () => evaluate(restarted, evalWithArgs((profile) =>
            !acSync.useSync.getState().remoteProfiles.some(({ name }) => name === profile), extraProfile)), restarted);
          await assertMarkedPublication(restarted, device, `prof:${removed.id}`, true);
        }
        if (step === "pairing-onboarding-completed") assert.equal(doc(data).bootstrap?.phase, "onboarding-completed");
        assert.deepEqual(await paired(restarted, data, device), receipts, "another cycle does not create extra receipts");
        await quit(restarted);
      }
    } else {
      const stopping = stopSteps.includes(step);
      const boundary = step === "stopIntent" ? "installationIntent" : step === "stopDocument" ? "installationDocument" : step;
      const owner = await start(data, folder, boundary);
      if (stopping) assert.equal(await create(owner, folder), true);
      const original = doc(data).deviceId;
      arm(data);
      void (stopping ? stop(owner) : create(owner, folder)).catch(() => {});
      await crash(owner, data, boundary);
      const restarted = await start(data, folder);
      await until("the local intent settles", () => {
        const intent = file(data, "sync-lifecycle.json");
        return existsSync(intent) && readFileSync(intent, "utf8") === "";
      }, restarted);
      if (step === "installationIntent") {
        assert.equal(doc(data).enabled === true, false, "no key or chain exists before the first commit");
        assert.equal(await create(restarted, folder), true);
      }
      if (stopping) {
        assert.equal(doc(data).enabled, false);
        assert.ok(doc(data).stopGeneration > 0);
        assert.equal(existsSync(file(data, `sync-key-${original}`)), false);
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
