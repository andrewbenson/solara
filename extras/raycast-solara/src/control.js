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
              : "Solara control unavailable. Check Settings > Agents.",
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

function id(value) {
  if (typeof value !== "string" || !value || value.startsWith("-")) throw new Error("Target unavailable.");
  return value;
}

export function createControl(file = join(homedir(), ".local/bin/solara"), prefix = []) {
  const call = (...args) => run(file, [...prefix, "--raycast", ...args, "--json"]);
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
