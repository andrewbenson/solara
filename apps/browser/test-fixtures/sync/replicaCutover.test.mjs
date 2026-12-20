import "../../../../native/SolaraKit/Scripts/legacy-bookmark-harness.mjs";
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { test } from "node:test";

globalThis.setTimeout = () => 0;
globalThis.clearTimeout = () => {};
globalThis.__DEV__ = false;

class ReplicaCloud {
  root = fs.mkdtempSync(path.join(os.tmpdir(), "solara-replica-cutover-"));
  replicas = ["first", "second", "old"];
  queue = [];
  downloads = [];
  retired = new Map();

  retire(mac, name, next) {
    this.apply({ mac, name, next });
    for (const peer of this.replicas) {
      if (peer !== mac) this.queue.push({ mac: peer, name, next });
    }
  }

  location(mac, name) {
    return path.join(this.root, mac, name);
  }

  directory(mac, name) {
    return fs.statSync(this.location(mac, name), { throwIfNoEntry: false })?.isDirectory() ?? false;
  }

  files(mac, folder) {
    const root = this.location(mac, folder);
    if (!this.directory(mac, folder)) return [];
    return fs.readdirSync(root, { recursive: true }).filter((name) =>
      fs.statSync(path.join(root, name)).isFile());
  }

  change(mac, name, value) {
    this.apply({ mac, name, value });
    for (const peer of this.replicas) {
      if (peer !== mac) this.queue.push({ mac: peer, name, value });
    }
  }

  rename(mac, old, next) {
    this.change(mac, next, "directory");
    for (const file of this.files(mac, old)) {
      this.change(mac, path.join(next, file), fs.readFileSync(this.location(mac, path.join(old, file))));
    }
    this.change(mac, old, null);
  }

  apply({ mac, name, value, next }) {
    const key = `${mac}:${name}`;
    if (next) {
      const url = this.location(mac, name);
      if (this.directory(mac, name)) fs.renameSync(url, this.location(mac, next));
      this.retired.set(key, next);
      return;
    }
    const parent = [...this.retired].find(([old]) => key.startsWith(old + "/"));
    const resolved = parent ? parent[1] + key.slice(parent[0].length) : name;
    const url = this.location(mac, resolved);
    if (value === null) fs.rmSync(url, { force: true, recursive: true });
    else if (value === "directory") fs.mkdirSync(url, { recursive: true });
    else {
      fs.mkdirSync(path.dirname(url), { recursive: true });
      fs.writeFileSync(url, value);
    }
  }

  deliver(mac, accept = () => true, reverse = false) {
    const matches = (change) => change.mac === mac && accept(change.name);
    const selected = this.queue.filter(matches);
    this.queue = this.queue.filter((change) => !matches(change));
    for (const change of reverse ? selected.reverse() : selected) this.apply(change);
  }

  oldStatus(mac, root) {
    if (!this.directory(mac, root)) return "unavailable";
    return this.directory(mac, path.join(root, "chain")) ? "ok" : "missing";
  }

  status(mac, root) {
    const chain = path.join(root, "chain");
    for (const item of [root, chain]) {
      const placeholder = path.join(path.dirname(item), `.${path.basename(item)}.icloud`);
      if (fs.existsSync(this.location(mac, placeholder))) {
        this.downloads.push([mac, item]);
        return "unavailable";
      }
    }
    if (fs.existsSync(this.location(mac, path.join(root, "deleted")))) return "missing";
    return this.oldStatus(mac, root);
  }
}

let cloud;
let active;
let ids = 0;
let statusGate;
let physicalSelection = false;
let onSnapshot;
let deleteBoundary;
let deleteUnavailable = false;
let deleteAttempts = [];
function resolvedReplica(folder) {
  return folder === "/legacy" && cloud.directory(active, "/container/chain") &&
    cloud.files(active, "/container").includes("ready") ? "/container" : folder;
}

