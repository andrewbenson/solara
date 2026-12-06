import { requireWorkspaceReplica, replicaDetached } from "./replicaMode";
import { guardBookmarkWrite, protectBookmarkReplica } from "./bookmarkProjection";
import {
  encodeCommand,
  installPageReportWriter,
  freezeNativeStore,
  nativeCatchUp,
  nativeDispatch,
  nativeSnapshot,
  nativeStoreModulePresent,
  nativeStoreStatus,
  onForeignCommit,
  useNativeSyncOrigins,
  type DispatchResponse,
  type StoreCommand,
  type StoreEffect,
  type StorePatch,
} from "@solara/store";
import { syncRedesign } from "../sync/redesignSwitch";
import { applyingFromSync, asSyncOrigin, asUserChange } from "./syncOrigin";
import type { BrowserState, HydrateData } from "./browser";
import { COMMAND_PRELUDES, runEffects, WORKSPACE_COMMANDS, workspaceFromPatch, workspaceFromSnapshot, workspaceHydration } from "./nativeWorkspace";

type Replica = {
  getState(): BrowserState;
  setState(partial: Partial<BrowserState>): void;
  subscribe(listener: (s: BrowserState, prev: BrowserState) => void): () => void;
};

const WORKSPACE_SLICES = [
  "profiles", "profileOrder", "orphanedProfileData", "windows", "windowOrder", "tabs", "groups", "splits", "peeks", "closedTabs", "closedWindows",
  "closedGroups", "deletedGroups", "cleanedTabs", "privateCleanedTabs", "privateSiteMutes", "parkedPins", "pinChoices", "pinSync", "find",
  "selection", "selectionAnchors", "windowUi",
] as const;
const COMMAND_ONLY_SLICES: ReadonlySet<string> = new Set(["find", "selection", "selectionAnchors", "windowUi"]);
const WRITABLE_UI_KEYS = ["focusedWindowId", "focusOrder", "lastProfileId"] as const;
const UI_KEYS = [...WRITABLE_UI_KEYS, "appDark"] as const;

let active = false;
let handedOff = false;
let safeMode: "option" | "failedLaunches" | null = null;
let appliedRev = 0;
let syncOriginsAtStart = false;
let taggingSyncOrigins = false;
let busyWrites = 0;
let forwardedWrites = 0;
export const nativeForwardedWrites = () => forwardedWrites;
export const nativeBusyWrites = () => busyWrites;
export const nativeOriginsKnown = () => !active || taggingSyncOrigins;
let applying = 0;
let replica: Replica | null = null;
let stopListening: (() => void) | null = null;
let replicaGeneration = 0;
let replicaCleanups: (() => void)[] = [];
const replicaObservers = new Set<() => () => void>();
const wrappedReplicas = new WeakSet<Replica>();

function detachReplica() {
  replicaGeneration++;
  const stop = stopListening;
  stopListening = null;
  replica = null;
  const cleanups = replicaCleanups;
  replicaCleanups = [];
  stop?.();
  for (const cleanup of cleanups) cleanup();
}

function startReplicaObserver(start: () => () => void, generation: number) {
  if (!replica || replicaGeneration !== generation) return;
  const stop = start();
  if (replicaGeneration === generation) replicaCleanups.push(stop);
  else stop();
}

export function whileReplicaAttached(start: () => () => void) {
  if (replicaObservers.has(start)) return;
  replicaObservers.add(start);
  startReplicaObserver(start, replicaGeneration);
}

export const nativeStoreActive = () => active;
export function nativeOwnsWorkspace() {
  if (!active || !replicaDetached) return active;
  const status = nativeStoreStatus();
  return status.active && !status.frozen;
}
export const dataFolderHandedOff = () => handedOff;
export const nativeSafeMode = () => safeMode !== null;
export const nativeSafeModeAfterFailedLaunches = () => safeMode === "failedLaunches";
export const nativeStoreRev = () => appliedRev;

export function startNativeStore(): { active: boolean; reason?: string; modulePresent: boolean } {
  const status = nativeStoreStatus();
  active = status.active && status.frozen !== true;
  handedOff = !status.active && status.handedOff === true;
  safeMode = status.safeMode ?? null;
  if (status.syncRedesign !== undefined) syncRedesign.on = status.syncRedesign;
  syncOriginsAtStart = syncRedesign.on;
  taggingSyncOrigins = active && syncRedesign.on && useNativeSyncOrigins(true);
  const modulePresent = nativeStoreModulePresent();
  if (active) return { active: true, modulePresent };
  detachReplica();
  return { active: false, reason: status.active ? "the native store is frozen" : status.reason, modulePresent };
}

