import {
  Action,
  ActionPanel,
  Alert,
  closeMainWindow,
  confirmAlert,
  Form,
  Icon,
  List,
  useNavigation,
} from "@raycast/api";
import { showFailureToast, usePromise } from "@raycast/utils";
import { client } from "./solara";
import { blocked, Empty, Refresh, tabCount, type Member } from "./management";

type Group = { id: string; name: string; color: string | null; profileId: string; tabCount: number; tabIds: string[] };
type Sidebar = { groups: Group[]; profiles: { id: string; name: string }[]; tabs: Member[]; blockedProfiles: number };
const colors: Record<string, string> = {
  grey: "#8E8E93",
  blue: "#4C8DF6",
  red: "#E5534B",
  yellow: "#E3B341",
  green: "#3FB06C",
  pink: "#DB61A2",
  purple: "#9B6CF0",
  cyan: "#35B8C6",
  orange: "#EE8434",
};

function Rename({ group, reload }: { group: Group; reload: () => void }) {
  const { pop } = useNavigation();
  async function save({ name }: { name: string }) {
    try {
      if (!name.trim()) throw new Error("Enter a group name.");
      await client.renameGroup(group.id, name.trim());
      pop();
      reload();
    } catch (e) {
      await showFailureToast(e, { title: "Couldn't rename the group" });
    }
  }
  return (
    <Form
      actions={
        <ActionPanel>
          <Action.SubmitForm title="Rename Group" onSubmit={save} />
        </ActionPanel>
      }
    >
      <Form.TextField id="name" title="Name" defaultValue={group.name} />
    </Form>
  );
}

function Members({ group, tabs, count }: { group: Group; tabs: Map<string, Member>; count: number }) {
  return (
    <List navigationTitle={blocked(count) ?? group.name} searchBarPlaceholder="Search tabs…">
      <List.EmptyView icon={Icon.AppWindowList} title="No open tabs" />
      {group.tabIds.map((id) => {
        const tab = tabs.get(id);
        return (
          tab && (
            <List.Item
              key={id}
              title={tab.title || tab.url || "New Tab"}
              subtitle={tab.url}
              icon={tab.url ? Icon.Globe : Icon.Plus}
              actions={
                <ActionPanel>
                  <Action
                    title="Switch to Tab"
                    icon={Icon.ArrowRight}
                    onAction={async () => {
                      try {
                        await closeMainWindow();
                        await client.focusTab({ tabId: id });
                      } catch (e) {
                        await showFailureToast(e, { title: "Couldn't switch to the tab" });
                      }
                    }}
                  />
                </ActionPanel>
              }
            />
          )
        );
      })}
    </List>
  );
}

export default function Command() {
  const { data: result, error, isLoading, revalidate } = usePromise(async (): Promise<Sidebar> => client.groups(), []);
  const data = error ? undefined : result;
  const profiles = new Map(data?.profiles.map((p) => [p.id, p.name]));
  const tabs = new Map(data?.tabs.map((t) => [t.id, t]));
  async function remove(group: Group) {
    try {
      let plan = await client.deleteGroup(group.id, undefined);
      while (plan.dryRun) {
        if (!Number.isSafeInteger(plan.tabCount) || plan.tabCount < 1)
          throw new Error("Refresh the group and try again.");
        const yes = await confirmAlert({
          title: `Delete “${plan.name || "Untitled Group"}”?`,
          message: `This will close ${tabCount(plan.tabCount)} in this group.`,
          primaryAction: { title: "Delete Group", style: Alert.ActionStyle.Destructive },
        });
        if (!yes) return;
        plan = await client.deleteGroup(group.id, plan.preview);
      }
      await revalidate();
    } catch (e) {
      await showFailureToast(e, { title: "Couldn't delete the group" });
    }
  }
  return (
    <List
      navigationTitle={blocked(data?.blockedProfiles)}
      isLoading={isLoading}
      searchBarPlaceholder="Search tab groups…"
    >
      <Empty error={error} subject="tab groups" title="No tab groups" icon={Icon.Folder} />
      {data?.groups.map((group) => (
        <List.Item
          key={group.id}
          title={group.name || "Untitled Group"}
          subtitle={profiles.get(group.profileId)}
          keywords={[profiles.get(group.profileId) ?? "", group.color ?? ""]}
          icon={
            group.color && colors[group.color]
              ? { source: Icon.CircleFilled, tintColor: colors[group.color] }
              : Icon.Circle
          }
          accessories={[{ text: tabCount(group.tabCount) }]}
          actions={
            <ActionPanel>
              <Action.Push
                title="Show Tabs"
                icon={Icon.AppWindowList}
                target={<Members group={group} tabs={tabs} count={data.blockedProfiles} />}
              />
              <Action.Push
                title="Rename Group"
                icon={Icon.Pencil}
                target={<Rename group={group} reload={revalidate} />}
              />
              <Action
                title="Delete Group"
                icon={Icon.Trash}
                style={Action.Style.Destructive}
                onAction={() => remove(group)}
              />
              <Refresh reload={revalidate} />
            </ActionPanel>
          }
        />
      ))}
    </List>
  );
}
