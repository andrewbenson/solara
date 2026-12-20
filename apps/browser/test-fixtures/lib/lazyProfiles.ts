import { loadedProfiles, onProfileLoaded } from "@solara/solaracore";
import { watchWorkspaceProjection } from "@solara/store";
import { readWorkspace } from "../store/workspaceReads";

let loaded = new Set<string>();
const listeners = new Set<() => void>();
let generation = 0;
let admitting = false;

export const engineProfileLoaded = (engine: string) => !admitting || (liveEngines().has(engine) && loaded.has(engine));
export const onLoadedProfilesChanged = (listener: () => void) => {
  listeners.add(listener);
  return () => { listeners.delete(listener); };
};

function record(engines: string[]) {
  const live = liveEngines();
  let changed = false;
  for (const engine of engines) if (live.has(engine) && !loaded.has(engine)) {
    loaded.add(engine);
    changed = true;
  }
  if (changed) for (const listener of [...listeners]) listener();
}

function liveEngines() {
  return new Set(Object.values(readWorkspace("profiles").profiles).map((p) => p.dataId ?? p.id).map((id) => id === "default" ? "" : id));
}

export async function refreshLoadedProfiles() {
  const ticket = generation;
  const engines = await loadedProfiles();
  if (ticket === generation) record(engines);
}

export function startProfileInventory() {
  admitting = true;
  let stopped = false;
  generation++;
  const event = onProfileLoaded(({ profile }) => { if (!stopped) record([profile]); });
  const stop = watchWorkspaceProjection(({ profiles, reset }) => {
    if (reset) {
      generation++;
      loaded.clear();
    }
    if (!profiles) return;
    const live = liveEngines();
    loaded = new Set([...loaded].filter((engine) => live.has(engine)));
    if ([...live].some((engine) => !loaded.has(engine))) void refreshLoadedProfiles().catch(() => {});
  });
  void refreshLoadedProfiles().catch((error) => console.warn("[profiles] inventory unavailable", error));
  return () => {
    stopped = true;
    event.remove();
    stop();
    generation++;
    loaded.clear();
  };
}
