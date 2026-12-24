import { Action, ActionPanel, closeMainWindow, Icon, Keyboard, List } from "@raycast/api";
import { showFailureToast } from "@raycast/utils";
import { useEffect, useState } from "react";
import { address, openAddress, load, scheduleSearch, sections, type Mode, type Results } from "./search";
import { client } from "./solara";

const titles = { tabs: "Open Tabs", bookmarks: "Bookmarks", history: "History" };
const icons = { tabs: Icon.AppWindow, bookmarks: Icon.Bookmark, history: Icon.Clock, solara: Icon.MagnifyingGlass };
const placeholders = {
  bookmarks: "Search bookmarks by title, address, or folder…",
  history: "Search history by title or address…",
  solara: "Search tabs, bookmarks, and history, or enter an address…",
};

async function perform(action: () => Promise<void>) {
  try {
    await closeMainWindow();
    await action();
  } catch (error) {
    await showFailureToast(error, { title: "Couldn’t open the page" });
  }
}

export function SearchList({ mode }: { mode: Mode }) {
  const [request, setRequest] = useState<{ query: string; previous?: Results }>({ query: "" });
  const [result, setResult] = useState<Results>();
  const [error, setError] = useState<Error>();
  const [loading, setLoading] = useState(true);
  useEffect(
    () =>
      scheduleSearch(
        () => load(client, mode, request.query, request.previous),
        (data) => {
          setResult(data);
          setLoading(false);
        },
        (reason) => {
          setResult(undefined);
          setError(reason);
          setLoading(false);
        },
      ),
    [mode, request],
  );

  function search(query: string, previous?: Results) {
    setError(undefined);
    setLoading(true);
    setRequest({ query: query.trim(), previous });
  }

  const count = result?.blockedProfiles;
  const query = mode === "solara" && result ? request.query : "";
  const url = address(query);
  const more = result && Object.values(result.pages).some((page) => page.more);
  return (
    <List
      isLoading={loading}
      filtering={false}
      onSearchTextChange={(text) => search(text)}
      navigationTitle={count ? `${count} blocked profile${count === 1 ? "" : "s"}` : undefined}
      searchBarPlaceholder={placeholders[mode]}
    >
      {!loading && (
        <List.EmptyView
          icon={error ? Icon.Warning : icons[mode]}
          title={error ? "Couldn’t search Solara" : request.query ? "No matching pages" : "No pages to show"}
          description={
            error?.message ??
            (request.query ? "Try another title or address." : "Pages from profiles with Read access appear here.")
          }
        />
      )}
      {result &&
        sections(result).map(
          ({ source, rows }) =>
            rows.length > 0 && (
              <List.Section key={source} title={titles[source]}>
                {rows.map((row, index) => (
                  <List.Item
                    key={`${source}-${index}-${row.url}`}
                    title={row.title || row.url}
                    subtitle={row.title ? row.url : undefined}
                    accessories={row.folder ? [{ text: row.folder, tooltip: row.folder }] : []}
                    icon={icons[source]}
                    actions={
                      <ActionPanel>
                        <Action
                          title={row.tabId ? "Switch to Tab" : "Open in Solara"}
                          icon={Icon.ArrowRight}
                          onAction={() => perform(() => (row.tabId ? client.focusTab(row) : client.openPage(row)))}
                        />
                        <Action.CopyToClipboard
                          title="Copy Address"
                          content={row.url}
                          shortcut={Keyboard.Shortcut.Common.Copy}
                        />
                        <Action
                          title="Refresh List"
                          icon={Icon.ArrowClockwise}
                          shortcut={Keyboard.Shortcut.Common.Refresh}
                          onAction={() => search(request.query)}
                        />
                      </ActionPanel>
                    }
                  />
                ))}
              </List.Section>
            ),
        )}
      {query && (
        <List.Section title="Web">
          <List.Item
            title={`Search for “${query}”`}
            icon={Icon.MagnifyingGlass}
            actions={
              <ActionPanel>
                <Action title="Search Web" onAction={() => perform(() => client.search(query))} />
              </ActionPanel>
            }
          />
          {url && result && (
            <List.Item
              title={`Open ${url}`}
              icon={Icon.Globe}
              actions={
                <ActionPanel>
                  <Action title="Open in Solara" onAction={() => perform(() => openAddress(client, result, url))} />
                </ActionPanel>
              }
            />
          )}
        </List.Section>
      )}
      {more && !loading && (
        <List.Item
          title="Load More Results"
          icon={Icon.ChevronDown}
          actions={
            <ActionPanel>
              <Action title="Load More Results" onAction={() => search(request.query, result)} />
            </ActionPanel>
          }
        />
      )}
    </List>
  );
}
