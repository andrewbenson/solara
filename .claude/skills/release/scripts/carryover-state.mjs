import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { DatabaseSync } from "node:sqlite";

export function workspace(data) {
  const file = join(data, "solara.sqlite");
  const legacy = () => JSON.parse(readFileSync(join(data, "session.json"), "utf8"));
  if (!existsSync(file)) return legacy();
  const db = new DatabaseSync(file, { readOnly: true });
  try {
    const settings = Object.fromEntries(db.prepare("SELECT key, value FROM setting").all().map(({ key, value }) => [key, JSON.parse(value)]));
    if (db.prepare("SELECT value FROM meta WHERE key='workspace'").get()?.value !== "1")
      return { ...legacy(), ...(Object.keys(settings).length ? { settings } : {}) };
    const profiles = Object.fromEntries(db.prepare("SELECT id, payload FROM profile").all().map(({ id, payload }) => [id, JSON.parse(payload)]));
    const profileOrder = JSON.parse(db.prepare("SELECT value FROM workspace WHERE key='profileOrder'").get().value);
    const tabs = db.prepare("SELECT payload FROM tab ORDER BY window_id, position, seq").all().map(({ payload }) => JSON.parse(payload));
    return { profiles, profileOrder, tabs, settings };
  } finally { db.close(); }
}
