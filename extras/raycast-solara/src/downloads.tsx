import { Action, ActionPanel, closeMainWindow, Icon, Keyboard, List } from "@raycast/api";
import { showFailureToast, usePromise } from "@raycast/utils";
import { useEffect } from "react";
import { client } from "./solara";
import { blocked, Empty, Refresh } from "./management";

const actions = {
  open: ["Open File", Icon.Document],
  reveal: ["Show in Finder", Icon.Finder],
  pause: ["Pause Download", Icon.Pause],
  resume: ["Resume Download", Icon.Play],
  cancel: ["Cancel Download", Icon.XMarkCircle],
} as const;
type Verb = keyof typeof actions;
type Download = {
  id: string;
  filename: string;
  state: string;
  paused: boolean;
  received: number;
  total: number;
  url: string;
  actions: Verb[];
};

function progress(item: Download) {
  const state =
    item.paused && item.state === "downloading" ? "Paused" : item.state.charAt(0).toUpperCase() + item.state.slice(1);
  if (item.state !== "downloading") return state;
  const amount =
    item.total > 0
      ? `${Math.min(100, Math.floor((100 * item.received) / item.total))}%`
      : `${item.received.toLocaleString()} bytes`;
  return `${state} · ${amount}`;
}

export default function Command() {
  const {
    data: result,
    error,
    isLoading,
    revalidate,
  } = usePromise(async (): Promise<{ downloads: Download[]; blockedProfiles: number }> => client.downloads(), []);
  const data = error ? undefined : result;
  const active = data?.downloads.some((item) => item.state === "downloading" && !item.paused);
  useEffect(() => {
    if (!active || isLoading) return;
    const timer = setTimeout(() => void revalidate(), 3000);
    return () => clearTimeout(timer);
  }, [active, isLoading, revalidate]);
  async function perform(verb: Verb, item: Download) {
    try {
      await client.download(verb, item.id);
      if (verb === "open" || verb === "reveal") await closeMainWindow();
      else await revalidate();
    } catch (e) {
      await showFailureToast(e, { title: `Couldn't ${verb} the download` });
    }
  }
  return (
    <List
      navigationTitle={blocked(data?.blockedProfiles)}
      isLoading={isLoading}
      searchBarPlaceholder="Search downloads…"
    >
      <Empty error={error} subject="downloads" title="No downloads" icon={Icon.Download} />
      {data?.downloads.map((item) => (
        <List.Item
          key={item.id}
          title={item.filename || "Download"}
          icon={Icon.Download}
          keywords={[item.url]}
          accessories={[{ text: progress(item) }]}
          actions={
            <ActionPanel>
              {(Object.keys(actions) as Verb[])
                .filter((verb) => item.actions.includes(verb))
                .map((verb) => (
                  <Action
                    key={verb}
                    title={actions[verb][0]}
                    icon={actions[verb][1]}
                    style={verb === "cancel" ? Action.Style.Destructive : undefined}
                    onAction={() => perform(verb, item)}
                  />
                ))}
              {item.url && (
                <Action.CopyToClipboard title="Copy URL" content={item.url} shortcut={Keyboard.Shortcut.Common.Copy} />
              )}
              <Refresh reload={revalidate} />
            </ActionPanel>
          }
        />
      ))}
    </List>
  );
}
