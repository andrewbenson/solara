import { Action, ActionPanel, Alert, confirmAlert, Icon, List, showToast, Toast } from "@raycast/api";
import { showFailureToast, usePromise } from "@raycast/utils";
import { useState } from "react";
import { client } from "./solara";
import { blocked, Empty, Refresh, tabCount, type Member } from "./management";

const tasks = [
  { verb: "close-duplicates", title: "Close Duplicate Tabs", empty: "No duplicate tabs", icon: Icon.Duplicate },
  { verb: "sleep-idle", title: "Put Idle Tabs to Sleep", empty: "No idle tabs", icon: Icon.Moon },
] as const;
type Task = (typeof tasks)[number];
type Preview = { tabs: Member[]; preview: string; blockedProfiles: number };

function Review({ task }: { task: Task }) {
  const {
    data: result,
    error,
    isLoading,
    revalidate,
  } = usePromise(async (): Promise<Preview> => client.cleanup(task.verb, undefined), []);
  const data = error ? undefined : result;
  const [busy, setBusy] = useState(false);
  const windows = [...new Set(data?.tabs.map((tab) => tab.windowId))];
  const close = task.verb === "close-duplicates";
  async function apply(plan: Preview) {
    if (busy) return;
    setBusy(true);
    try {
      const count = tabCount(plan.tabs.length);
      if (
        !(await confirmAlert({
          title: close ? `Close ${count}?` : `Put ${count} to sleep?`,
          message: "This affects all tabs in the preview.",
          primaryAction: {
            title: close ? "Close Tabs" : "Put to Sleep",
            style: close ? Alert.ActionStyle.Destructive : Alert.ActionStyle.Default,
          },
        }))
      )
        return;
      const receipt = await client.cleanup(task.verb, plan.preview);
      await revalidate();
      await showToast(
        receipt.dryRun
          ? { style: Toast.Style.Failure, title: "Tabs changed. Review the new list." }
          : {
              style: Toast.Style.Success,
              title: close ? `Closed ${tabCount(receipt.ids.length)}` : `Put ${tabCount(receipt.ids.length)} to sleep`,
            },
      );
    } catch (e) {
      await showFailureToast(e, { title: close ? "Couldn't close duplicate tabs" : "Couldn't put tabs to sleep" });
    } finally {
      setBusy(false);
    }
  }
  return (
    <List
      navigationTitle={blocked(data?.blockedProfiles) ?? task.title}
      isLoading={isLoading || busy}
      filtering={false}
      searchBarPlaceholder="Review all tabs below"
    >
      <Empty error={error} subject="tabs" title={task.empty} icon={task.icon} />
      {data && (
        <List.Section title={close ? "Tabs to Close" : "Tabs to Put to Sleep"} subtitle={tabCount(data.tabs.length)}>
          {data.tabs.map((tab) => (
            <List.Item
              key={tab.id}
              title={tab.title || tab.url}
              subtitle={tab.url}
              icon={Icon.Globe}
              accessories={[
                { text: tab.profile },
                ...(windows.length > 1 ? [{ text: `Window ${windows.indexOf(tab.windowId) + 1}` }] : []),
              ]}
              actions={
                <ActionPanel>
                  {!busy && !isLoading && (
                    <Action
                      title={task.title}
                      icon={task.icon}
                      style={close ? Action.Style.Destructive : undefined}
                      onAction={() => apply(data)}
                    />
                  )}
                  {!busy && <Refresh reload={revalidate} />}
                </ActionPanel>
              }
            />
          ))}
        </List.Section>
      )}
    </List>
  );
}

export default function Command() {
  return (
    <List searchBarPlaceholder="Search actions…">
      {tasks.map((task) => (
        <List.Item
          key={task.verb}
          title={task.title}
          subtitle={task.verb === "sleep-idle" ? "Idle for 30 minutes" : "Same address in the same window and profile"}
          icon={task.icon}
          actions={
            <ActionPanel>
              <Action.Push title="Review Tabs" icon={Icon.AppWindowList} target={<Review task={task} />} />
            </ActionPanel>
          }
        />
      ))}
    </List>
  );
}
