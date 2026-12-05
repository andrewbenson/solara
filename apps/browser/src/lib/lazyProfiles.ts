import { loadedProfiles, onProfileLoaded } from "@solara/solaracore";
import { useBrowser, type BrowserState } from "../store/browser";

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

let liveCache: { profiles: BrowserState["profiles"]; engines: Set<string> } | null = null;

function liveEngines() {
  const profiles = useBrowser.getState().profiles;
  if (liveCache?.profiles !== profiles) {
    liveCache = { profiles, engines: new Set(Object.values(profiles).map((p) => p.dataId ?? p.id).map((id) => id === "default" ? "" : id)) };
  }
  return liveCache.engines;
}

export async function refreshLoadedProfiles() {
  const ticket = generation;
  const engines = await loadedProfiles();
  if (ticket === generation) record(engines);
}

export function startProfileInventory() {
  admitting = true;
  const ticket = ++generation;
  const event = onProfileLoaded(({ profile }) => { if (ticket === generation) record([profile]); });
  const stop = useBrowser.subscribe((s, prev) => {
    if (s.profiles === prev.profiles) return;
    const live = liveEngines();
    loaded = new Set([...loaded].filter((engine) => live.has(engine)));
    if ([...live].some((engine) => !loaded.has(engine))) void refreshLoadedProfiles().catch(() => {});
  });
  void refreshLoadedProfiles().catch((error) => console.warn("[profiles] inventory unavailable", error));
  return () => {
    event.remove();
    stop();
    if (ticket === generation) {
      generation++;
      loaded.clear();
    }
  };
}
