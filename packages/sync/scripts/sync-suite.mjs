import { hash } from "node:crypto";
import { sleep } from "../../../scripts/lib/instance.mjs";

export const fixtureFingerprint = (content) => hash("sha256", content, "hex");

export function credential(origin, username, fixtureValue) {
  return [origin.replace(/\/$/, ""), username, fixtureFingerprint(fixtureValue)].join(" ");
}

export function syncSuite(app) {
  const drive = (action, args = {}) => app.probe("sync.drive", { action, ...args }, { timeout: 45000 });
  const probe = (action, args = {}) => app.probe("sync.suite", { action, ...args }, { timeout: 45000 });
  const view = () => probe("view");
  const command = async (method, ...parameters) => (await probe("workspace", { method, parameters })).result;
  const bookmark = async (method, ...parameters) => JSON.parse((await probe("bookmarks", { method, parameters })).results)[0];
  const passwords = async () => {
    const { items } = await probe("passwords");
    if (!Array.isArray(items)) throw new Error("The native password fixture could not be read");
    return items;
  };
  const open = async (url = "") => command("newTab", (await view()).window, { url });
  return {
    view, command, bookmark, open, passwords, probe,
    words: async () => (await drive("words")).words,
    recover: (phrase) => drive("recover", { phrase }),
    sync: () => drive("syncNow"),
    create: async () => {
      const deadline = Date.now() + 10_000;
      for (;;) {
        const result = await probe("create");
        if (result.ok || result.error !== "Sync storage is unavailable." || Date.now() >= deadline) return result;
        await sleep(250);
      }
    },
    stop: (deleteData = false) => probe("stop", { deleteData }),
    history: async () => (await probe("history")).entries,
    deleteHistory: (url) => probe("deleteHistory", { url }),
    addBookmark: (title, url, parentId) => bookmark("addBookmark", { profileId: "default", title, url, ...(parentId ? { parentId } : {}) }),
    addFolder: (title) => bookmark("addBookmarkFolder", { profileId: "default", title }),
    settings: (changes) => command("updateSettings", changes),
    profile: (changes) => command("updateProfile", "default", changes),
    changePassword: async (origin, username, secret) => {
      await probe("deletePassword", { origin, username });
      return probe("savePassword", { origin, username, secret });
    },
    deletePassword: (origin, username) => probe("deletePassword", { origin, username }),
    extensions: (method, id, value) => probe("extensions", { method, ...(id ? { id } : {}), ...(value === undefined ? {} : { value }) }),
    folderEvidence: (scope) => probe("folderEvidence", { scope }),
    menu: async () => (await probe("menu")).menu,
  };
}

export async function syncSuiteReady(app, timeout = 45000) {
  const driver = syncSuite(app);
  const deadline = Date.now() + timeout;
  while (Date.now() < deadline && app.alive) {
    const state = await driver.view().catch((error) => {
      if (!["notReady", "timeout"].includes(error.code)) throw error;
      return null;
    });
    if (state?.window && state.bookmarksReady) return driver;
    await sleep(150);
  }
  throw new Error("The native sync workspace did not become ready");
}