export function standDown() {
  freezeNativeStore();
  active = false;
  detachReplica();
}

export function hydrateFromNative(store: Replica): boolean {
  requireWorkspaceReplica("hydrate");
  if (!nativeOwnsWorkspace()) return false;
  const snapshot = nativeSnapshot();
  if (!snapshot) return false;
  appliedRev = snapshot.rev;
  withApplier(() => store.setState(workspaceFromSnapshot(store.getState(), snapshot.data)));
  return true;
}


export function withApplier<T>(run: () => T): T {
  applying++;
  try {
    return run();
  } finally {
    applying--;
  }
}

function applyPatch(patch: StorePatch) {
  const s = replica!.getState();
  const next = workspaceFromPatch(s, patch);
  if (Object.keys(next).length) withApplier(() => replica!.setState(next));
}

function applySnapshot(data: Record<string, unknown>) {
  const s = replica!.getState();
  const next = workspaceFromSnapshot(s, data, { keepLocal: true });
  withApplier(() => replica!.setState(next));
}

const BUSY_EFFECT_RETRY_MS = 50;

function afterApplied(effects: StoreEffect[] | undefined, rev = appliedRev) {
  if (!effects?.length || !replica) return;
  const store = replica;
  for (const effect of effects) {
    try {
      withApplier(() => runEffects([{ ...effect, rev }], () => store.getState(), (partial) => store.setState(partial)));
    } catch (error) {
      if (!(error instanceof NativeStoreBusy)) throw error;
      const generation = replicaGeneration;
      setTimeout(() => {
        if (generation === replicaGeneration) asSyncOrigin(() => afterApplied([effect], rev));
      }, BUSY_EFFECT_RETRY_MS);
    }
  }
}

function inPatchOrigin<T>(patch: StorePatch, apply: () => T): T {
  if (patch.sync) return asSyncOrigin(apply);
  return patch.bridge ? apply() : asUserChange(apply);
}

function applyResponse(response: DispatchResponse | null, fromSync = applyingFromSync()) {
  if (!response || !replica) return;
  if (response.snapshot) {
    appliedRev = Math.max(appliedRev, response.rev);
    (fromSync ? asSyncOrigin : asUserChange)(() => applySnapshot(response.snapshot!));
    return;
  }
  for (const patch of response.patches ?? []) {
    if (patch.rev <= appliedRev) continue;
    appliedRev = patch.rev;
    inPatchOrigin(patch, () => applyPatch(patch));
  }
  appliedRev = Math.max(appliedRev, response.rev);
}

export class NativeStoreBusy extends Error {
  constructor() {
    super("a user transaction is open in the native store; sync retries from fresh state");
  }
}

function dispatchCommands(commands: StoreCommand | StoreCommand[], acceptedOnly = false): DispatchResponse | null {
  if (!nativeOwnsWorkspace()) return null;
  if (syncRedesign.on !== syncOriginsAtStart) throw new Error("syncRedesign changed after startNativeStore; set it before the native store starts");
  const fromSync = applyingFromSync();
  const response = nativeDispatch(commands, appliedRev, { fromSync: taggingSyncOrigins && fromSync, includeUpdates: !replicaDetached });
  if (!acceptedOnly || (!response.busy && !response.error)) applyResponse(response, fromSync);
  if (response.busy) {
    busyWrites++;
    throw new NativeStoreBusy();
  }
  if (!acceptedOnly || !response.error) afterApplied(response.effects, response.rev);
  if (response.error) {
    const listed = Array.isArray(commands) ? commands : [commands];
    if (listed.some(({ name }) => name === "createProfile" || name === "updateProfile" || name === "deleteProfile" || name === "hydrate" || name === "applyState")) throw new Error(response.error);
    console.warn("The native store refused", commands, response.error);
  }
  return response;
}

export function nativeWrite(commands: StoreCommand | StoreCommand[]): DispatchResponse | null {
  return dispatchCommands(commands);
}

export function confirmNativeProfileDeletion(id: string) {
  if (!nativeStoreModulePresent()) throw new Error("Profile deletion requires the native confirmation ledger. This build cannot safely delete a profile.");
  const response = nativeWrite({ name: "deleteProfile", args: [id] });
  if (!response?.effects?.some((effect) => effect.type === "profileDeleted" && effect.profileId === id)) {
    throw new Error("The native store could not confirm profile deletion. Retry when it is available.");
  }
}

export function nativeWriteWhenFree(command: StoreCommand) {
  try {
    nativeWrite(command);
  } catch (error) {
    if (!(error instanceof NativeStoreBusy)) throw error;
    const generation = replicaGeneration;
    setTimeout(() => {
      if (generation === replicaGeneration) asSyncOrigin(() => nativeWriteWhenFree(command));
    }, BUSY_EFFECT_RETRY_MS);
  }
}

