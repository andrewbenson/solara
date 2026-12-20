import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { historyProbe } from "../../../scripts/lib/history-probe.mjs";
import { launch, reporter, sleep } from "../../../scripts/lib/instance.mjs";

const [appPath, mode] = process.argv.slice(2);
assert.ok(appPath && [undefined, "--baseline", "--fallback"].includes(mode),
  "usage: node history-page-test.mjs <Debug Solara.app> [--baseline|--fallback]");
assert.ok(!resolve(appPath).startsWith("/Applications/"));
const scratch = mkdtempSync(join(tmpdir(), "ac-history-page-"));
const rep = reporter(join(scratch, "history-page-test.log"), { name: "history-page-test" });
const now = Date.now() - 60_000;
const distractors = Array.from({ length: 1100 }, (_, i) => ({
  u: `https://recent.example.test/${i}`, t: `Recent ${i}`, n: 1, l: now,
}));
const matches = Array.from({ length: 125 }, (_, i) => ({
  u: `https://older.example.test/${i}`, t: `Étoile ${i}`, n: 1, l: now - 3600_000,
}));
const query = "  ÉTOILE\tOLDER  ";
let app;

async function until(check) {
  const deadline = Date.now() + 15_000;
  while (Date.now() < deadline) {
    assert.ok(app.alive, "the owned app exited");
    const found = await check();
    if (found) return found;
    await sleep(100);
  }
  throw new Error("the History page did not reach the expected state");
}

