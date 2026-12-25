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
  for (const query of ["file:///example", "javascript:alert(1)", "https://user@example.org"])
    await assert.rejects(client.newTab(query));
  for (const query of ["", "cats", "--focus"]) await client.newTab(query);
  assert.deepEqual(requests, [
    ["new_window", { focus: true }],
    ["open_tab", { background: false, focus: true }],
    ["open_tab", { search: "cats", background: false, focus: true }],
    ["open_tab", { search: "--focus", background: false, focus: true }],
  ]);
});

test("paged searches use the Raycast grant and keep query text out of options", async (t) => {
  const { load } = await import("../src/search.ts");
  const rows = Array.from({ length: 41 }, (_, i) => ({
    profileId: "Work",
    title: "Page",
    url: `https://test.invalid/${i}`,
  }));
  let first = true;
  const { client, requests } = await peer(t, (name) => {
    if (name === "list_profiles") return { result: { profiles: [{ id: "Work", name: "Work" }], blockedProfiles: 2 } };
    if (name === "search_history") {
      const history = first ? rows : rows.slice(40);
      first = false;
      return { result: { history, blockedProfiles: 2 } };
    }
    if (name === "list_bookmarks")
      return { result: { bookmarks: [{ ...rows[0], folder: "Bar / Cats" }], blockedProfiles: 2 } };
    return { result: { success: true } };
  });
  const start = await load(client, "history", "--domains");
  assert.equal(start.pages.history.rows.length, 40);
  assert.equal(start.pages.history.more, true);
  const end = await load(client, "history", "--domains", start);
  assert.deepEqual(end.pages.history, { rows, more: false });
  assert.equal(end.blockedProfiles, 2);
  const saved = await load(client, "bookmarks", "Cats");
  assert.equal(saved.pages.bookmarks.rows[0].folder, "Bar / Cats");
  await client.openPage(saved.pages.bookmarks.rows[0]);
  await client.openPage(end.pages.history.rows[40]);
  await client.search("example.org");
  await client.newPrivateWindow();
  assert.deepEqual(requests, [
    ...[0, 40].flatMap((offset) => [
      ["search_history", { query: "--domains", domains: false, days: 365, offset, limit: 41 }],
      ["list_profiles", {}],
    ]),
    ["list_bookmarks", { query: "Cats", offset: 0, limit: 41 }],
    ...[0, 40].map((i) => ["open_tab", { url: rows[i].url, profile: "Work", focus: true, background: false }]),
    ["open_tab", { search: "example.org", focus: true, background: false }],
    ["new_window", { private: true, focus: true }],
  ]);
});

test("combined search promotes a folder match to its open tab and keeps each URL once", async (t) => {
  const { load, sections, address, openAddress } = await import("../src/search.ts");
  const row = { profileId: "P", title: "Example", url: "https://example.org/" };
  const second = { ...row, title: "Work", url: row.url + "two" };
  const third = { ...second, url: row.url + "three" };
  const { client, requests } = await peer(t, (name) => ({
    result: {
      list_tabs: {
        tabs: [
          { ...row, id: "T", windowId: "W" },
          { ...row, id: "T2", windowId: "W" },
        ],
        blockedProfiles: 1,
      },
      list_bookmarks: {
        bookmarks: [{ ...row, url: "https://EXAMPLE.org", folder: "Work" }, second],
        blockedProfiles: 1,
      },
      search_history: { history: [second, third], blockedProfiles: 1 },
      list_profiles: { profiles: [{ id: "P", name: "Home" }], blockedProfiles: 1 },
    }[name] ?? { success: true },
  }));
  const result = await load(client, "solara", "Work");
  assert.equal(result.blockedProfiles, 1);
  const groups = sections(result);
  assert.deepEqual(
    groups.map((group) => group.rows.map((item) => item.url)),
    [[row.url], [second.url], [third.url]],
  );
  await client.focusTab(groups[0].rows[0]);
  assert.deepEqual(requests.at(-1), ["activate_tab", { id: "T", focus: true }]);
  assert.equal(address("example.org"), row.url);
  await openAddress(client, result, address("example.org"));
  assert.deepEqual(requests.at(-1), ["activate_tab", { id: "T", focus: true }]);
  await openAddress(client, result, address("example.org/next"));
  assert.deepEqual(requests.at(-1), ["open_tab", { url: "https://example.org/next", focus: true, background: false }]);
  assert.equal(address("http://localhost:3000/x"), "http://localhost:3000/x");
  for (const text of [
    "file:///tmp",
    "javascript:alert(1)",
    "https://user@example.org",
    "two words",
    "https://example.org:99999",
  ])
    assert.equal(address(text), undefined);
});