export function nativeTransaction(run: () => void) {
  nativeWrite({ name: "beginTransaction", args: [] });
  try {
    run();
  } finally {
    nativeWrite({ name: "endTransaction", args: [] });
  }
}

function sameJSON(a: unknown, b: unknown) {
  return a === b || JSON.stringify(a) === JSON.stringify(b);
}

function wrapActions(store: Replica) {
  const s = store.getState() as unknown as Record<string, unknown>;
  const wrapped: Record<string, unknown> = {};
  for (const name of WORKSPACE_COMMANDS) {
    if (typeof s[name] !== "function") continue;
    const prelude = COMMAND_PRELUDES.get(name);
    wrapped[name] = (...args: unknown[]) => {
      if ((name === "deleteProfile" || name === "createProfile" || name === "updateProfile" || name === "reorderProfiles") && nativeSafeMode()) return (s[name] as (...a: unknown[]) => unknown)(...args);
      if (name === "updateSettings" && applyingFromSync()) args[1] = { ...(args[1] as object | undefined), fromSync: true };
      prelude?.(...args);
      const response = nativeWrite(encodeCommand(name, args));
      return response?.result;
    };
  }
  wrapped.hydrate = (data: HydrateData) => {
    const response = dispatchCommands(encodeCommand("hydrate", [data]), true);
    if (!response || response.error) return;
    withApplier(() => store.setState(workspaceHydration(store.getState(), data)));
  };
  withApplier(() => store.setState(wrapped as Partial<BrowserState>));
}

function ownedChanges(s: BrowserState, prev: BrowserState): Record<string, unknown> {
  const changed: Record<string, unknown> = {};
  const state = s as unknown as Record<string, unknown>;
  const before = prev as unknown as Record<string, unknown>;
  const slices = [...WORKSPACE_SLICES, "live", "settings", "downloads"];
  for (const key of slices) if (state[key] !== before[key] && !sameJSON(state[key], before[key])) changed[key] = state[key];
  if (UI_KEYS.some((k) => s.ui[k] !== prev.ui[k] && !sameJSON(s.ui[k], prev.ui[k]))) {
    changed.ui = Object.fromEntries(UI_KEYS.map((k) => [k, s.ui[k]]));
  }
  return changed;
}

export function attachReplica(store: Replica, caches: (s: BrowserState) => StoreCommand[] = () => []) {
  requireWorkspaceReplica("attach");
  if (!active) return;
  detachReplica();
  const generation = replicaGeneration;
  replica = store;
  nativeWrite({ name: "closeTransactions", args: [] });
  if (!wrappedReplicas.has(store)) {
    wrapActions(store);
    wrappedReplicas.add(store);
  }
  const stopCommits = onForeignCommit((commit) => {
    if (generation !== replicaGeneration) return;
    if (commit.rev === appliedRev + 1) {
      appliedRev = commit.rev;
      inPatchOrigin(commit.patch, () => applyPatch(commit.patch));
    } else if (commit.rev > appliedRev) {
      applyResponse(nativeCatchUp(appliedRev));
    }
    if (generation === replicaGeneration) inPatchOrigin(commit.patch, () => afterApplied(commit.effects, commit.rev));
  }, () => {
    if (generation !== replicaGeneration) return;
    active = false;
    detachReplica();
  });
  let lastCaches = new Map<string, unknown>();
  let pushingCaches = false;
  const pushCaches = (s: BrowserState) => {
    if (pushingCaches) return;
    const next = new Map<string, unknown>();
    const changed: StoreCommand[] = [];
    for (const command of caches(s)) {
      const key = command.name;
      next.set(key, command.args);
      if (!sameJSON(lastCaches.get(key), command.args)) changed.push(command);
    }
    if (!changed.length) {
      lastCaches = next;
      return;
    }
    pushingCaches = true;
    let succeeded = false;
    try {
      const response = nativeWrite(changed);
      if (response && !response.error) {
        lastCaches = next;
        succeeded = true;
      }
    } finally {
      pushingCaches = false;
    }
    if (succeeded) pushCaches(store.getState());
  };
  pushCaches(store.getState());
  const stopMirror = store.subscribe((s) => pushCaches(s));
  stopListening = () => {
    stopCommits();
    stopMirror();
  };
  for (const start of replicaObservers) startReplicaObserver(start, generation);
}

const OWNED_KEYS: ReadonlySet<string> = new Set([...WORKSPACE_SLICES, "settings", "downloads"]);

