type State = Record<string, unknown>;
type Fixture = { getState(): State; subscribe(listener: (state: State, previous: State) => void): () => void };

let fixture: Fixture | undefined;
let rev = 0;
let fixtureCommands: Record<string, (...args: never[]) => unknown> = {};
let dispatching = false;
const listeners = new Set<(change: Record<string, unknown>) => void>();

export function provideWorkspaceFixture(value: Fixture, commands: typeof fixtureCommands) {
  fixture = value;
  fixtureCommands = commands;
  value.subscribe((state, previous) => {
    rev++;
    const changed = (name: string) => state[name] !== previous[name];
    const tabs = state.tabs as State;
    const oldTabs = previous.tabs as State;
    const ids = [...new Set([...Object.keys(tabs), ...Object.keys(oldTabs)])];
    const profiles = state.profiles as State;
    const oldProfiles = previous.profiles as State;
    const event = {
      retiredProfiles: Object.keys(oldProfiles).filter((id) => !(id in profiles)),
      orphanedEngines: changed("orphanedProfileData") ? state.orphanedProfileData : [],
      tabs: ids.filter((id) => tabs[id] !== oldTabs[id]),
      live: changed("live") ? ids : [],
      removed: Object.keys(oldTabs).filter((id) => !(id in tabs)),
      layout: ["windows", "windowUi", "groups", "splits", "peeks", "ui"].some(changed),
      profiles: changed("profiles") || changed("orphanedProfileData"),
      groups: changed("groups"),
      settings: changed("settings"),
    };
    for (const listener of listeners) listener(event);
  });
}

function engineProfile(id: string): string {
  const state = fixture?.getState();
  const at = id.indexOf("@");
  if (id.startsWith("incognito:")) return `${at === -1 ? id : id.slice(0, at)}@${engineProfile(at === -1 ? "default" : id.slice(at + 1))}`;
  const engine = (state?.profiles as Record<string, { dataId?: string }> | undefined)?.[id]?.dataId ?? id;
  return engine === "default" ? "" : engine;
}

export const workspaceFixtureModule = {
  engineProfile,
  status: () => fixture && !dispatching ? { active: true } : { active: false, reason: "no workspace fixture" },
  flush: () => "saved",
  snapshot: () => fixture ? JSON.stringify({ rev, data: fixture.getState() }) : null,
  readWorkspaceProjection(fields: string[]) {
    const state = fixture?.getState();
    return state && JSON.stringify(Object.fromEntries(fields.map((key) => [key, state[key]])));
  },
  readTabProjection(id: string) {
    const state = fixture?.getState();
    const tab = (state?.tabs as State | undefined)?.[id];
    return tab ? JSON.stringify({ tab, live: (state?.live as State | undefined)?.[id], engine: (tab as State).engine ?? "chromium" }) : null;
  },
  dispatchCommand(json: string) {
    const request = JSON.parse(json);
    const commands = request.commands ?? request;
    const state = fixture?.getState();
    if (!state) return null;
    let result: unknown;
    dispatching = true;
    try {
      for (const { name, args } of Array.isArray(commands) ? commands : [commands]) {
        const action = fixtureCommands[name] ?? fixture?.getState()[name];
        if (typeof action === "function") result = action(...args);
      }
    } finally {
      dispatching = false;
    }
    return JSON.stringify({ rev, result });
  },
  addListener(_name: string, listener: (change: Record<string, unknown>) => void) {
    listeners.add(listener);
    return { remove: () => { listeners.delete(listener); } };
  },
};

export const explicitWorkspaceFixture = () => !dispatching && !!(globalThis as { acTestNativeModules?: Record<string, object | null> }).acTestNativeModules?.SolaraStoreAdapter;
