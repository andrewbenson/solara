import assert from "node:assert/strict";
import { createCipheriv, createDecipheriv, createHmac, hkdfSync, randomBytes } from "node:crypto";
import { existsSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { base32 } from "./committed-join-fixture.mjs";

export function fixtureChainTag(entropy, label = "chain") {
  const nameKey = hkdfSync("sha256", entropy, "netnyahoo-sync/v1", "name-key", 32);
  return base32(createHmac("sha256", nameKey).update(label).digest().subarray(0, 16));
}

export function sealLocalFixture(entropy, plaintext, fileId = "state", scope = "local") {
  const key = hkdfSync("sha256", entropy, "netnyahoo-sync/v1", "file-key", 32);
  const chain = fixtureChainTag(entropy);
  const body = Buffer.from(plaintext);
  const padded = Buffer.alloc(Math.ceil((body.length + 4) / 1024) * 1024);
  padded.writeUInt32BE(body.length);
  body.copy(padded, 4);
  const nonce = randomBytes(12);
  const cipher = createCipheriv("aes-256-gcm", key, nonce);
  cipher.setAAD(Buffer.from(`NNS1${chain}/${scope}/${fileId}`));
  return Buffer.concat([Buffer.from("NNS1"), nonce, cipher.update(padded), cipher.final(), cipher.getAuthTag()]).toString("base64");
}

export function fixtureOperations(data, folder, installation) {
  const entropy = readFileSync(join(data, "sync-key-" + installation.deviceId));
  try {
    const chain = fixtureChainTag(entropy);
    const key = hkdfSync("sha256", entropy, "netnyahoo-sync/v1", "file-key", 32);
    const profiles = Object.values(installation.profiles).map(({ syncId }) => "p:" + syncId);
    return ["app", ...profiles].flatMap((scope) => {
      const tag = fixtureChainTag(entropy, "scope/" + scope);
      const directory = join(folder, chain, tag);
      if (!existsSync(directory)) return [];
      return readdirSync(directory).filter((name) => /^[a-z2-7]{26}\.nns$/.test(name)).flatMap((name) => {
        const bytes = readFileSync(join(directory, name));
        assert.equal(bytes.toString("ascii", 0, 4), "NNS1");
        const decipher = createDecipheriv("aes-256-gcm", key, bytes.subarray(4, 16));
        decipher.setAAD(Buffer.from(`NNS1${chain}/${tag}/${name.slice(0, -4)}`));
        decipher.setAuthTag(bytes.subarray(-16));
        const plain = Buffer.concat([decipher.update(bytes.subarray(16, -16)), decipher.final()]);
        const batch = JSON.parse(plain.subarray(4, 4 + plain.readUInt32BE()));
        return (batch.ops ?? []).map((op) => [scope, batch.device, op.k, op.v?.n]);
      });
    });
  } finally {
    entropy.fill(0);
  }
}

export function misnamedFixtureBatch(data, sequence) {
  const { deviceId, joinTransaction } = JSON.parse(readFileSync(join(data, "sync.json"), "utf8"));
  const key = readFileSync(join(data, `sync-key-${deviceId}`));
  assert.equal(key.length, 32);
  const scope = "app";
  const name = `sync-journal-b-006100700070-${sequence}.nns`;
  const prefix = joinTransaction ? `sync-pairing-${joinTransaction}-` : "";
  const path = join(data, prefix + name);
  const batch = { device: deviceId, seq: sequence + 1, at: Date.now(), ops: [] };
  try {
    writeFileSync(path, sealLocalFixture(key, JSON.stringify({ journal: { [scope]: [batch] } }), `state.b.${scope}.${sequence}`),
      { flag: "wx", mode: 0o600 });
    return path;
  } finally {
    key.fill(0);
  }
}


export function futureFixtureDelta(data) {
  const { deviceId, joinTransaction } = JSON.parse(readFileSync(join(data, "sync.json"), "utf8"));
  const key = readFileSync(join(data, `sync-key-${deviceId}`));
  assert.equal(key.length, 32);
  const generation = 999999;
  const prefix = joinTransaction ? `sync-pairing-${joinTransaction}-` : "";
  const path = join(data, `${prefix}sync-state-d-${deviceId}-${generation}-ff-1.nns`);
  try {
    writeFileSync(path, sealLocalFixture(key, "{}", `state.d.${deviceId}.${generation}.ff.1`), { flag: "wx", mode: 0o600 });
  } finally {
    key.fill(0);
  }
}