export function writeState(store: Replica, update: Partial<BrowserState> | ((s: BrowserState) => Partial<BrowserState>)) {
  requireWorkspaceReplica("writeState");
  const s = store.getState();
  protectBookmarkReplica(s);
  const partial = typeof update === "function" ? update(s) : update;
  guardBookmarkWrite(partial, s);
  if (!active || applying) return store.setState(partial);
  refuseLiveWrite(partial);
  const ownedKeys = OWNED_KEYS;
  const before = s as unknown as Record<string, unknown>;
  const owned: Record<string, unknown> = {};
  const local: Record<string, unknown> = {};
  for (const [key, value] of Object.entries(partial)) {
    if (value === before[key]) continue;
    if (COMMAND_ONLY_SLICES.has(key)) continue;
    if (ownedKeys.has(key)) owned[key] = value;
    else if (key === "ui") {
      const ui = value as BrowserState["ui"];
      if (WRITABLE_UI_KEYS.some((k) => ui[k] !== s.ui[k])) owned.ui = Object.fromEntries(WRITABLE_UI_KEYS.map((k) => [k, ui[k]]));
    } else local[key] = value;
  }
  const applyLocal = () => {
    if (!Object.keys(local).length) return;
    store.setState(local as Partial<BrowserState>);
  };
  const nativeFirst = taggingSyncOrigins && applyingFromSync();
  if (!nativeFirst) applyLocal();
  if (Object.keys(owned).length) {
    nativeWrite({ name: "applyState", args: [owned] });
    resync(store, Object.keys(owned));
  }
  if (nativeFirst) applyLocal();
}

function resync(_store: Replica, _keys: string[]) {
  applyResponse(nativeCatchUp(appliedRev));
}

function refuseLiveWrite(partial: Partial<BrowserState>) {
  if (Object.prototype.hasOwnProperty.call(partial, "live")) throw new Error("live is owned by the native store; JS writes are refused");
}

installPageReportWriter(nativeWrite);

function ownedWritePolicy(): "forward" | "refuse" {
  return __DEV__ && !applyingFromSync() ? "refuse" : "forward";
}

function forwardOwnedWrite(changed: Record<string, unknown>, s: BrowserState) {
  const caught = new Error(`${Object.keys(changed).join(", ")} changed outside the native store's applier; route the write through nativeWrite`);
  if (ownedWritePolicy() === "refuse") throw caught;
  const forwards = ((globalThis as { __nativeStoreForwards?: string[] }).__nativeStoreForwards ??= []);
  forwards.push(caught.stack ?? caught.message);
  if (forwards.length > 50) forwards.shift();
  console.warn(`${caught.message} (forwarded write ${++forwardedWrites})`);
  const forwarded = { ...changed };
  for (const key of COMMAND_ONLY_SLICES) delete forwarded[key];
  if (forwarded.ui) {
    const ui = forwarded.ui as BrowserState["ui"];
    if (WRITABLE_UI_KEYS.some((key) => !sameJSON(ui[key], s.ui[key]))) forwarded.ui = Object.fromEntries(WRITABLE_UI_KEYS.map((key) => [key, ui[key]]));
    else delete forwarded.ui;
  }
  if (Object.keys(forwarded).length) nativeWrite({ name: "applyState", args: [forwarded] });
  resync(replica!, Object.keys(changed));
}

export function guardNativeSet(
  update: Partial<BrowserState> | ((s: BrowserState) => Partial<BrowserState>),
  replace: boolean | undefined,
  get: () => BrowserState,
  set: (update: Partial<BrowserState>, replace?: boolean) => void,
) {
  requireWorkspaceReplica("setState");
  const s = get();
  protectBookmarkReplica(s);
  const partial = typeof update === "function" ? update(s) : update;
  guardBookmarkWrite(partial, s, replace);
  if (applying) {
    const held = applying;
    applying = 0;
    try {
      return set(partial, replace);
    } finally {
      applying = held;
    }
  }
  if (active) refuseLiveWrite(partial);
  if (!active || !replica) return set(partial, replace);
  const changed = ownedChanges({ ...s, ...partial }, s);
  const local: Record<string, unknown> = { ...partial };
  const owned = OWNED_KEYS;
  for (const key of owned) delete local[key];
  delete local.ui;
  delete local.live;
  if (Object.keys(changed).length) forwardOwnedWrite(changed, s);
  if (!Object.keys(local).length) return;
  const next = local as Partial<BrowserState>;
  if (!replace) return set(next, replace);
  const current = get() as unknown as Record<string, unknown>;
  const retained = Object.fromEntries([...owned].map((key) => [key, current[key]]));
  if (!next.ui) retained.ui = get().ui;
  retained.live = get().live;
  set({ ...retained, ...next } as Partial<BrowserState>, true);
}
