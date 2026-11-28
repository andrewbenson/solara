import { liveInitialReplica, onLiveReplica, type LiveReplica } from "@solara/settings";
import { liveCommand } from "./command";

const initial = (() => {
  try { return liveInitialReplica(); }
  catch { return { revision: 0 }; }
})();

let latestReplica = initial;
const snapshotListeners = new Set<(replica: LiveReplica) => void>();

export function onLiveSnapshot(listener: (replica: LiveReplica) => void): () => void {
  snapshotListeners.add(listener);
  listener(latestReplica);
  return () => snapshotListeners.delete(listener);
}

export function applyLiveReplica(replica: LiveReplica): void {
  if (replica.revision <= latestReplica.revision) return;
  latestReplica = replica;
  for (const listener of snapshotListeners) listener(replica);
}

onLiveReplica(applyLiveReplica);
try { applyLiveReplica(liveInitialReplica()); } catch {}

export async function dismissAlert(occurrence: string) {
  const result = await liveCommand("dismissAlert", { occurrence });
  if (result.revision > latestReplica.revision) {
    try { applyLiveReplica(liveInitialReplica()); } catch {}
  }
  return result;
}
