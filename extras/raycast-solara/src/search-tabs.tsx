import { Action, ActionPanel, closeMainWindow, Icon, Keyboard, List, showToast, Toast } from "@raycast/api";
import { showFailureToast } from "@raycast/utils";
import { closeTab, focusTab, reloadTab, useTabs, type Tab } from "./solara";
import { hostOf } from "./scripts";

export default function Command() {
  const { isLoading, data: result, error, revalidate } = useTabs();
  const data = error ? undefined : result;
  const windowCount = new Set(data?.tabs.map((tab) => tab.windowId)).size;

  return (
    <List
      navigationTitle={
        data?.blockedProfiles
          ? `${data.blockedProfiles} blocked profile${data.blockedProfiles === 1 ? "" : "s"}`
          : undefined
      }
      isLoading={isLoading}
      searchBarPlaceholder="Search tabs…"
    >
      {error ? (
        <List.EmptyView
          icon={Icon.Warning}
          title="Couldn't read Solara's tabs"
          description="Check Solara Settings › Agents and the installed command."
        />
      ) : (
        <List.EmptyView icon={Icon.AppWindowList} title="No open tabs" />
      )}
      {data?.tabs.map((tab) => (
        <List.Item
          key={`${tab.windowId}-${tab.tabId}`}
          title={tab.title || (tab.url ? hostOf(tab.url) : "New Tab")}
          subtitle={tab.url ? hostOf(tab.url) : undefined}
          keywords={tab.url ? [tab.url] : undefined}
          icon={tab.url ? Icon.Globe : Icon.Plus}
          accessories={[
            ...(tab.isPinned ? [{ icon: Icon.Pin, tooltip: "Pinned" }] : []),
            ...(tab.isFocused ? [{ tag: "Active" }] : []),
            ...(windowCount > 1 ? [{ text: `Window ${tab.windowIndex}` }] : []),
          ]}
          actions={
            <ActionPanel>
              <Action
                title="Switch to Tab"
                icon={Icon.ArrowRight}
                onAction={async () => {
                  try {
                    await closeMainWindow();
                    await focusTab(tab);
                  } catch (e) {
                    await showFailureToast(e, { title: "Couldn't switch to the tab" });
                  }
                }}
              />
              {tab.url && (
                <Action.CopyToClipboard title="Copy URL" content={tab.url} shortcut={Keyboard.Shortcut.Common.Copy} />
              )}
              <Action
                title="Close Tab"
                icon={Icon.XMarkCircle}
                style={Action.Style.Destructive}
                shortcut={{ modifiers: ["ctrl"], key: "x" }}
                onAction={() => void close(tab)}
              />
              <Action
                title="Reload Tab"
                icon={Icon.ArrowClockwise}
                onAction={async () => {
                  try {
                    await reloadTab(tab);
                    await revalidate();
                  } catch (e) {
                    await showFailureToast(e, { title: "Couldn't reload the tab" });
                  }
                }}
              />
              <Action
                title="Refresh List"
                icon={Icon.ArrowClockwise}
                shortcut={Keyboard.Shortcut.Common.Refresh}
                onAction={revalidate}
              />
            </ActionPanel>
          }
        />
      ))}
    </List>
  );

  async function close(tab: Tab) {
    try {
      await closeTab(tab);
      await revalidate();
      await showToast({ style: Toast.Style.Success, title: "Closed tab" });
    } catch (e) {
      await showFailureToast(e, { title: "Couldn't close the tab" });
    }
  }
}