test("typing cancels pending work and discards late successes and failures", async (t) => {
  const { scheduleSearch } = await import("../src/search.ts");
  t.mock.timers.enable({ apis: ["setTimeout"] });
  const events = [];
  const pending = Promise.withResolvers();
  const failed = Promise.withResolvers();
  const schedule = (run) =>
    scheduleSearch(
      run,
      (value) => events.push(value),
      () => events.push("failure"),
    );
  schedule(async () => events.push("early"))();
  const cancel = schedule(() => pending.promise);
  const discard = schedule(() => failed.promise);
  t.mock.timers.tick(200);
  cancel();
  discard();
  schedule(async () => "current");
  t.mock.timers.tick(200);
  pending.resolve("old");
  failed.reject(new Error("stale"));
  await Promise.resolve();
  assert.deepEqual(events, ["current"]);
});

test("private opening reports Act refusal once and never retries with another grant", async (t) => {
  const { client, requests } = await peer(t, () => ({ error: { code: "denied" } }));
  await assert.rejects(client.newPrivateWindow(), /Act for both Raycast and the profile/);
  assert.deepEqual(requests, [["new_window", { private: true, focus: true }]]);
});

test("paging after a profile is blocked discards the previous page", async (t) => {
  const { load } = await import("../src/search.ts");
  let blocked = false;
  const { client, requests } = await peer(t, (name) =>
    name === "list_profiles"
      ? { result: { profiles: [{ id: "P", name: "P" }], blockedProfiles: 0 } }
      : {
          result: {
            bookmarks: blocked ? [] : Array(41).fill({ profileId: "P", title: "Saved", url: "https://saved.invalid" }),
            blockedProfiles: blocked ? 1 : 0,
          },
        },
  );
  const initial = await load(client, "bookmarks", "");
  blocked = true;
  const refreshed = await load(client, "bookmarks", "", initial);
  assert.equal(refreshed.blockedProfiles, 1);
  assert.deepEqual(refreshed.pages.bookmarks.rows, []);
  assert.deepEqual(
    requests.map(([, args]) => args.offset),
    [0, undefined, 40, 0],
  );
});

test("paging discards cached rows when grants swap at the same blocked count", async (t) => {
  const { load } = await import("../src/search.ts");
  let profileId = "Old";
  const { client } = await peer(t, (name) => ({
    result: {
      blockedProfiles: 1,
      ...(name === "list_profiles"
        ? { profiles: [{ id: profileId, name: profileId }] }
        : { bookmarks: Array(41).fill({ profileId, title: "Saved", url: "https://saved.invalid" }) }),
    },
  }));
  const initial = await load(client, "bookmarks", "");
  profileId = "New";
  const refreshed = await load(client, "bookmarks", "", initial);
  assert.equal(refreshed.pages.bookmarks.rows.length, 40);
  assert.ok(refreshed.pages.bookmarks.rows.every((row) => row.profileId === "New"));
});

test("a grant swap during the first page cannot cache a revoked profile", async (t) => {
  const { load } = await import("../src/search.ts");
  const { client } = await peer(t, (name) => ({
    result: {
      blockedProfiles: 1,
      ...(name === "list_profiles"
        ? { profiles: [{ id: "New", name: "New" }] }
        : { bookmarks: Array(41).fill({ profileId: "Old", title: "Saved", url: "https://saved.invalid" }) }),
    },
  }));
  await assert.rejects(load(client, "bookmarks", ""), /Profile access changed/);
});

