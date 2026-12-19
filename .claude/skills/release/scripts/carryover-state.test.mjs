import assert from "node:assert/strict";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";
import test from "node:test";
import { workspace } from "./carryover-state.mjs";

test("carryover follows workspace ownership across migration and rejects corrupt native rows", (t) => {
  const data = mkdtempSync(join(tmpdir(), "carryover-"));
  t.after(() => rmSync(data, { recursive: true }));
  writeFileSync(join(data, "session.json"), '{"tabs":[],"settings":{"appearance":"light"}}');
  assert.equal(workspace(data).settings.appearance, "light");
  const db = new DatabaseSync(join(data, "solara.sqlite"));
  try {
    db.exec(`CREATE TABLE meta(key,value);
      CREATE TABLE setting(key,value);
      INSERT INTO setting VALUES ('appearance','"dark"');`);
    assert.equal(workspace(data).settings.appearance, "dark");
    db.exec(`INSERT INTO meta VALUES ('workspace','1');
      CREATE TABLE workspace(key,value);
      INSERT INTO workspace VALUES ('profileOrder','["default"]');
      CREATE TABLE profile(id,payload);
      INSERT INTO profile VALUES ('default','{"name":"Personal"}');
      CREATE TABLE tab(seq,window_id,position,payload);
      INSERT INTO tab VALUES (1,'w1',0,'{"profileId":"default","url":"http://127.0.0.1/"}');`);
    const saved = workspace(data);
    assert.equal(saved.profiles[saved.profileOrder[0]].name, "Personal");
    assert.equal(saved.tabs[0].url, "http://127.0.0.1/");
    db.exec("UPDATE tab SET payload='broken'");
    assert.throws(() => workspace(data), SyntaxError);
  } finally { db.close(); }
});
