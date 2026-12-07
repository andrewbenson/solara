import assert from "node:assert/strict";
import { createHash, randomBytes } from "node:crypto";
import { mkdirSync, readFileSync, readdirSync, statSync, writeFileSync } from "node:fs";
import { join as file } from "node:path";

const json = (path, value) => writeFileSync(path, JSON.stringify(value), { mode: 0o600 });
const doc = (data) => JSON.parse(readFileSync(file(data, "sync.json"), "utf8"));

export const base32 = (data) => {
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

export function seedCommitted(data, folder, trusted) {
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
