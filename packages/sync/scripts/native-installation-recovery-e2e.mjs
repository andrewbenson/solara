#!/usr/bin/env node
import assert from "node:assert/strict";
import { syncSuite } from "./sync-suite.mjs";
import { fixtureOperations, sealLocalFixture } from "./local-sync-fixture.mjs";
import { createHash, createCipheriv, createHmac, hkdfSync, randomBytes } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, readdirSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import { assertNativeLaunch, launch, sleep } from "../../../scripts/lib/instance.mjs";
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
const reviewSteps = ["restoredLegacy", "ignoredEdits", "repeatedRejoin", "deletedPairing", "aliasDelete", "aliasRequest", "movedUpgrade", "segmentedUpgrade", "stopMarkerMissing", "stopMarkerStale", "deletedState", "deletedLedger", "deletedHealthy", "lateContainer", "pairedRefusal", "pairedUpgrade", "deleteTargetNew", "deleteTargetExisting"];
const all = [...reviewSteps, ...pairingSteps, ...createSteps, ...stopSteps, ...deleteSteps, "replacedDelete", "legacyPendingDelete", "legacyDeleteMarker", "installationRemoval", "stopDuringBootstrap"];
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

async function start(data, folder, boundary = null, wait = true, container, binary = app) {
  const instance = await launch(resolve(binary), {
    data, keepData: true, onboarded: !existsSync(file(data, "onboarding.json")), ready: false, probe: true,
    env: { SOLARA_SYNC_CONTAINER_DOCUMENTS: container, SOLARA_SYNC_DEFAULT_FOLDER: folder, SOLARA_SYNC_TEST_BOUNDARY: boundary, SOLARA_TEST_REAUTH: "granted" },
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

async function prepareTrusted(data, folder, binary = app) {
  mkdirSync(folder, { recursive: true });
  const trusted = await start(data, folder, null, true, undefined, binary);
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
  assertNativeLaunch(await instance.probe("storeUnavailable.state"));
  await assertMarkedPublication(instance, device, `dev:${device}`);
  const receiptDir = file(data, "Application Support/sync-pairing");
  const receipts = readdirSync(receiptDir).filter((name) => name.startsWith("host-receipt-")).sort();
  assert.ok(receipts.length > 0, "required writes have durable receipts");
  return receipts;
}

async function profileName(instance) {
  return (await syncProbe(instance).drive("state")).profileName;
}

function snapshot(root, include = () => true) {
  return Object.fromEntries(readdirSync(root, { recursive: true, withFileTypes: true })
    .filter((item) => item.isFile() && include(item.name))
    .map((item) => {
      const path = file(item.parentPath, item.name);
      return [path.slice(root.length), createHash("sha256").update(readFileSync(path)).digest("hex")];
    }));
}

async function movedUpgrade(root, a, b, folder, writer) {
  const container = file(root, "Documents");
  const original = await prepareTrusted(a, folder, writer);
  await quit(original);
  mkdirSync(b, { recursive: true, mode: 0o700 });
  writeFileSync(file(b, ".solara-probe-scratch"), "", { mode: 0o600 });
  const device = seedCommitted(b, folder, a);
  const joining = await start(b, folder, null, true, undefined, writer);
  await paired(joining, b, device);
  await quit(joining);
  const launchPeer = (dir, binary) => start(dir, folder, null, true, container, binary);
  let first = await launchPeer(a, writer);
  let second = await launchPeer(b, writer);
  const updated = async (client) => {
    await sync(client);
    await until("healthy moved peer", async () => (await syncProbe(client).state()).status === "updated", client);
  };
  await updated(first);
  await updated(second);
  const move = await syncSuite(first).probe("moveFolder");
  assert.ok(move.ok, move.error);
  await until("both peers adopted Documents", async () => {
    await sync(second);
    return [a, b].every((dir) => doc(dir).icloudMovedFolder === container);
  }, second);
  await updated(first);
  await updated(second);
  const identity = (dir) => {
    const { deviceId, profiles, icloudMovedFolder } = doc(dir);
    const keys = createHash("sha256").update(readFileSync(file(dir, "sync-key-" + deviceId))).digest("hex");
    return { deviceId, profiles, icloudMovedFolder, keys };
  };
  const identities = () => [identity(a), identity(b)];
  const initial = identities();
  assert.notEqual(initial[0].deviceId, initial[1].deviceId);
  assert.equal(initial[0].profiles.default.syncId, initial[1].profiles.default.syncId);
  assert.equal(initial[0].keys, initial[1].keys);
  const operations = () => fixtureOperations(a, container, initial[0]);
  const profile = "prof:" + initial[0].profiles.default.syncId;
  const expected = operations();
  assert.ok(expected.length > 0);
  const verify = async () => {
    await updated(first);
    await updated(second);
    assert.deepEqual(identities(), initial);
    assert.deepEqual(operations().sort(), [...expected].sort());
  };
  const exchange = async (round) => {
    await verify();
    for (const [from, to, dir] of [[first, second, a], [second, first, b]]) {
      const name = round + (dir === a ? " owner" : " peer");
      await syncProbe(from).drive("rename", { name });
      await until("received " + name, async () => {
        await sync(from);
        await sync(to);
        return await profileName(to) === name;
      }, to);
      expected.push(["app", doc(dir).deviceId, profile, name]);
      await verify();
    }
  };
  await quit(first);
  first = await launchPeer(a, app);
  await exchange("mixed");
  await quit(second);
  second = await launchPeer(b, app);
  await exchange("upgraded");
  await quit(first);
  await quit(second);
  first = await launchPeer(a, app);
  second = await launchPeer(b, app);
  await verify();
  assert.equal(await profileName(first), "upgraded peer");
  assert.equal(await profileName(second), "upgraded peer");
  assert.equal((await stop(first, true)).ok, true);
  await until("Delete reaches paired peer", async () => {
    await sync(second);
    return doc(b).enabled === false && !existsSync(file(b, "sync-key-" + device));
  }, second);
  await quit(first);
  await quit(second);
}

async function reviewCase(step, root, data, folder, trustedData) {
  const container = folder;
  const legacy = file(root, "legacy");
  const local = () => snapshot(data, (name) => /^sync(-key-|-pairing-|-journal|-state|-checkpoint|-pw-ledger|-install|-lifecycle|\.json)/.test(name));
  const verifyPause = async (remote, launchFolder, moved = false) => {
    const before = local();
    const files = snapshot(remote);
    for (let attempt = 0; attempt < 2; attempt++) {
      const instance = await start(data, launchFolder, null, true, moved ? container : undefined);
      await sync(instance);
      await sleep(1200);
      let status;
      await until("paused sync finishes starting", async () => {
        status = (await syncProbe(instance).state()).status;
        return status !== "starting";
      }, instance);
      await quit(instance);
      assert.equal(doc(data).enabled, true, step);
      assert.deepEqual(local(), before);
      assert.deepEqual(snapshot(remote), files);
      assert.ok(status === "unavailable" || moved && status === "offline", status);
    }
  };
  if (step.startsWith("stopMarker")) {
    const { device } = seedOlderChain(data, folder, step);
    json(file(data, "sync.json"), { ...doc(data), profiles: {}, seqs: { app: 0 }, stopGeneration: 7 });
    const generation = step.endsWith("Missing") ? {} : { stopGeneration: 1 };
    json(file(data, "sync-lifecycle.json"), { kind: "stop", device, ...generation,
      prior: step.endsWith("Missing") ? undefined : "stale", after: { v: 1, enabled: false, folder, ...generation } });
    writeFileSync(file(data, "sync-state.nns"), sealLocalFixture(readFileSync(file(data, "sync-key-" + device)), "{}"));
    return verifyPause(folder, legacy);
  }
  if (step.startsWith("deleteTarget")) {
    const { chain, device } = seedOlderChain(data, folder, step);
    rmSync(file(data, "sync-lifecycle.json"));
    json(file(data, "sync.json"), { ...doc(data), profiles: {}, seqs: { app: 0 }, types: { passwords: false }, customSyncFolder: true });
    writeFileSync(file(data, "sync-state.nns"), sealLocalFixture(readFileSync(file(data, "sync-key-" + device)), "{}"));
    const target = file(data, "sync-chain-" + device + ".json");
    if (step.endsWith("Existing")) {
      const healthy = await start(data, legacy);
      await until("recorded identity", () => existsSync(target), healthy);
      await quit(healthy);
    }
    writeFileSync(file(data, "sync-pw-ledger.json"), "{");
    const instance = await start(data, legacy);
    await sync(instance);
    await sleep(2000);
    const recorded = existsSync(target);
    if (recorded) {
      const identity = JSON.parse(readFileSync(target));
      assert.equal(identity.folder, folder);
      assert.equal(file(folder, identity.tag), chain);
      assert.ok(identity.identity);
    }
    assert.equal((await stop(instance, true)).ok, true);
    await sleep(1500);
    await quit(instance);
    const restarted = await start(data, legacy);
    const [notice] = (await syncProbe(restarted).state()).syncDeleteNotices ?? [];
    if (notice) await syncProbe(restarted).run("retryDelete", { id: notice.id });
    await quit(restarted);
    assert.deepEqual({ recorded, retained: existsSync(chain) }, { recorded: true, retained: false });
    return;
  }
  const writer = process.env.SOLARA_UPGRADE_SOURCE ?? app;
  if (step === "segmentedUpgrade") {
    const source = await prepareTrusted(data, folder, writer);
    await quit(source);
    const before = doc(data);
    assert.equal(before.v, 3);
    assert.equal(before.checkpointFormat, 1);
    assert.ok(readdirSync(data).some((name) => name.startsWith("sync-checkpoint-part-")));
    const candidate = await start(data, folder);
    await until("segmented upgrade", () => doc(data).lastSyncedAt > before.lastSyncedAt, candidate);
    assert.equal(doc(data).deviceId, before.deviceId);
    assert.deepEqual(doc(data).profiles, before.profiles);
    await quit(candidate);
    return;
  }
  if (step === "movedUpgrade") return movedUpgrade(root, trustedData, data, folder, writer);
  const owner = await prepareTrusted(trustedData, folder, writer);
  if (step === "restoredLegacy") {
    await quit(owner);
    const device = doc(trustedData).deviceId;
    const record = file(trustedData, "sync-chain-" + device + ".json");
    const { tag, identity } = JSON.parse(readFileSync(record));
    const chain = file(folder, tag);
    assert.equal(readFileSync(file(chain, ".chain-id"), "utf8"), identity);
    const old = base32(randomBytes(16));
    writeFileSync(file(chain, ".chain-id-" + old), old);
    const last = doc(trustedData).lastSyncedAt;
    const client = await start(trustedData, folder);
    await sync(client);
    await until("restored identity observed", () => doc(trustedData).lastSyncedAt > last, client);
    await quit(client);
    writeFileSync(file(folder, ".deleted-" + tag + "-" + old + ".complete.marker"), old);
    const before = snapshot(folder);
    const key = snapshot(trustedData, (name) => name === "sync-key-" + device);
    const restarted = await start(trustedData, folder);
    await sync(restarted);
    await until("old completion processed", async () => !doc(trustedData).enabled ||
      (await syncProbe(restarted).state()).status === "updated", restarted);
    await quit(restarted);
    assert.equal(doc(trustedData).enabled, true);
    assert.deepEqual(snapshot(trustedData, (name) => name === "sync-key-" + device), key);
    assert.deepEqual(snapshot(folder), before);
    assert.equal(JSON.parse(readFileSync(record)).aliases, undefined);
    return;
  }
  if (step === "deletedPairing") {
    mkdirSync(data, { recursive: true, mode: 0o700 });
    writeFileSync(file(data, ".solara-probe-scratch"), "", { mode: 0o600 });
    const device = seedCommitted(data, folder, trustedData);
    const boundary = "pairing-binding-persisted";
    arm(data);
    await crash(await start(data, folder, boundary, false), data, boundary);
    assert.equal(doc(data).bootstrap.phase, "binding-persisted");
    assert.equal((await stop(owner, true)).ok, true);
    await until("deleted during pairing", () => readdirSync(folder).some((name) => name.endsWith(".complete.marker")), owner);
    await quit(owner);
    const restarted = await start(data, folder);
    await until("pairing stopped", () => doc(data).bootstrap?.phase === "stopped" &&
      !existsSync(file(data, "sync-key-" + device)), restarted, 10000);
    await quit(restarted);
    return;
  }
  if (step === "pairedRefusal" || step === "pairedUpgrade") {
    await quit(owner);
    mkdirSync(data, { recursive: true, mode: 0o700 });
    writeFileSync(file(data, ".solara-probe-scratch"), "", { mode: 0o600 });
    const device = seedCommitted(data, folder, trustedData);
    const joining = await start(data, folder, null, true, undefined, writer);
    await paired(joining, data, device);
    await quit(joining);
    assert.ok([2, 4].includes(doc(data).v) && doc(data).joinTransaction);
    if (step === "pairedRefusal") writeFileSync(file(data, "sync-install.json"), "{");
    const before = local();
    const remote = snapshot(folder);
    const peer = await start(data, legacy);
    const driver = syncProbe(peer);
    if (step === "pairedRefusal") assert.equal((await driver.state()).status, "unavailable");
    await driver.drive("rename", { name: "Queued during sleep" });
    await driver.sleep(true);
    await driver.sleep(false);
    for (let i = 0; i < 2; i++) { await driver.sync(); await sleep(1800); }
    const status = (await driver.state()).status;
    assert.equal((await driver.ownership()).pairingReady, step === "pairedUpgrade");
    await quit(peer);
    if (step === "pairedRefusal") {
      assert.equal(status, "unavailable");
      assert.deepEqual(local(), before);
      assert.deepEqual(snapshot(folder), remote);
    } else {
      assert.equal(status, "updated");
      assert.notDeepEqual(snapshot(folder), remote);
    }
    return;
  }
  const phrase = (await syncProbe(owner).words()).join(" ");
  const peer = await start(data, folder);
  assert.equal((await syncProbe(peer).recover(phrase)).ok, true);
  await until("peer synced", async () => (await syncProbe(peer).state()).status === "updated", peer);
  if (step === "repeatedRejoin") {
    const driver = syncProbe(peer);
    for (let round = 1; round <= 3; round++) {
      if (round === 2) {
        assert.equal((await driver.run("holdFolderStatus")).ok, true);
        void driver.sync().catch(() => {});
        await until("cycle waiting on folder status", async () => (await driver.ownership()).folderStatusHeld, peer);
      }
      if (round === 3) assert.equal((await driver.run("holdRetirement")).ok, true);
      const before = doc(data);
      assert.equal((await stop(peer)).ok, true);
      const result = await driver.recover(phrase);
      assert.equal(result.ok, true, `rejoin ${round} failed with ${result.error}`);
      const ownership = await driver.ownership();
      assert.equal(ownership.folderStatusHeld, false);
      assert.equal(ownership.retirementHeld, false);
      await until(`rejoined ${round}`, async () => doc(data).enabled && (await driver.state()).status === "updated", peer);
      const after = doc(data);
      assert.equal(after.stopGeneration, (before.stopGeneration ?? 0) + 1);
      assert.ok(after.deviceId && after.deviceId !== before.deviceId);
      assert.ok(!existsSync(file(data, "sync-key-" + before.deviceId)));
    }
    await quit(peer);
    await quit(owner);
    return;
  }
  await quit(peer);
  const installed = doc(data);
  if (step === "aliasDelete" || step === "aliasRequest") {
    await quit(owner);
    const record = (dir) => file(dir, "sync-chain-" + doc(dir).deviceId + ".json");
    const chain = file(folder, JSON.parse(readFileSync(record(data))).tag);
    rmSync(file(chain, ".chain-id"));
    const adopt = async (dir) => {
      rmSync(record(dir));
      const client = await start(dir, folder);
      await until("independent adoption", () => existsSync(record(dir)), client);
      await quit(client);
      return JSON.parse(readFileSync(record(dir))).identity;
    };
    const a = await adopt(trustedData);
    const identity = file(chain, ".chain-id-" + a);
    renameSync(identity, file(root, "delayed"));
    const b = await adopt(data);
    assert.notEqual(a, b);
    renameSync(file(root, "delayed"), identity);
    for (const dir of [data, trustedData]) {
      const last = doc(dir).lastSyncedAt;
      const client = await start(dir, folder);
      await sync(client);
      await until("both identities delivered", () => doc(dir).lastSyncedAt > last, client);
      await quit(client);
    }
    const tag = JSON.parse(readFileSync(record(data))).tag;
    if (step === "aliasDelete") {
      const deleting = await start(trustedData, folder);
      assert.equal((await stop(deleting, true)).ok, true);
      await until("offline deletion", () => existsSync(file(folder, ".deleted-" + tag + "-" + a + ".complete.marker")), deleting);
      await quit(deleting);
    } else {
      writeFileSync(file(folder, ".deleted-" + tag + "-" + a + ".request.marker"), a);
    }
    const restarted = await start(data, folder);
    await until("shared identity stops peer", () => doc(data).enabled === false &&
      !existsSync(file(data, "sync-key-" + installed.deviceId)), restarted, 10000);
    await quit(restarted);
    return;
  }
  if (step === "ignoredEdits") {
    const edits = file(data, "sync-edits.json");
    const gen = file(data, "sync-edits.gen");
    for (const device of [installed.deviceId, null, doc(trustedData).deviceId]) {
      if (device) json(gen, { v: 1, g: 4, T: null, vv: null });
      else writeFileSync(gen, "{");
      const h = Date.now().toString(36).padStart(9, "0") + ".0000." + device;
      if (device) json(edits, { v: 1, g: 4, newest: h, entries: { app: {
        ["prof:" + installed.profiles.default.syncId]: { h, seen: null, v: { n: "Ignored rename" } },
      } } });
      else writeFileSync(edits, "{");
      const bytes = () => snapshot(data, (name) => name.startsWith("sync-edits."));
      const before = bytes();
      const client = await start(data, folder);
      const driver = syncProbe(client);
      await sync(client);
      await until("sync ignores obsolete journal", async () => (await driver.state()).status === "updated", client, 10000);
      const name = "Current edit " + doc(data).deviceId;
      await driver.drive("rename", { name });
      await until("current edit syncs", async () => {
        await sync(client);
        await sync(owner);
        return await profileName(owner) === name;
      }, owner);
      assert.deepEqual(bytes(), before);
      assert.equal((await stop(client)).ok, true);
      assert.deepEqual(bytes(), before);
      const result = await driver.recover(phrase);
      assert.equal(result.ok, true, result.error ?? "rejoin");
      await until("rejoined", async () => doc(data).enabled && (await driver.state()).status === "updated", client);
      assert.deepEqual(bytes(), before);
      assert.equal((await syncSuite(client).folderEvidence("app")).batches.some((batch) =>
        batch.operations.some((op) => op.value?.n === "Ignored rename")), false);
      await quit(client);
    }
    await quit(owner);
    return;
  }
  const moved = step === "lateContainer";
  json(file(data, "sync.json"), { ...installed, folder: moved ? legacy : folder,
    icloudMovedFolder: moved ? folder : undefined, icloudContainerFolder: moved ? undefined : true, customSyncFolder: false });
  if (moved) {
    const tag = readdirSync(folder).find((name) => /^[a-z2-7]{26}$/.test(name));
    renameSync(file(folder, tag), file(root, "delayed"));
    await verifyPause(folder, legacy, true);
    const unrelated = base32(randomBytes(16));
    const stale = file(folder, ".deleted-" + tag + "-" + unrelated + ".complete.marker");
    writeFileSync(stale, unrelated);
    await verifyPause(folder, legacy, true);
    rmSync(stale);
    renameSync(file(root, "delayed"), file(folder, tag));
    const delivered = await start(data, legacy, null, true, folder);
    await until("late chain delivered", async () => (await syncProbe(delivered).state()).status === "updated", delivered);
    await quit(delivered);
  } else {
    const seq = (installed.seqs.app ?? 0) + 1;
    const batch = { device: installed.deviceId, seq, at: Date.now(), ops: [] };
    writeFileSync(file(data, "sync-journal-b-006100700070-" + seq + ".nns"),
      sealLocalFixture(readFileSync(file(data, "sync-key-" + installed.deviceId)), JSON.stringify({ journal: { app: [batch] } }), "state.b.app." + seq));
  }
  assert.equal((await stop(owner, true)).ok, true);
  await until("remote deletion", () => readdirSync(folder).some((name) => name.endsWith(".complete.marker")), owner);
  await quit(owner);
  if (step === "deletedState" || step === "deletedLedger") {
    writeFileSync(file(data, step === "deletedState" ? "sync-state.nns" : "sync-pw-ledger.json"), "{");
    return verifyPause(folder, legacy, true);
  }
  if (moved) {
    const target = file(data, "sync-chain-" + installed.deviceId + ".json");
    renameSync(target, file(root, "saved-target"));
    await verifyPause(folder, legacy, true);
    renameSync(file(root, "saved-target"), target);
  }
  const restarted = await start(data, legacy, null, true, folder);
  await until("healthy peer resets", () => doc(data).enabled === false && !existsSync(file(data, "sync-key-" + installed.deviceId)), restarted);
  await quit(restarted);
}

try {
  for (const step of selected.length ? selected : all) {
    const root = resolve(scratch, step);
    const data = file(root, "data");
    const folder = file(root, "remote");
    const trustedData = file(root, "trusted");
    if (reviewSteps.includes(step)) {
      await reviewCase(step, root, data, folder, trustedData);
    } else if (pairingSteps.includes(step) || step === "stopDuringBootstrap" || step === "installationRemoval") {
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