const forgot = [];
globalThis.acTestNativeModules = {
  SolaraSyncAdapter: {
    createSync: async (folder) => {
      cloud.change(active, path.join(folder, "chain"), "directory");
      return `device${++ids}`;
    },
    newDeviceId: () => `device${++ids}`,
    deviceName: () => active,
    enterPhrase: async () => ({ ok: true }),
    unlock: async () => true,
    forget: async (device) => forgot.push(device),
    chainStatus: async (folder) => {
      await statusGate;
      return cloud.status(active, folder);
    },
    resolveCycleFolder: async (folder) => {
      await statusGate;
      physicalSelection = true;
      folder = resolvedReplica(folder);
      return { folder, status: cloud.status(active, folder) };
    },
    write: async (folder, scope, payload) => {
      if (!physicalSelection) folder = resolvedReplica(folder);
      const id = `file${++ids}`;
      cloud.change(active, path.join(folder, "chain", scope, id), Buffer.from(payload));
      if (JSON.parse(payload).kind === "snapshot") onSnapshot?.(folder);
      return id;
    },
    read: async (folder, scope, known) => {
      if (!physicalSelection) folder = resolvedReplica(folder);
      const directory = path.join(folder, "chain", scope);
      const present = cloud.files(active, directory);
      const files = present.filter((id) => !known.includes(id)).map((id) => ({
        id, payload: fs.readFileSync(cloud.location(active, path.join(directory, id)), "utf8"),
      }));
      return { files, pending: [], present, damaged: [] };
    },
    remove: async (folder, scope, ids) => {
      if (!physicalSelection) folder = resolvedReplica(folder);
      for (const id of ids) cloud.change(active, path.join(folder, "chain", scope, id), null);
    },
    attemptSyncDeletion: async (id) => {
      const doc = JSON.parse(shell.docs.get("sync.json"));
      assert.equal(doc.enabled, false);
      assert.ok(doc.syncDeleteNotices.some((notice) => notice.id === id));
      deleteAttempts.push(id);
      if (deleteUnavailable) throw new Error("The container is unavailable");
      for (const root of ["/legacy", "/container"]) {
        const aside = path.join(root, "retired-chain");
        cloud.retire(active, path.join(root, "chain"), aside);
        deleteBoundary?.(root);
        cloud.change(active, path.join(root, "deleted"), Buffer.from("chain-identity"));
        cloud.change(active, aside, null);
      }
      return true;
    },
    sealLocal: async (text) => `sealed:${text}`,
    openLocal: async (text) => text.slice(7),
    readPasswords: async () => [],
  },
};

const shell = await import("../test-native/index.ts");
const { useBrowser } = await import("../../test-fixtures/workspace/legacyWorkspace.ts");
const engineFor = (id) => import(`./engine.ts?cutover-replica-${id}`);
const settle = async () => {
  for (let i = 0; i < 12; i++) await new Promise((resolve) => setImmediate(resolve));
};

function setup(t, mac) {
  cloud = new ReplicaCloud();
  const directory = cloud.root;
  t.after(() => fs.rmSync(directory, { force: true, recursive: true }));
  active = mac;
  forgot.length = 0;
  deleteAttempts = [];
  deleteUnavailable = false;
  statusGate = undefined;
  physicalSelection = false;
  onSnapshot = undefined;
  deleteBoundary = undefined;
  shell.docs.clear();
  useBrowser.getState().hydrate({});
  useBrowser.setState({ bookmarksReady: { default: true } });
}

