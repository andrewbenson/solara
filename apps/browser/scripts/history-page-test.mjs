import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { jsLiteral } from "../../../scripts/lib/evalArgs.mjs";
import { launchWithReactNative as launch, reporter, sleep } from "../../../scripts/lib/instance.mjs";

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
  await app.ready({ test: "return !!globalThis.expo?.modules?.SolaraPages?.devPages" });
  const page = async (text, cursor = null, limit = 100) => {
    const json = await app.eval(`return expo.modules.SolaraPages.devHistoryPage("", ${jsLiteral(text)}, ${jsLiteral(cursor)}, ${limit})`);
    return json == null ? null : JSON.parse(json);
  };
  const rows = [...distractors, ...matches];
  for (let i = 0; i < rows.length; i += 200) {
    const args = JSON.stringify({ rows: rows.slice(i, i + 200) });
    const json = await app.eval(`return expo.modules.SolaraCEF.engineCall("ac_history_import", "", ${jsLiteral(args)})`);
    assert.equal(JSON.parse(json).error, undefined);
  }
  await app.eval(`const s = ac.store.getState(); const w = Object.values(s.windows)[0];
    ac.pages.openInternalPage("history", w.id);
    return true;`);
  const native = async () => {
    const json = await app.eval("return expo.modules.SolaraPages.devPages()");
    return JSON.parse(json).pages?.find((row) => row.kind === "history");
  };

  if (mode === "--baseline" || mode === "--fallback") {
    await rep.check("baseline History filters the catalog with the old framework", async () => {
      if (mode === "--fallback") assert.equal(await page(query), null);
      const first = await until(async () => {
        const history = await native();
        return history?.shown.length === rows.length ? history : null;
      });
      assert.ok(first.shown.slice(0, 100).every((url) => url.includes("recent.example.test")));
      await app.eval(`ac.store.getState().navigate(${jsLiteral(first.tabId)}, ${jsLiteral(`solara://history?q=${encodeURIComponent(query)}`)}); return true`);
      const filtered = await until(async () => {
        const history = await native();
        return history?.shown.length === matches.length ? history : null;
      });
      assert.deepEqual(new Set(filtered.shown), new Set(matches.map((row) => row.u)));
    });
    if (mode === "--fallback") {
      await rep.check("query-only navigation keeps the selected row on the same History tab", async () => {
        const filtered = await native();
        await app.eval(`ac.store.getState().navigate(${jsLiteral(filtered.tabId)}, "solara://history"); return true`);
        const before = await until(async () => {
          const history = await native();
          return history?.query === "" && history.shown.length === rows.length ? history : null;
        });
        const selected = before.shown[0];
        assert.equal(await app.eval(`return expo.modules.SolaraPages.devHistorySelect(${jsLiteral(before.tabId)}, ${jsLiteral(selected)})`), true);
        assert.deepEqual((await native()).selected, [selected]);
        const narrower = new URL(selected).pathname;
        await app.eval(`ac.store.getState().navigate(${jsLiteral(before.tabId)}, ${jsLiteral(`solara://history?q=${encodeURIComponent(narrower)}`)}); return true`);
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
      const args = JSON.stringify({ rows: [{ u: url, t: title, n: 1, l: now + 10 }] });
      const imported = await app.eval(`return expo.modules.SolaraCEF.engineCall("ac_history_import", "", ${jsLiteral(args)})`);
      assert.equal(JSON.parse(imported).error, undefined);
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
      await app.eval(`ac.store.getState().navigate(${jsLiteral(first.tabId)}, ${jsLiteral(`solara://history?q=${encodeURIComponent(query)}`)}); return true`);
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
      const args = JSON.stringify({ rows: [{ u: oldURL, t: liveQuery, n: 1, l: now - 7200_000 }] });
      assert.equal(JSON.parse(await app.eval(`return expo.modules.SolaraCEF.engineCall("ac_history_import", "", ${jsLiteral(args)})`)).error, undefined);
      const history = await native();
      try {
        await app.eval(`
          const stream = globalThis.historyFixtureStream = { added: 0, error: null, pending: false, active: true };
          stream.timer = setInterval(() => {
            if (stream.pending) return;
            stream.pending = true;
            const u = "https://live.example.test/noise-" + stream.added;
            const args = JSON.stringify({ pages: [{ u, t: "Unrelated", v: [Date.now()] }], toleranceMs: 0 });
            expo.modules.SolaraCEF.engineCall("ac_history_add", "", args).then((json) => {
              if (JSON.parse(json).added !== 1) throw new Error("visit was not added");
              stream.added++;
            }).catch((error) => {
              stream.error = String(error);
              stream.active = false;
              clearInterval(stream.timer);
            }).finally(() => { stream.pending = false; });
          }, 25);
          return true;
        `);
        const visits = async () => {
          const stream = await app.eval("const { added, active, error } = globalThis.historyFixtureStream; return { added, active, error };");
          assert.equal(stream.error, null);
          assert.equal(stream.active, true);
          return stream.added;
        };
        const started = await until(async () => (await visits()) >= 3);
        assert.equal(started, true);
        const before = await visits();
        await app.eval(`ac.store.getState().navigate(${jsLiteral(history.tabId)}, ${jsLiteral(`solara://history?q=${liveQuery}`)}); return true`);
        await until(async () => {
          const updated = await native();
          return updated?.query === liveQuery && updated.shown.includes(oldURL);
        });
        assert.ok(await visits() > before);
        const liveMatch = JSON.stringify({ pages: [{ u: newURL, t: liveQuery, v: [Date.now() + 60_000] }], toleranceMs: 0 });
        assert.equal(JSON.parse(await app.eval(`return expo.modules.SolaraCEF.engineCall("ac_history_add", "", ${jsLiteral(liveMatch)})`)).added, 1);
        await until(async () => {
          const updated = await native();
          return updated?.shown[0] === newURL && updated.shown.includes(oldURL);
        });
        assert.ok(await visits() > before);
      } finally {
        await app.eval("clearInterval(globalThis.historyFixtureStream?.timer); return true;");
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
