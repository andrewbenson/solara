import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import test from "node:test";
import { NativeChannel } from "./native-channel.mjs";

test("native commands use a private directory and ignore stale replies", async () => {
  const data = mkdtempSync(join(tmpdir(), "native-channel-"));
  try {
    const channel = new NativeChannel(data, () => true);
    assert.equal(statSync(channel.directory).mode & 0o777, 0o700);
    const reply = join(channel.directory, "reply.json");
    writeFileSync(reply, JSON.stringify({ id: "stale", result: 0 }));
    const pending = channel.send("snapshot");
    await assert.rejects(channel.send("ping"), /serially/);
    const request = JSON.parse(readFileSync(join(channel.directory, "request.json")));
    assert.equal(request.action, "snapshot");
    writeFileSync(reply, JSON.stringify({ id: request.id, result: { windows: [] } }));
    assert.deepEqual(await pending, { windows: [] });
  } finally {
    rmSync(data, { recursive: true, force: true });
  }
});

test("native commands stop waiting when the instance exits", async () => {
  const data = mkdtempSync(join(tmpdir(), "native-channel-"));
  try {
    const channel = new NativeChannel(data, () => false);
    await assert.rejects(channel.send("snapshot"), /instance exited/);
  } finally {
    rmSync(data, { recursive: true, force: true });
  }
});
