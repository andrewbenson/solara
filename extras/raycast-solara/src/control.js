import { spawn } from "node:child_process";
import { homedir } from "node:os";
import { join } from "node:path";

function run(file, args) {
  return new Promise((resolve, reject) => {
    const child = spawn(file, args, { stdio: ["ignore", "pipe", "pipe"], timeout: 35000 });
    let output = "";
    let error = "";
    child.stdout.setEncoding("utf8").on("data", (chunk) => (output += chunk));
    child.stderr.setEncoding("utf8").on("data", (chunk) => (error += chunk));
    child.on("error", () => reject(new Error("Install the solara command in Settings.")));
    child.on("close", (status) => {
      if (status !== 0) {
        reject(
          new Error(
            error.startsWith("Solara refused this.")
              ? error.trim()
              : error.startsWith("The requested item is unavailable.")
                ? "This item is unavailable. Refresh the list and check profile access."
                : "Solara is unavailable. Open Solara, turn on agent access, and add Raycast in Settings › Agents.",
          ),
        );
        return;
      }
      try {
        resolve(JSON.parse(output));
      } catch {
        reject(new Error("Invalid Solara response."));
      }
    });
  });
}

function webURL(value) {
  if (typeof value !== "string" || !/^https?:\/\//i.test(value)) throw new Error("Enter an HTTP or HTTPS URL.");
  return value;
}

function id(value) {
  if (typeof value !== "string" || !value || value.startsWith("-")) throw new Error("Target unavailable.");
  return value;
}

export function createControl(file = join(homedir(), ".local/bin/solara"), prefix = []) {
  const call = (...args) => run(file, [...prefix, "--raycast", ...args, "--json"]);
  const page = (offset, limit) => ["--offset", String(offset), "--limit", String(limit)];
  async function guarded(args, preview) {
    if (preview !== undefined && !/^[a-f0-9]{64}$/.test(preview)) throw new Error("Invalid preview.");
    const result = await call(...args, ...(preview === undefined ? ["--dry-run"] : ["--apply", "--preview", preview]));
    if (
      result.success !== true ||
      typeof result.dryRun !== "boolean" ||
      (result.dryRun ? !/^[a-f0-9]{64}$/.test(result.preview) : !preview || result.preview !== preview)
    )
      throw new Error("Solara could not verify the preview.");
    if (args[0] === "tab") {
      if (
        !Array.isArray(result.ids) ||
        (result.dryRun &&
          (!Array.isArray(result.tabs) ||
            result.tabs.length !== result.ids.length ||
            result.tabs.some((tab, i) => id(tab.id) !== result.ids[i])))
      )
        throw new Error("Incomplete tab preview.");
    }
    return result;
  }
  async function action(...args) {
    const result = await call(...args);
    if (result.success !== true) throw new Error("Solara could not complete the action.");
  }
  return {
    async tabs() {
      const { tabs, blockedProfiles } = await call("tabs");
      const windows = new Map();
      return {
        blockedProfiles,
        tabs: tabs.map((tab) => {
          if (!windows.has(tab.windowId)) windows.set(tab.windowId, windows.size + 1);
          return {
            tabId: id(tab.id),
            profileId: tab.profileId,
            windowId: tab.windowId,
            windowIndex: windows.get(tab.windowId),
            title: tab.title ?? "",
            url: tab.url ?? "",
            isPinned: tab.pinned,
            isFocused: tab.active,
          };
        }),
      };
    },
    downloads: () => call("downloads"),
    download: async (verb, target) => {
      if (!["open", "reveal", "pause", "resume", "cancel"].includes(verb)) throw new Error("Invalid download action.");
      if (/[\\/]/.test(target)) throw new Error("Target unavailable.");
      return action("download", verb, id(target));
    },
    groups: () => call("sidebar", "--groups-only"),
    renameGroup: async (target, name) =>
      action("sidebar", "edit", "group.rename", "--id", id(target), "--name=" + name, "--apply"),
    deleteGroup: (target, preview) => guarded(["group", "delete", id(target)], preview),
    cleanup: (verb, preview) => {
      if (!["close-duplicates", "sleep-idle"].includes(verb)) throw new Error("Invalid cleanup action.");
      return guarded(["tab", verb], preview);
    },
    history: (query, offset, limit) =>
      run(file, [...prefix, "--raycast", "history", "--days", "365", ...page(offset, limit), "--json", "--", query]),
    bookmarks: (query, offset, limit) => call("bookmarks", "--query=" + query, ...page(offset, limit)),
    openPage: async (row) => action("open", webURL(row.url), "--profile", id(row.profileId), "--focus"),
    search: async (query) => action("open", "--search=" + query, "--focus"),
    openAddress: async (url) => action("open", webURL(url), "--focus"),
    newPrivateWindow: async () => action("window", "new", "--private", "--focus"),
    profiles: () => call("profiles"),
    focusTab: async (tab) => action("tab", "activate", id(tab.tabId), "--focus"),
    closeTab: async (tab) => action("tab", "close", id(tab.tabId)),
    reloadTab: async (tab) => action("tab", "reload", id(tab.tabId)),
    showProfile: async (profile) => action("profile", "switch", id(profile.id), "--focus"),
    async newTab(query = "") {
      const text = query.trim();
      if (!text) return action("open", "--focus");
      if (/^https?:\/\//i.test(text)) return action("open", text, "--focus");
      if (/^[a-z][a-z0-9+.-]*:/i.test(text)) throw new Error("Enter an HTTP or HTTPS URL.");
      return action("open", "--search=" + text, "--focus");
    },
    async newWindow(options) {
      if (options?.incognito) throw new Error("Private windows are unavailable.");
      await action("window", "new", "--focus", ...(options?.profileId ? ["--profile", id(options.profileId)] : []));
    },
  };
}