test("an older reader keeps its chain through reordered cutover and an upgraded reader resets only on deletion", async (t) => {
  setup(t, "second");
  const engine = await engineFor("follower");
  engine.startSync();
  assert.ok("ok" in await engine.turnOnSync("/legacy"));
  await engine.syncNow();
  const device = JSON.parse(shell.docs.get("sync.json")).deviceId;
  cloud.deliver("first");
  cloud.deliver("old");
  cloud.change("first", "/legacy/intent", Buffer.from("intent"));
  for (const file of cloud.files("first", "/legacy/chain")) {
    cloud.change("first", path.join("/container/chain", file),
      fs.readFileSync(cloud.location("first", path.join("/legacy/chain", file))));
  }
  cloud.change("first", "/container/ready", Buffer.from("ready"));
  cloud.change("first", "/legacy/ready", Buffer.from("ready"));
  cloud.deliver("old", (name) => name === "/legacy/ready");
  assert.equal(cloud.oldStatus("old", "/legacy"), "ok");
  cloud.deliver("second", (name) => name === "/legacy/ready");
  await engine.syncNow();
  assert.equal(engine.useSync.getState().status, "updated");
  assert.equal(JSON.parse(shell.docs.get("sync.json")).deviceId, device);
  assert.deepEqual(forgot, []);

  cloud.change("first", "/legacy/deleted", Buffer.from("deleted"));
  cloud.deliver("second", (name) => name === "/legacy/deleted");
  await engine.syncNow();
  assert.equal(engine.useSync.getState().status, "reset");
  assert.deepEqual(forgot, [device]);
  cloud.deliver("old", () => true, true);
  assert.equal(cloud.oldStatus("old", "/legacy"), "ok");
});

test("a root or chain placeholder requests hydration without clearing the legacy installation", async (t) => {
  setup(t, "second");
  const engine = await engineFor("placeholders");
  engine.startSync();
  assert.ok("ok" in await engine.turnOnSync("/legacy"));
  await engine.syncNow();
  cloud.deliver("first");
  for (const item of ["/legacy/chain", "/legacy"]) {
    const backup = path.join(path.dirname(item), `retained-${path.basename(item)}`);
    cloud.rename("first", item, backup);
    const placeholder = path.join(path.dirname(item), `.${path.basename(item)}.icloud`);
    cloud.change("first", placeholder, Buffer.alloc(0));
    cloud.deliver("second", (name) => name === item || name === placeholder, true);
    await engine.syncNow();
    assert.equal(engine.useSync.getState().status, "offline");
    assert.deepEqual(cloud.downloads.at(-1), ["second", item]);
    assert.deepEqual(forgot, []);
    cloud.rename("first", backup, item);
    cloud.change("first", placeholder, null);
    cloud.deliver("second");
    await engine.syncNow();
    assert.equal(engine.useSync.getState().enabled, true);
  }
});

test("Delete before or after observing the fence targets both copies and preserves retry on failure", async (t) => {
  for (const adopted of [false, true]) {
    await t.test(String(adopted), async (subtest) => {
      setup(subtest, "second");
      const engine = await engineFor(`delete-${adopted}`);
      engine.startSync();
      assert.ok("ok" in await engine.turnOnSync(adopted ? "/container" : "/legacy"));
      await engine.syncNow();
      cloud.change("first", "/legacy/chain/app/late", Buffer.from("late"));
      cloud.change("first", "/container/chain/app/copied", Buffer.from("copied"));
      cloud.change("first", "/container/ready", Buffer.from("ready"));
      cloud.change("first", "/legacy/ready", Buffer.from("ready"));
      cloud.deliver("second", (name) => adopted || !name.endsWith("/ready"));
      deleteUnavailable = true;
      await engine.stopSync({ deleteData: true });
      assert.equal(engine.useSync.getState().enabled, false);
      assert.equal(forgot.length, 1);
      const notices = JSON.parse(shell.docs.get("sync.json")).syncDeleteNotices;
      assert.equal(notices.length, 1);
      assert.deepEqual(deleteAttempts, [notices[0].id]);
      assert.ok("ok" in await engine.turnOnSync("/new-chain"));
      await engine.stopSync();
      await settle();
      assert.deepEqual(deleteAttempts, [notices[0].id]);
      deleteUnavailable = false;
      await globalThis.acTestNativeModules.SolaraSyncAdapter.attemptSyncDeletion(notices[0].id);
      assert.equal(engine.useSync.getState().enabled, false);
      assert.equal(cloud.files("second", "/legacy/chain").length, 0);
      assert.equal(cloud.files("second", "/container/chain").length, 0);
      assert.equal(cloud.oldStatus("second", "/legacy"), "missing");
    });
  }
});