test("downloads keep Solara order and send only the listed ID for file and transfer actions", async (t) => {
  const downloads = [
    { id: "D2", state: "downloading", received: 5, total: 10, actions: ["pause", "cancel"] },
    { id: "D1", state: "finished", actions: ["open", "reveal"], url: "https://cats.invalid/" },
  ];
  const { client, requests } = await peer(t, (name) => ({
    result: name === "list_downloads" ? { downloads, blockedProfiles: 2 } : { success: true },
  }));
  assert.deepEqual(await client.downloads(), { downloads, blockedProfiles: 2 });
  for (const verb of ["open", "reveal"]) await client.download(verb, "D1");
  for (const verb of ["pause", "resume", "cancel"]) await client.download(verb, "D2");
  await assert.rejects(client.download("trash", "D1"));
  await assert.rejects(client.download("open", "/tmp/file"));
  assert.deepEqual(requests, [
    ["list_downloads", {}],
    ["open_download", { id: "D1" }],
    ["reveal_download", { id: "D1" }],
    ["pause_download", { id: "D2" }],
    ["resume_download", { id: "D2" }],
    ["cancel_download", { id: "D2" }],
  ]);
});

test("group deletion uses the command count and returns a new preview on a race", async (t) => {
  const first = "a".repeat(64);
  const second = "b".repeat(64);
  let calls = 0;
  const { client, requests } = await peer(t, (name) => {
    if (name === "list_sidebar")
      return {
        result: {
          groups: [{ id: "G", tabCount: 1 }],
          tabs: [],
          windows: [],
          folders: [],
          profiles: [],
          blockedProfiles: 1,
        },
      };
    if (name === "sidebar_edit") return { result: { success: true, dryRun: false } };
    calls++;
    return {
      result: {
        success: true,
        dryRun: calls < 3,
        tabCount: calls === 1 ? 2 : 3,
        preview: calls === 1 ? first : second,
      },
    };
  });
  assert.equal((await client.groups()).groups[0].tabCount, 1);
  await client.renameGroup("G", "--apply");
  const plan = await client.deleteGroup("G");
  assert.equal(plan.tabCount, 2);
  const changed = await client.deleteGroup("G", plan.preview);
  assert.equal(changed.dryRun, true);
  assert.equal(changed.tabCount, 3);
  assert.equal(calls, 2);
  assert.equal((await client.deleteGroup("G", changed.preview)).dryRun, false);
  assert.deepEqual(requests, [
    ["list_sidebar", { groups_only: true }],
    ["sidebar_edit", { operation: "group.rename", id: "G", name: "--apply", dry_run: false }],
    ["delete_group", { id: "G", dry_run: true }],
    ["delete_group", { id: "G", dry_run: false, preview: first }],
    ["delete_group", { id: "G", dry_run: false, preview: second }],
  ]);
});

for (const verb of ["close-duplicates", "sleep-idle"]) {
  test(verb + " sends only a confirmed preview and never retries a changed set", async (t) => {
    const token = "a".repeat(64);
    let calls = 0;
    const { client, requests } = await peer(t, () => {
      calls++;
      const id = calls === 1 ? "T" : "U";
      return {
        result: {
          success: true,
          dryRun: true,
          preview: calls === 1 ? token : "b".repeat(64),
          ids: [id],
          tabs: [{ id }],
          blockedProfiles: 1,
        },
      };
    });
    const plan = await client.cleanup(verb);
    assert.deepEqual(plan.tabs, [{ id: "T" }]);
    assert.equal(plan.blockedProfiles, 1);
    await assert.rejects(client.cleanup(verb, ""));
    const changed = await client.cleanup(verb, plan.preview);
    assert.equal(changed.dryRun, true);
    assert.deepEqual(changed.tabs, [{ id: "U" }]);
    const defaults = verb === "sleep-idle" ? { minutes: 30 } : {};
    const command = verb.replace("-", "_");
    assert.deepEqual(requests, [
      [command, { ...defaults, dry_run: true }],
      [command, { ...defaults, dry_run: false, preview: token }],
    ]);
  });
}

test("missing or incomplete tab previews fail closed", async (t) => {
  const { client, requests } = await peer(t, () => ({
    result: { success: true, dryRun: true, preview: "c".repeat(64), ids: ["T", "U"], tabs: [{ id: "T" }] },
  }));
  await assert.rejects(client.cleanup("close-duplicates"), /Incomplete/);
  assert.equal(requests.length, 1);
});
