import assert from "node:assert/strict";
import { chmodSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:net";
import { test } from "node:test";

async function peer(t, reply) {
  const { createControl } = await import("../src/control.js");
  const root = mkdtempSync("./fixture-");
  t.after(() => rmSync(root, { recursive: true, force: true }));
  mkdirSync(root + "/Control", { mode: 0o700 });
  writeFileSync(root + "/Control/raycast.key", "synthetic-raycast-only", { mode: 0o600 });
  const requests = [];
  const server = createServer((socket) => {
    let data = Buffer.alloc(0);
    socket.on("data", (chunk) => {
      data = Buffer.concat([data, chunk]);
      if (data.length < 4 || data.length < 4 + data.readUInt32BE()) return;
      const request = JSON.parse(data.subarray(4));
      assert.ok(request.key === "synthetic-raycast-only");
      requests.push([request.command, request.arguments]);
      const body = Buffer.from(JSON.stringify({ version: 1, id: request.id, ...reply(request.command) }));
      const header = Buffer.alloc(4);
      header.writeUInt32BE(body.length);
      socket.end(Buffer.concat([header, body]));
    });
  });
  const path = root + "/Control/v1.sock";
  await new Promise((resolve) => server.listen(path, resolve));
  chmodSync(path, 0o600);
  t.after(() => server.close());
  const launch = `
import os, sys
sys.path.insert(0, "${import.meta.dirname}/../../../apps/cli")
from solara_cli import cli
os.environ["SOLARA_DATA_DIR"] = "${root}"
sys.exit(cli.main())
`;
  return { root, client: createControl("python3", ["-c", launch]), requests };
}

test("search receives only visible rows and a count", async (t) => {
  const { client } = await peer(t, (name) => ({
    result:
      name === "list_tabs"
        ? {
            tabs: [{ id: "A", active: true, pinned: true, title: "Cats", url: "https://cats.invalid/", windowId: "W" }],
            blockedProfiles: 2,
          }
        : { profiles: [{ id: "P", name: "Home" }], blockedProfiles: 1 },
  }));
  const tabs = await client.tabs();
  assert.equal(tabs.blockedProfiles, 2);
  assert.equal(tabs.tabs[0].tabId, "A");
  assert.equal(tabs.tabs[0].isFocused, true);
  assert.equal(tabs.tabs[0].isPinned, true);
  const profiles = await client.profiles();
  assert.equal(profiles.blockedProfiles, 1);
  assert.equal(profiles.profiles[0].name, "Home");
});

test("switching and opening come forward and close uses the listed Solara id", async (t) => {
  const { client, requests } = await peer(t, () => ({ result: { success: true } }));
  const tab = { tabId: "A" };
  await client.focusTab(tab);
  await client.closeTab(tab);
  await client.reloadTab(tab);
  await client.showProfile({ id: "P" });
  await client.newTab("https://cats.invalid/");
  await client.newWindow({ profileId: "P" });
  assert.deepEqual(requests, [
    ["activate_tab", { id: "A", focus: true }],
    ["close_tab", { id: "A" }],
    ["reload_tab", { id: "A", bypass_cache: false }],
    ["switch_profile", { profile: "P", focus: true }],
    ["open_tab", { url: "https://cats.invalid/", background: false, focus: true }],
    ["new_window", { profile: "P", focus: true }],
  ]);
});

test("denial has no retry and private or missing targets fail closed", async (t) => {
  const { client, requests } = await peer(t, (name) =>
    name === "list_tabs"
      ? { error: { code: "denied" } }
      : { result: { profiles: [{ id: "private:1", name: "secret" }], blockedProfiles: 0 } },
  );
  await assert.rejects(client.tabs(), /Read for both Raycast and the profile/);
  await assert.rejects(client.profiles(), (error) => !String(error).includes("secret"));
  await assert.rejects(client.closeTab({ targetId: "T" }));
  await assert.rejects(client.newWindow({ incognito: true }));
  assert.equal(requests.length, 2);
});

test("no terminal fallback when Raycast access is removed", async (t) => {
  const { root, client, requests } = await peer(t, () => ({ result: { success: true } }));
  writeFileSync(root + "/Control/cli.key", "synthetic-terminal-only", { mode: 0o600 });
  rmSync(root + "/Control/raycast.key");
  await assert.rejects(client.tabs(), /unavailable/);
  assert.deepEqual(requests, []);
});

test("new window accepts no profile and new tabs accept blank, search and only web URLs", async (t) => {
  const { client, requests } = await peer(t, () => ({ result: { success: true } }));
  await client.newWindow();
  for (const query of ["file:///example", "javascript:alert(1)", "https://user@example.org"]) await assert.rejects(client.newTab(query));
  for (const query of ["", "cats", "--focus"]) await client.newTab(query);
  assert.deepEqual(requests, [
    ["new_window", { focus: true }],
    ["open_tab", { background: false, focus: true }],
    ["open_tab", { search: "cats", background: false, focus: true }],
    ["open_tab", { search: "--focus", background: false, focus: true }],
  ]);
});
