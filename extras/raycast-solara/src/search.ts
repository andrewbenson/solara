import type { createControl } from "./control.js";

export type Source = "tabs" | "bookmarks" | "history";
export type Mode = "solara" | "bookmarks" | "history";
export type Row = { title: string; url: string; tabId?: string; profileId?: string; folder?: string };
type Page = { rows: Row[]; more: boolean };
export type Results = { access?: string; query: string; blockedProfiles: number; pages: Partial<Record<Source, Page>> };
type Client = ReturnType<typeof createControl>;
const pageSize = 40;

export function address(text: string) {
  if (!text || /[\s\\]/.test(text)) return;
  const explicit = /^https?:\/\//i.test(text);
  if (!explicit && !/^(?:localhost|\[[\da-f:]+\]|[^/:?#@]+\.[^/:?#@]+)(?::\d+)?(?:[/?#]|$)/i.test(text)) return;
  try {
    const url = new URL(explicit ? text : "https://" + text);
    if (!url.username && !url.password && url.hostname) return url.href;
  } catch {
    return;
  }
}

export async function load(client: Client, mode: Mode, query: string, previous?: Results): Promise<Results> {
  if (Array.from(query).length > 256) throw new Error("Use 256 characters or fewer.");
  const pages = { ...previous?.pages };
  const sources: Source[] = mode === "solara" ? ["tabs", "bookmarks", "history"] : [mode];
  let blockedProfiles: number | undefined;
  function checkAccess(count: number) {
    if (blockedProfiles !== undefined && count !== blockedProfiles)
      throw new Error("Profile access changed. Reopen the search.");
    blockedProfiles = count;
  }
  await Promise.all(
    sources.map(async (source) => {
      const page = pages[source];
      if (page && !page.more) return;
      if (source === "tabs") {
        const result = await client.tabs();
        pages.tabs = { rows: result.tabs, more: false };
        checkAccess(result.blockedProfiles);
        return;
      }
      const before = page?.rows ?? [];
      const result = await client[source](query, before.length, pageSize + 1);
      const rows: Row[] = result[source];
      pages[source] = { rows: [...before, ...rows.slice(0, pageSize)], more: rows.length > pageSize };
      checkAccess(result.blockedProfiles);
    }),
  );
  if (previous && blockedProfiles !== undefined && previous.blockedProfiles !== blockedProfiles) {
    return load(client, mode, query);
  }
  let access: string | undefined;
  if (previous || mode === "solara" || Object.values(pages).some((page) => page.more)) {
    const result = await client.profiles();
    checkAccess(result.blockedProfiles);
    const ids: string[] = result.profiles.map((profile: { id: string }) => profile.id).sort();
    access = JSON.stringify(ids);
    if (previous && previous.access !== access) return load(client, mode, query);
    const readable = new Set(ids);
    if (Object.values(pages).some((page) => page.rows.some((row) => !row.profileId || !readable.has(row.profileId))))
      throw new Error("Profile access changed. Reopen the search.");
  }
  return { query, pages, access, blockedProfiles: blockedProfiles ?? previous?.blockedProfiles ?? 0 };
}

function key(row: Row) {
  try {
    return new URL(row.url).href;
  } catch {
    return row.url;
  }
}

export function openAddress(client: Client, result: Results, url: string) {
  const tab = result.pages.tabs?.rows.find((row) => key(row) === url);
  return tab ? client.focusTab(tab) : client.openAddress(url);
}

export function sections(result: Results) {
  const seen = new Set<string>();
  const matching = new Set<string>();
  for (const page of [result.pages.bookmarks, result.pages.history]) {
    for (const row of page?.rows ?? []) matching.add(key(row));
  }
  const filter = result.query.toLocaleLowerCase();
  const sources: Source[] = ["tabs", "bookmarks", "history"];
  return sources.map((source) => {
    const rows = (result.pages[source]?.rows ?? []).filter((row) => {
      if (!result.pages.tabs) return true;
      const url = key(row);
      if (
        source === "tabs" &&
        (!row.url ||
          (!matching.has(url) && ![row.title, row.url].some((value) => value.toLocaleLowerCase().includes(filter))))
      )
        return false;
      if (seen.has(url)) return false;
      seen.add(url);
      return true;
    });
    return { source, rows };
  });
}

export function scheduleSearch<T>(run: () => Promise<T>, success: (value: T) => void, failure: (error: Error) => void) {
  let active = true;
  const timer = setTimeout(() => {
    void run().then(
      (value) => {
        if (active) success(value);
      },
      (error) => {
        if (active) failure(error);
      },
    );
  }, 200);
  return () => {
    active = false;
    clearTimeout(timer);
  };
}