test("Delete commits Off while a provider status call is stalled", async (t) => {
  setup(t, "second");
  const engine = await engineFor("stalled-stop");
  engine.startSync();
  assert.ok("ok" in await engine.turnOnSync("/legacy"));
  await engine.syncNow();
  let release;
  statusGate = new Promise((resolve) => { release = resolve; });
  const cycle = engine.syncNow();
  await settle();
  const stopping = engine.stopSync({ deleteData: true });
  try {
    await settle();
    assert.equal(JSON.parse(shell.docs.get("sync.json")).enabled, false);
  } finally {
    release();
    await cycle;
  }
  await stopping;
  assert.equal(engine.useSync.getState().status, "off");
});

test("a route switch between snapshot and prune keeps compaction on one physical replica", async (t) => {
  setup(t, "second");
  const engine = await engineFor("compaction");
  engine.startSync();
  assert.ok("ok" in await engine.turnOnSync("/legacy"));
  await engine.syncNow();
  const at = Date.now() - 3_600_001;
  const ids = Array.from({ length: 42 }, (_, i) => `oldfile${i}`);
  for (const [i, id] of ids.entries()) {
    const log = Buffer.from(JSON.stringify({ v: 1, kind: "log", device: "peer", seq: i + 1, at, ops: [] }));
    for (const folder of ["/legacy", "/container"]) cloud.change(active, `${folder}/chain/app/${id}`, log);
  }
  let snapshot = false;
  onSnapshot = (folder) => {
    assert.equal(folder, "/legacy");
    snapshot = true;
    cloud.change(active, "/container/ready", Buffer.from("ready"));
  };
  await engine.syncNow();
  assert.equal(snapshot, true);
  assert.equal(ids.some((id) => cloud.files(active, "/legacy/chain/app").includes(id)), false);
  assert.ok(ids.every((id) => cloud.files(active, "/container/chain/app").includes(id)));
});

test("retirement delivery moves writes from a stale older replica into the aside", async (t) => {
  setup(t, "second");
  cloud.change("second", "/legacy/chain/app/before", Buffer.from("old value"));
  cloud.deliver("old");
  cloud.retire("second", "/legacy/chain", "/legacy/retired-chain");
  cloud.change("old", "/legacy/chain/app/late", Buffer.from("late old writer"));
  cloud.deliver("second", (name) => name.endsWith("/late"));
  assert.equal(cloud.oldStatus("second", "/legacy"), "missing");
  assert.deepEqual(cloud.files("second", "/legacy/retired-chain/app").sort(), ["before", "late"]);
  cloud.deliver("old", (name) => name === "/legacy/chain");
  assert.equal(cloud.oldStatus("old", "/legacy"), "missing");
});

test("crash after legacy retirement leaves the container visible for a separate retry", async (t) => {
  setup(t, "second");
  const engine = await engineFor("crash-between-copies");
  engine.startSync();
  assert.ok("ok" in await engine.turnOnSync("/legacy"));
  await engine.syncNow();
  cloud.change(active, "/container/chain/app/copied", Buffer.from("copied"));
  cloud.deliver("old");
  deleteBoundary = (root) => {
    assert.equal(root, "/legacy");
    throw new Error("crash between retirement steps");
  };
  await engine.stopSync({ deleteData: true });
  assert.equal(engine.useSync.getState().status, "off");
  assert.equal(cloud.oldStatus(active, "/legacy"), "missing");
  assert.equal(cloud.oldStatus(active, "/container"), "ok");
  cloud.deliver("old", (name) => name.includes("/deleted"));
  assert.equal(cloud.oldStatus("old", "/legacy"), "ok");
  deleteBoundary = undefined;
  assert.equal(await globalThis.acTestNativeModules.SolaraSyncAdapter.attemptSyncDeletion(deleteAttempts[0]), true);
  assert.equal(cloud.oldStatus(active, "/container"), "missing");
});
