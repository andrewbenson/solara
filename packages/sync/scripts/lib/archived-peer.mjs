import { existsSync } from "node:fs";
import { join } from "node:path";
import { jsLiteral } from "../../../../scripts/lib/evalArgs.mjs";
import { launchWithReactNative } from "../../../../scripts/lib/instance.mjs";
import { fixtureFingerprint } from "../sync-suite.mjs";

export async function archivedPeer(legacyApp, dir, env) {
  if (!existsSync(join(legacyApp, "Contents/Resources/main.jsbundle")))
    throw new Error("The archived 0.4.11 peer must include its matching embedded JS");
  const app = await launchWithReactNative(legacyApp, {
      data: dir, probe: true, js: "none", env,
      ready: { timeout: 120_000, test: 'const native = expo.modules.SolaraSettings; const state = ac.store.getState(); return !!globalThis.acSync && state.windowOrder.length > 0 && native.bookmarkWriterState().state === "owned" && !!state.bookmarksReady.default' },
    });
  if (!(await app.eval("return acSync.nativeReplicaSelected() && acSync.native.nativeSyncEnabled()"))) {
    await app.quit();
    throw new Error("B: the 0.4.11 peer did not select Swift sync");
  }
  return app;
}

export function legacySuite(app, FOLDER) {
  const evaluate = (body) => app.eval(body, { timeout: 45000 }).catch((error) => {
    if (/enterRecoveryPhrase|savePassword/.test(body)) throw new Error("The legacy credential fixture failed");
    throw error;
  });
  const call = (method, ...args) =>
    evaluate(`return ${method}(...${jsLiteral(args)});`);
  const command = (method, ...args) => call(`ac.store.getState()[${jsLiteral(method)}]`, ...args);
  const bookmark = (method, ...args) => call(`ac.bookmarks[${jsLiteral(method)}]`,
    ...(method === "addBookmark" ? args : ["default", ...args]));
  const cef = (method, ...args) => call(`expo.modules.SolaraCEF.${method}`, "", ...args);
  const view = () => evaluate(`
    const s = ac.store.getState();
    const u = acSync.useSync.getState();
    const window = s.windows[s.windowOrder[0]];
    const deviceId = acSync.doc().deviceId;
    return {
      window: window.id, active: window.activeTabIds[window.profileId], bookmarks: JSON.stringify(s.bookmarks),
      tabs: Object.values(s.tabs).map((tab) => ({ ...tab, row: tab.pinnedAsRow })),
      groups: Object.values(s.groups).filter((group) => group.pinned)
        .map((group) => ({ ...group, urls: group.tabIds.map((id) => s.tabs[id].url) })),
      settings: s.settings,
      sync: { enabled: u.enabled, status: u.status, error: u.error, pending: u.pending, deviceId,
        devices: u.devices.map((device) => ({ ...device, current: device.id === deviceId })),
        remoteTabRecords: u.remoteTabs },
    };
  `);
  return {
    view, command, bookmark,
    open: async (url = "") => command("newTab", (await view()).window, { url }),
    settings: (changes) => command("updateSettings", changes),
    recover: (phrase) => call("acSync.enterRecoveryPhrase", FOLDER, phrase),
    sync: () => call("acSync.syncNow"),
    stop: (deleteData) => call("acSync.stopSync", { deleteData }),
    history: async () => JSON.parse(await call("expo.modules.SolaraCEF.engineCall", "ac_history_query", "", null)).entries ?? [],
    deleteHistory: (url) => command("removeHistory", "default", [url]),
    addBookmark: (title, url, parentId) => bookmark("addBookmark", { profileId: "default", title, url, ...(parentId ? { parentId } : {}) }),
    passwords: async () => {
      const { passwords = [] } = await cef("listPasswords");
      return Promise.all(passwords.map(async ({ origin, username }) => {
        const { error, password: fixtureValue } = await cef("getPassword", origin, username);
        if (error || typeof fixtureValue !== "string") throw new Error("The legacy password fixture could not be read");
        return { origin: origin.replace(/\/$/, ""), username, digest: fixtureFingerprint(fixtureValue) };
      }));
    },
    changePassword: async (origin, username, secret) => {
      await cef("deletePassword", origin, username);
      await cef("savePassword", origin, username, secret);
    },
    deletePassword: (origin, username) => cef("deletePassword", origin, username),
    extensions: async (method, id, value) => {
      switch (method) {
        case "state": return JSON.parse(await call("expo.modules.SolaraCEF.engineCall", "ac_extensions_sync_state", "", null));
        case "enabled": return call("ac.extensions.setEnabled", "", id, value);
        case "pinned": return call("ac.extensions.setPinned", "", id, value);
        case "uninstall": return call("expo.modules.SolaraExtensions.uninstall", id, "");
        default: throw new Error(`Unknown legacy extension fixture action: ${method}`);
      }
    },
    folderEvidence: (scope) => evaluate(`
      const doc = acSync.doc();
      const scope = doc.profiles[${jsLiteral(scope)}].syncId;
      return acSync.native.read(doc.folder, "p:" + scope, []).then(({ files }) => ({
        batches: files.map(({ payload }) => {
          const batch = JSON.parse(payload);
          const operations = batch.ops?.map(({ k, v }) => ({ key: k, value: v })) ??
            Object.entries(batch.records ?? {}).map(([key, record]) => ({ key, value: record.v }));
          return { operations: operations.filter(({ key }) => key.startsWith("ext:")) };
        }),
      }));
    `),
    menu: async () => call("expo.modules.SolaraSidebarDrag.devSyncedDevicesMenu", (await view()).window),
  };
}