try {
  app = await launch(resolve(appPath), { data: join(scratch, "data"), onboarded: true });
  const historyDriver = await historyProbe(app);
  const { page, navigate, select, seed, call } = historyDriver;
  const rows = [...distractors, ...matches];
  for (let i = 0; i < rows.length; i += 200) {
    assert.equal((await seed(rows.slice(i, i + 200))).error, undefined);
  }
  await historyDriver.open();
  const native = async () => (await historyDriver.pages()).find((row) => row.kind === "history");

  if (mode === "--baseline" || mode === "--fallback") {
    await rep.check("baseline History filters the catalog with the old framework", async () => {
      if (mode === "--fallback") assert.equal(await page(query), null);
      const first = await until(async () => {
        const history = await native();
        return history?.shown.length === rows.length ? history : null;
      });
      assert.ok(first.shown.slice(0, 100).every((url) => url.includes("recent.example.test")));
      await navigate(first.tabId, `solara://history?q=${encodeURIComponent(query)}`);
      const filtered = await until(async () => {
        const history = await native();
        return history?.shown.length === matches.length ? history : null;
      });
      assert.deepEqual(new Set(filtered.shown), new Set(matches.map((row) => row.u)));
    });
    if (mode === "--fallback") {
      await rep.check("query-only navigation keeps the selected row on the same History tab", async () => {
        const filtered = await native();
        await navigate(filtered.tabId, "solara://history");
        const before = await until(async () => {
          const history = await native();
          return history?.query === "" && history.shown.length === rows.length ? history : null;
        });
        const selected = before.shown[0];
        assert.equal(await select(before.tabId, selected), true);
        assert.deepEqual((await native()).selected, [selected]);
        const narrower = new URL(selected).pathname;
        await navigate(before.tabId, `solara://history?q=${encodeURIComponent(narrower)}`);
        const after = await until(async () => {
          const history = await native();
          return history?.query === narrower ? history : null;
        });
        assert.equal(after.tabId, before.tabId);
        assert.ok(after.shown.includes(selected));
        assert.deepEqual(after.selected, [selected]);
      });
    }
  } else {
    await rep.check("leading whitespace cannot erase a History search term", async () => {
      const result = await page(" ".repeat(600) + "nonmatching");
      assert.equal(result.rows.length, 0);
      assert.ok(result.examined <= 512);
      const paddedMatch = await page(" ".repeat(600) + "RECENT 1099");
      assert.deepEqual(paddedMatch.rows.map(({ url }) => url), [distractors.at(-1).u]);
      const overLimit = await page("a".repeat(513));
      assert.deepEqual(overLimit.rows, []);
      assert.equal(overLimit.examined, 0);
      assert.equal(overLimit.next, undefined);
    });

    await rep.check("History canonically normalizes query and titles", async () => {
      const title = "Cafe\u0301";
      const url = "https://recent.example.test/canonical";
      assert.equal((await seed([{ u: url, t: title, n: 1, l: now + 10 }])).error, undefined);
      const composedQuery = await page("É");
      assert.ok(composedQuery.rows.some((row) => row.url === url));
      const decomposedQuery = await page("E\u0301TOILE OLDER", (await page(query)).next);
      assert.equal(decomposedQuery.examined, 512);
      assert.ok(decomposedQuery.next);
      const old = await page("E\u0301TOILE OLDER", decomposedQuery.next);
      assert.equal(old.rows.length, 100);
    });

    await rep.check("History clamps page size and scans at most 512 visits per request", async () => {
      const short = await page("", null, 0);
      assert.equal(short.rows.length, 1);
      assert.equal(short.examined, 1);
      const first = await page("", null, 10_000);
      assert.equal(first.rows.length, 100);
      assert.equal(first.examined, 100);
      assert.ok(first.rows.every(({ url }) => url.includes("recent.example.test")));
      const sparse = await page(query);
      assert.deepEqual(sparse.rows, []);
      assert.equal(sparse.examined, 512);
      assert.ok(sparse.next);
    });

    await rep.check("History cursors cross dense timestamp ties without gaps or duplicates", async () => {
      const traverse = async (limit) => {
        const found = [];
        let next = null;
        for (let i = 0; i < 12; i++) {
          const batch = await page(query, next, limit);
          assert.ok(batch.examined <= 512);
          assert.ok(batch.rows.length <= limit);
          found.push(...batch.rows.map(({ url }) => url));
          if (!batch.next) return found;
          assert.notEqual(batch.next, next);
          next = batch.next;
        }
        throw new Error("pagination did not finish");
      };
      const found = await traverse(37);
      assert.equal(found.length, matches.length);
      assert.deepEqual(new Set(found), new Set(matches.map((row) => row.u)));
      assert.deepEqual(await traverse(23), found);
    });

    await rep.check("native History search finds matches beyond its first display page", async () => {
      const first = await until(async () => {
        const history = await native();
        return history?.shown.length === 100 ? history : null;
      });
      assert.ok(first.shown.every((url) => url.includes("recent.example.test")));
      await navigate(first.tabId, `solara://history?q=${encodeURIComponent(query)}`);
      const filtered = await until(async () => {
        const history = await native();
        return history?.shown.length && history.shown[0].includes("older.example.test") ? history : null;
      });
      assert.ok(filtered.shown.every((url) => url.includes("older.example.test")));
    });

    await rep.check("sparse History search completes during live visits and folds in a new match", async () => {
      const liveQuery = "sparse-stream-match";
      const oldURL = "https://older.example.test/" + liveQuery;
      const newURL = "https://live.example.test/" + liveQuery;
      assert.equal((await seed([{ u: oldURL, t: liveQuery, n: 1, l: now - 7200_000 }])).error, undefined);
      const history = await native();
      const add = (u, t, time) => call("historyAdd", { payload: { pages: [{ u, t, v: [time] }], toleranceMs: 0 } });
      let active = true;
      let added = 0;
      let error = null;
      const stream = (async () => {
        while (active) {
          await sleep(25);
          if (!active) return;
          assert.equal((await add("https://live.example.test/noise-" + added, "Unrelated", Date.now())).added, 1);
          added++;
        }
      })().catch((cause) => { error = cause; });
      try {
        const visits = () => {
          assert.equal(error, null);
          assert.equal(active, true);
          return added;
        };
        const started = await until(async () => (await visits()) >= 3);
        assert.equal(started, true);
        const before = await visits();
        await navigate(history.tabId, `solara://history?q=${liveQuery}`);
        await until(async () => {
          const updated = await native();
          return updated?.query === liveQuery && updated.shown.includes(oldURL);
        });
        assert.ok(await visits() > before);
        assert.equal((await add(newURL, liveQuery, Date.now() + 60_000)).added, 1);
        await until(async () => {
          const updated = await native();
          return updated?.shown[0] === newURL && updated.shown.includes(oldURL);
        });
        assert.ok(await visits() > before);
      } finally {
        active = false;
        await stream;
        assert.equal(error, null);
      }
    });
  }
} finally {
  await app?.quit();
}

if (rep.summary()) {
  rmSync(scratch, { recursive: true, force: true });
} else {
  process.exitCode = 1;
}
