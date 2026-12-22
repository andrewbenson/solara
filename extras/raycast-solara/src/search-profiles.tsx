import { Action, ActionPanel, closeMainWindow, Icon, Keyboard, List } from "@raycast/api";
import { showFailureToast } from "@raycast/utils";
import { newWindow, showProfile, useProfiles } from "./solara";

export default function Command() {
  const { isLoading, data: result, error, revalidate } = useProfiles();
  const data = error ? undefined : result;

  return (
    <List
      navigationTitle={
        data?.blockedProfiles
          ? `${data.blockedProfiles} blocked profile${data.blockedProfiles === 1 ? "" : "s"}`
          : undefined
      }
      isLoading={isLoading}
      searchBarPlaceholder="Search profiles…"
    >
      {error ? (
        <List.EmptyView
          icon={Icon.Warning}
          title="Couldn't read Solara's profiles"
          description="Check Solara Settings › Agents and the installed command."
        />
      ) : (
        <List.EmptyView icon={Icon.PersonCircle} title="No profiles" />
      )}
      {data?.profiles.map((profile) => (
        <List.Item
          key={profile.id}
          title={profile.name}
          icon={Icon.PersonCircle}
          actions={
            <ActionPanel>
              <Action
                title="Switch to Profile"
                icon={Icon.ArrowRight}
                onAction={() => void run(() => showProfile(profile), "Couldn't switch to the profile")}
              />
              <Action
                title="Open in New Window"
                icon={Icon.AppWindow}
                shortcut={{ modifiers: ["cmd"], key: "return" }}
                onAction={() => void run(() => newWindow({ profileId: profile.id }), "Couldn't open a new window")}
              />
              <Action
                title="Reload Profiles"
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
}

async function run(action: () => Promise<void>, failure: string) {
  try {
    await closeMainWindow();
    await action();
  } catch (e) {
    await showFailureToast(e, { title: failure });
  }
}
