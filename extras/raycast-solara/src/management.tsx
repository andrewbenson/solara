import { Action, Icon, Keyboard, List } from "@raycast/api";

export type Member = { id: string; title: string; url: string; profile: string; windowId: string };

export function blocked(count?: number) {
  return count ? `${count} blocked profile${count === 1 ? "" : "s"}` : undefined;
}

export function tabCount(count: number) {
  return `${count} tab${count === 1 ? "" : "s"}`;
}

export function Empty({ error, subject, title, icon }: { error: unknown; subject: string; title: string; icon: Icon }) {
  return error ? (
    <List.EmptyView
      icon={Icon.Warning}
      title={`Couldn't read Solara's ${subject}`}
      description="Check Solara Settings › Agents and the installed command."
    />
  ) : (
    <List.EmptyView icon={icon} title={title} />
  );
}

export function Refresh({ reload }: { reload: () => void }) {
  return (
    <Action
      title="Refresh List"
      icon={Icon.ArrowClockwise}
      shortcut={Keyboard.Shortcut.Common.Refresh}
      onAction={reload}
    />
  );
}
