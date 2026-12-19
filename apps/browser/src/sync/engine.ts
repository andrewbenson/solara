import { watchWorkspaceProjection } from "@solara/store";
import { onSyncHistoryReady } from "../lib/history";
import { readWorkspace } from "../store/workspaceReads";
import { runWorkspaceCommand } from "../store/workspaceCommands";
import { profileAccent } from "../lib/theme";
import { quitGeneration, listDocuments as listStoredDocuments, readDocument as readStoredDocument, removeDocument as removeStoredDocument, saveDocument as saveStoredDocument, saveDocumentIfCurrent, writeDocument as writeStoredDocument, writeDocumentIfCurrent } from "@solara/shell";
import {
  canonical,
  adapterLogPrefix,
  ApplyRefusal,
  Clock,
  emptyScope,
  folderTransport,
  restoreJournal,
  pull,
  syncScope,
  SyncNative,
  visible,
  writtenSeq,
  type Adapter,
  type Extraction,
  type ExtensionsAdapter,
  type FolderInfo,
  type LocalKind,
  type LogFile,
  type Op,
  type PhraseResult,
  type ScopeState,
  type Transport,
  hlcWall,
} from "@solara/sync";
import { bookmarkWriterState, onBookmarkProjectionChanged, onBookmarkWriterState, setBookmarkSyncLinks } from "@solara/settings";
import { create } from "zustand";
import { nativeBusyWrites, nativeOwnsWorkspace, nativeSafeMode } from "../store/nativeStore";
import { persistenceRefused } from "../lib/persistLatch";
import { engineProfileLoaded, onLoadedProfilesChanged } from "../lib/lazyProfiles";
import { engineProfile, isIncognitoProfile } from "../store/model";
import { DEFAULT_PROFILE_ID, DEFAULT_SETTINGS, ownSetting } from "../store/settings";
import { ownTheme } from "../store/profiles";
import type { Profile } from "../store/types";
import { fromLegacy } from "../legacy";
import {
  bookmarksAdapter,
  applySyncedProfilePatch,
  deviceAdapter,
  deviceTabsAdapter,
  historyAdapter,
  historyExpired,
  inTodaysNames,
  passwordsAdapter,
  profilesAdapter,
  settingsAdapter,
  settingsToReapply,
  sharedDataAdapter,
  SYNCED_SETTINGS,
  type DeviceRecord,
  type DeviceTabs,
  type ProfileRecord,
  legacyThemeOf,
  profileThemesAdapter,
  developerModeAdapter,
  themeAngleKey,
  themeFromRecord,
  type ShareRecord,
} from "./adapters";
import { pinnedAreaAdapters } from "./pinned";
import { extensionsAdapterFor, extensionSyncAvailable, probeExtensionSync, watchExtensionIntents } from "./extensions";
import { syncRedesign } from "./redesignSwitch";
import { ledgerFromNewerVersion, ledgerPasswordsAdapter, ledgerPauseReason, migrateLedger, type HeldPasswords, type LedgerPause } from "./ledgerPasswords";
import { editJournal, noteInStep, noteSeen, prunableSeen, pruneSeen } from "./journalHost";
import { choice, digest } from "./notes";
import { isObject, readableBatch, readableScope } from "./readable";
import { applyDelta, BATCH_PREFIX, batchName, batchPart, DELTA_PREFIX, deltaName, deltaOf, deltaPart, newEpoch, parseBatchName, parseDeltaName, writtenOf, type DeltaName, type Written } from "./stateDeltas";

import { bootstrapValid, evidenceOf, installationValid, planCurrent, priorStateOf, receiptMatches, replicaValid, sameInstallation, type BindingPlan, type Bootstrap, type BootstrapReplica, type PairingInstallation, type PairingNative, type PairingOperation, type PairingRequest } from "./pairingBootstrap";

export type { PairingInstallation, PairingNative, PairingOperation, PairingReceipt, PairingRequest } from "./pairingBootstrap";

type DataType = "bookmarks" | "history" | "tabs" | "pinned" | "passwords" | "extensions" | "settings";

export const DATA_TYPES: { id: DataType; title: string; description: string }[] = [
  { id: "bookmarks", title: "Bookmarks", description: "Each synced profile’s bookmarks bar and other bookmarks." },
  { id: "history", title: "History", description: "The last 90 days." },
  { id: "tabs", title: "Open Tabs", description: "Your other devices’ tabs show in the tab overflow menu." },
  { id: "pinned", title: "Pinned Tabs and Groups", description: "Pinned tabs and pinned tab groups." },
  { id: "passwords", title: "Passwords", description: "Saved passwords. Turning sync off never removes them from this Mac." },
  { id: "extensions", title: "Extensions", description: "Extensions from the Chrome Web Store, whether they’re on, and whether they’re pinned." },
  { id: "settings", title: "Settings", description: "Search engine, appearance, tab and keyboard settings." },
];

type ProfileLink = {
  syncId: string;
  enabled: boolean;
  retire?: boolean;
  themeAdopting?: true;
};

type SyncDoc = {
  v: 1 | 2;
  checkpointFormat?: 1;
  bootstrap?: Bootstrap;
  joinTransaction?: string;
  installation?: PairingInstallation;
  stopGeneration?: number;
  stopCleanupFolder?: string;
  stopCleanupPrior?: string;
  syncDeleteNotices?: SyncDeleteNotice[];
  stoppedDevice?: string;
  enabled: boolean;
  folder: string | null;
  customSyncFolder?: boolean;
  icloudMovedFolder?: string;
  deviceId: string | null;
  clock: string | null;
  types: Record<DataType, boolean>;
  profiles: Record<string, ProfileLink>;
  scopes: Record<string, ScopeState>;
  lastSyncedAt: number | null;
  setupAt: number | null;
  joining: boolean;
  seqs?: Record<string, number>;
  retired?: Record<string, number>;
  rebuilding?: string[];
  removing?: ProfileRemoval[];
};

type ProfileRemoval = { root: string; ids: string[]; h: Record<string, string> };

const DOC = "sync.json";
const STATE = "sync-state.nns";
const JOURNAL = "sync-journal.nns";
const APP_SCOPE = "app";
const CYCLE_MS = 15_000;
const AFTER_EDIT_MS = 3_000;
const AFTER_BUSY_MS = 400;

const defaultTypes = (): Record<DataType, boolean> => ({ bookmarks: true, history: true, tabs: true, pinned: true, passwords: true, extensions: true, settings: true });

const emptyDoc = (): SyncDoc => ({
  v: 1,
  enabled: false,
  folder: null,
  deviceId: null,
  clock: null,
  types: defaultTypes(),
  profiles: {},
  scopes: {},
  lastSyncedAt: null,
  setupAt: null,
  joining: false,
});

export type SyncStatus = "off" | "starting" | "updating" | "updated" | "stalled" | "offline" | "locked" | "reset" | "unavailable";

type SyncedDevice = { id: string; name: string; lastSeen: number | null; current: boolean; version?: string };
export type RemoteTabs = { deviceId: string; name: string; tabs: { url: string; title: string }[] };
type RemoteProfile = { syncId: string; name: string; color: Profile["color"]; icon: string | null; sharesWith?: { name: string; added: boolean }; waiting?: true; removal?: { ids: string[]; names: string[]; token: string } };

type SyncUi = {
  status: SyncStatus;
  enabled: boolean;
  folder: string | null;
  types: Record<DataType, boolean>;
  profiles: Record<string, ProfileLink>;
  lastSyncedAt: number | null;
  error: string | null;
  pending: number;
  devices: SyncedDevice[];
  remoteTabs: Record<string, RemoteTabs[]>;
  remoteProfiles: RemoteProfile[];
  heldPasswords: Record<string, number>;
  passwordsError: string | null;
};

export const useSync = create<SyncUi>(() => ({
  status: SyncNative ? "off" : "unavailable",
  enabled: false,
  folder: null,
  types: defaultTypes(),
  profiles: {},
  lastSyncedAt: null,
  error: null,
  pending: 0,
  devices: [],
  remoteTabs: {},
  remoteProfiles: [],
  heldPasswords: {},
  passwordsError: null,
}));

let doc: SyncDoc = emptyDoc();
let savedJson = "";
let metadataLoaded = false;
let started = false;
const typePreferences: Partial<Record<DataType, boolean>> = {};
const profilePreferences = new Map<string, { syncId: string; enabled: boolean }>();
let pairingNative: PairingNative | null = null;
let pairingAdmitted = false;
let pairingReadyAcknowledged = false;
let pairingReplica: BootstrapReplica | null = null;
let pairingAdmission: { request: PairingRequest; installation: PairingInstallation | null; generation: number; host: PairingNative } | null = null;
let pairingWrites: Promise<void> = Promise.resolve();
let pairingRecovery: Promise<void> | null = null;
let pairingCompleting = false;
let cycleFinished: Promise<void> = Promise.resolve();
let finishCycle: (() => void) | null = null;
let bootstrapRead: { generation: number; replica: BootstrapReplica; clock: Clock; promise: Promise<Set<string>>; settled: boolean } | null = null;
const PAIRING_RECOVERY = "Sync needs recovery in a version of Solara that supports this joining transaction. Nothing has been sent.";
const pairingPending = () => doc.v === 2 && (!pairingReadyAcknowledged || (doc.bootstrap?.phase !== "ready" && doc.bootstrap?.phase !== "onboarding-completed"));
const localName = (name: string) => doc.v === 2 && doc.joinTransaction && (name === STATE || name === JOURNAL || name.startsWith(DELTA_PREFIX) || name.startsWith(BATCH_PREFIX)) ? `sync-pairing-${doc.joinTransaction}-${name}` : name;
const readDocument = (name: string) => readStoredDocument(localName(name));
const writeDocument = (name: string, text: string) => {
  if (persistenceRefused()) return;
  writeStoredDocument(localName(name), text);
};
const saveDocument = (name: string, text: string) => {
  if (persistenceRefused()) return Promise.resolve(false as const);
  return saveStoredDocument(localName(name), text);
};
const removeDocument = (name: string) => {
  if (persistenceRefused()) return;
  removeStoredDocument(localName(name));
};
const listDocuments = (prefix: string) => {
  const mapped = localName(prefix);
  const names = listStoredDocuments(mapped);
  return names && names.map((name) => mapped === prefix ? name : prefix + name.slice(mapped.length));
};
const copyJson = <T>(value: T): T => JSON.parse(JSON.stringify(value)) as T;

let running = false;
let again = false;
let timer: ReturnType<typeof setTimeout> | undefined;
let busyBackoff = 0;
let forcePasswords = false;
let cycleForcesPasswords = false;
let locked = false;
let loaded = true;
let newerFormat = false;
const NATIVE_CHECKPOINT = "This installation requires the native sync engine. You can still stop sync.";
const NEWER_FORMAT = "This Mac's sync settings were saved by a newer version of Solara. Update Solara to keep syncing.";
const PASSWORDS_FROM_NEWER_VERSION = "Passwords aren't syncing: a newer version of Solara saved this Mac's password records. Update Solara to sync passwords again.";
const passwordsRefused = () => syncRedesign.on && doc.types.passwords && ledgerFromNewerVersion();
const PASSWORDS_LEDGER_UNREADABLE = "Passwords aren't syncing: Solara can't read this Mac's password sync records. Everything else keeps syncing.";
const PASSWORDS_LEDGER_OLDER = "Passwords aren't syncing: this Mac's password sync records need updating and the update didn't finish.";
const PASSWORD_PAUSES: Record<LedgerPause, string> = {
  newer: PASSWORDS_FROM_NEWER_VERSION,
  older: PASSWORDS_LEDGER_OLDER,
  unreadable: PASSWORDS_LEDGER_UNREADABLE,
  unwritable: PASSWORDS_LEDGER_UNREADABLE,
};
const passwordEngineProfiles = () => {
  const s = readWorkspace("profiles");
  return Object.entries(doc.profiles).filter(([id, l]) => l.enabled && !l.retire && s.profiles[id] && !s.profiles[id]!.dataId).map(([id]) => engineProfile(id));
};
let nativePasswordUi: { ledgerPause: LedgerPause | null; heldPasswords: Record<string, number> } | undefined;
const passwordsPause = () => {
  if (nativeReplicaSelected() && !pairingPending()) {
    const reason = doc.enabled && doc.types.passwords ? nativePasswordUi?.ledgerPause : undefined;
    return reason ? PASSWORD_PAUSES[reason] : null;
  }
  const reason = syncRedesign.on && doc.types.passwords ? ledgerPauseReason(passwordEngineProfiles()) : null;
  return reason ? PASSWORD_PAUSES[reason] : null;
};
const SEALED_PASSWORD_FAULT = "Sync stopped on an internal fault: a pw: value didn't open with this Mac's sync key, so nothing was sent.";
const sealedPasswordFault = (error: unknown) => ((error as { code?: unknown } | null)?.code === "ERR_SEALED_PASSWORDS" ? SEALED_PASSWORD_FAULT : null);
const sealingPasswords = () => syncRedesign.on && !!SyncNative?.useSealedPasswords && !!SyncNative.checkSealed && !!SyncNative.saveSealedPassword && !!SyncNative.migrateLedger;
let recordsKnown = false;
let journalRefused = false;
const SESSION_UNREADABLE = "Sync is paused because Solara couldn't read its saved session. Nothing from this window is sent to your other Macs.";
const SAFE_MODE = "Sync is paused because Solara opened in safe mode. Nothing from this window is sent to your other Macs.";
const publishStalled = (error: unknown) => {
  if (!persistenceRefused()) publishUi({ status: "stalled", error: errorText(error) });
};
const syncHeld = () => {
  if (persistenceRefused()) return SESSION_UNREADABLE;
  if (nativeSafeMode()) return SAFE_MODE;
  return nativeOwnsWorkspace() ? null : SESSION_UNREADABLE;
};
let stopping = false;
let turningOn = false;
let phraseEntry: Promise<PhraseResult> | null = null;
let generation = 0;
let loading: Promise<void> | null = null;
let unverified = new Set<string>();
let unverifiedSince = 0;
let firstLooks = new Map<string, Set<string>>();
type Delivered = Map<string, Set<string>>;
let freshDelivered = new Map<string, Delivered>();
let revivalBatches = new Map<string, LogFile[]>();
type Rebuild = { since: number; settled?: string[]; noted?: Record<string, Record<string, string>> };
type Guarded = ScopeState & { rebuild?: Rebuild; heldOutbox?: Op[]; rebuildBaseline?: unknown };
const openRebuild = (): Rebuild => ({ since: Date.now() });
let baselines = new Map<string, Map<string, Map<string, string>>>();
const DOWNLOAD_GIVE_UP_MS = 86_400_000;
const FRESH_WAITS_FOR_DOWNLOADS_MS = 600_000;
const EDITABLE_WHILE_UNREADABLE = new Set(["pw:"]);
let forceRequests = 0;
const passwordAdapters = new Map<string, Adapter>();
const extensionAdapters = new Map<string, ExtensionsAdapter>();

let recoveringNativeState = false;
let nativeCheckpointOnly = false;
let nativePreferenceWrites = Promise.resolve(true);
type NativePreferenceEdit =
  | { field: "typeEnabled"; type: DataType; value: boolean }
  | { field: "profileEnabled"; profileId: string; syncId: string; value: boolean }
  | { field: "themeAdopting"; profileId: string; syncId: string; value: undefined }
  | { field: "folder"; value: string };
let pendingNativePreferences: { edits: NativePreferenceEdit[]; generation: number; settle: ((saved: boolean) => void)[] } | undefined;

type SyncDeleteNotice = { id: string; folder: string; tag?: string; identity?: string; container?: string };

type DiskSyncMetadata = Omit<SyncDoc, "v"> & { v: number };

function logicalSyncDocument(saved: DiskSyncMetadata): SyncDoc {
  if (isObject(saved) && saved.enabled === true && saved.checkpointFormat === 1) {
    if (saved.v === 3) return { ...saved, v: 1 };
    if (saved.v === 4) return { ...saved, v: 2 };
  }
  return saved as SyncDoc;
}

function diskSyncMetadata(fields: Omit<SyncDoc, "scopes">): string {
  if (fields.enabled && fields.checkpointFormat === 1) return JSON.stringify({ ...fields, v: fields.v === 2 ? 4 : 3 });
  const { checkpointFormat: _format, ...metadata } = fields;
  return JSON.stringify(metadata);
}

function load() {
  if (recoveringNativeState) return;
  try {
    const json = readDocument(DOC);
    if (json) {
      const raw = JSON.parse(json) as DiskSyncMetadata;
      const saved = logicalSyncDocument(raw);
      const refused = !isObject(saved) || (saved.v !== 1 && (saved.v !== 2 || !bootstrapValid(saved)))
        || (raw.enabled === true && raw.checkpointFormat === 1 && raw.v === saved.v);
      nativeCheckpointOnly = !refused && raw.v !== saved.v && !nativeReplicaSelected();
      newerFormat = refused || nativeCheckpointOnly;
      if (!refused) doc = { ...emptyDoc(), ...saved, types: { ...defaultTypes(), ...saved.types }, scopes: {} };
      if (!newerFormat) loadRemovals();
    }
    savedJson = json ?? "";
    metadataLoaded = true;
  } catch (error) {
    newerFormat = true;
    metadataLoaded = true;
    console.warn("[sync] couldn't read sync.json", error);
  }
}

type Journal = Record<string, LogFile[]>;
let journal: Journal = {};
let legacyJournal = new Set<LogFile>();
let legacyJournalOnDisk = false;

let stateGeneration: DeltaName | null = null;
let deltasSupported: boolean | null = null;
const writesDeltas = () => (deltasSupported ??= listDocuments(DELTA_PREFIX) !== null);
let highestGeneration = 0;
let written: Written | null = null;
let deltasWritten = { bytes: 0, files: 0 };
let compactedAt = 0;
let compactNext = false;
let stateCleared = true;
let stateEra = 0;
const COMPACT_BYTES = 1_000_000;
const COMPACT_FILES = 200;
const COMPACT_MS = 3_600_000;

const sealLocal = (text: string, kind: LocalKind, part?: string) =>
  sealingPasswords() ? SyncNative!.sealLocal(text, kind, part) : part === undefined ? SyncNative!.sealLocal(text) : SyncNative!.sealLocal(text, undefined, part);

async function openSealed<T>(name: string, kind: LocalKind, fallback: T, part?: string): Promise<Opened<T>> {
  const sealed = readDocument(name);
  const opening = !sealed ? null : sealingPasswords() ? SyncNative?.openLocal(sealed, kind, part) : part === undefined ? SyncNative?.openLocal(sealed) : SyncNative?.openLocal(sealed, undefined, part);
  const json = await opening;
  try {
    if (json) return { value: JSON.parse(json) as T, opened: true, refused: false };
  } catch {}
  return { value: fallback, opened: false, refused: !!sealed };
}

const removeAll = (prefix: string, unless: (name: string) => boolean = () => false) => {
  for (const name of listDocuments(prefix) ?? []) if (!unless(name)) removeDocument(name);
};

type Opened<T> = { value: T; opened: boolean; refused: boolean };
type Listed<Id, T> = { name: string; id: Id | null; read: Opened<T> | null }[];

function replayDeltas(saved: Record<string, unknown>, scopes: SyncDoc["scopes"], opened: boolean, deltas: Listed<DeltaName, unknown> | null) {
  const n = saved["~n"];
  const epoch = saved["~epoch"];
  stateGeneration = null;
  highestGeneration = typeof n === "number" ? n : 0;
  deltasSupported = deltas !== null;
  if (!deltas) return { gap: false };
  if (!opened || typeof n !== "number" || typeof epoch !== "string" || saved["~device"] !== doc.deviceId || !doc.deviceId) {
    for (const { name } of deltas) removeDocument(name);
    return { gap: false };
  }
  const ours: { id: DeltaName; read: Opened<unknown> | null }[] = [];
  let gap = false;
  for (const { name, id, read } of deltas) {
    if (!id) gap = true;
    else if (id.device !== doc.deviceId || id.n < n - 1) removeDocument(name);
    else if (id.n > n || (id.n === n && id.epoch !== epoch)) {
      gap = true;
      highestGeneration = Math.max(highestGeneration, id.n);
    } else if (id.n === n) ours.push({ id, read });
  }
  ours.sort((a, b) => a.id.g - b.id.g);
  let g = 0;
  for (const { id, read } of ours) {
    if (id.g !== g + 1 || !read?.opened || !applyDelta(scopes, read.value)) {
      gap = true;
      break;
    }
    g = id.g;
  }
  stateGeneration = { device: doc.deviceId, n, epoch, g };
  return { gap };
}

function journalFiles(listed: Listed<{ scope: string; seq: number }, { journal?: unknown }>): { batches: Journal; refused: boolean } {
  const batches: Journal = {};
  let refused = false;
  for (const { name, id, read } of listed) {
    if (!id || !read) {
      removeDocument(name);
      continue;
    }
    if (!read.opened) {
      if (sealingPasswords()) refused = true;
      else removeDocument(name);
      continue;
    }
    const list = isObject(read.value.journal) ? read.value.journal[id.scope] : null;
    const batch = Array.isArray(list) && list.length === 1 ? list[0] : null;
    if (!readableBatch(batch) || batch.device !== doc.deviceId || batch.seq !== id.seq) {
      removeDocument(name);
      continue;
    }
    (batches[id.scope] ??= []).push(batch);
  }
  return { batches, refused };
}

async function loadState(loading: number): Promise<boolean> {
  const deltaNames = listDocuments(DELTA_PREFIX);
  const deltaIds = (deltaNames ?? []).map((name) => ({ name, id: parseDeltaName(name) }));
  const batchIds = (listDocuments(BATCH_PREFIX) ?? []).map((name) => ({ name, id: parseBatchName(name) }));
  const [state, legacy, deltaReads, batchReads] = await Promise.all([
    openSealed<unknown>(STATE, "state", {}),
    openSealed<{ journal?: unknown }>(JOURNAL, "journal", {}),
    Promise.all(deltaIds.map(({ name, id }) => (id && id.device === doc.deviceId ? openSealed<unknown>(name, "state", null, deltaPart(id)) : null))),
    Promise.all(batchIds.map(({ name, id }) => (id ? openSealed<{ journal?: unknown }>(name, "journal", {}, batchPart(id.scope, id.seq)) : null))),
  ]);
  if (loading !== generation) return false;
  const { value: saved, opened } = state;
  const savedJournal = legacy.value.journal;
  const savedScopes = isObject(saved) ? saved : {};
  const scopes: SyncDoc["scopes"] = {};
  for (const [name, scope] of Object.entries(savedScopes)) if (readableScope(scope)) scopes[name] = scope;
  const { gap } = replayDeltas(savedScopes, scopes, opened, deltaNames && deltaIds.map((d, i) => ({ ...d, read: deltaReads[i] ?? null })));
  const files = journalFiles(batchIds.map((b, i) => ({ ...b, read: batchReads[i] ?? null })));
  recordsKnown = opened && !gap;
  journalRefused = (legacy.refused && sealingPasswords()) || files.refused;
  for (const [name, scope] of Object.entries(scopes)) if (!readableScope(scope)) delete scopes[name];
  journal = {};
  legacyJournal = new Set();
  for (const [name, list] of Object.entries(isObject(savedJournal) ? savedJournal : {})) {
    const batches = Array.isArray(list) ? list.filter((f): f is LogFile => readableBatch(f) && f.device === doc.deviceId) : [];
    if (!batches.length) continue;
    journal[name] = batches;
    for (const batch of batches) legacyJournal.add(batch);
  }
  legacyJournalOnDisk = legacyJournal.size > 0;
  for (const [name, batches] of Object.entries(files.batches)) {
    const list = (journal[name] ??= []);
    for (const batch of batches) if (!list.some((f) => f.seq === batch.seq)) list.push(batch);
    list.sort((a, b) => a.seq - b.seq);
  }
  const clock = new Clock(doc.deviceId ?? "", doc.clock);
  revivalBatches = new Map();
  const revived = new Map<string, number>();
  for (const link of Object.values(doc.profiles)) {
    const scope = `p:${link.syncId}`;
    const retired = doc.retired;
    const floor = retired?.[scope];
    if (!retired || floor === undefined) continue;
    doc.seqs = { ...doc.seqs, [scope]: Math.max(doc.seqs?.[scope] ?? 0, floor) };
    revived.set(scope, floor);
  }
  const skipped = (scope: string) => doc.retired?.[scope] !== undefined && !revived.has(scope);
  const expected = new Set([APP_SCOPE, ...Object.values(doc.profiles).map((l) => `p:${l.syncId}`), ...Object.keys(doc.seqs ?? {}), ...Object.keys(journal)]);
  for (const scope of expected) if (!skipped(scope) && !scopes[scope]) scopes[scope] = { ...emptyScope(), rebuild: openRebuild() } as Guarded;
  for (const [name, scope] of Object.entries(scopes) as [string, Guarded][]) {
    if ((gap || doc.rebuilding?.includes(name) || scope.rebuildBaseline !== undefined) && !scope.rebuild) scope.rebuild = openRebuild();
    delete scope.rebuildBaseline;
  }
  delete doc.rebuilding;
  for (const scope of new Set([...Object.keys(doc.seqs ?? {}), ...Object.keys(journal)])) {
    if (skipped(scope)) continue;
    const mine = (journal[scope] ?? []).filter((f) => f.device === doc.deviceId);
    const written = doc.seqs?.[scope] ?? 0;
    if (revived.has(scope)) revivalBatches.set(scope, mine.filter((f) => f.seq <= written));
    restoreJournal((scopes[scope] ??= emptyScope()), revived.has(scope) ? mine.filter((f) => f.seq > written) : mine, clock, written);
  }
  for (const scope of revived.keys()) if (!revivalBatches.has(scope)) revivalBatches.set(scope, []);
  for (const scope of Object.values(scopes)) for (const record of Object.values(scope.records)) clock.observe(record.h);
  if (doc.deviceId) doc.clock = clock.last;
  doc.scopes = scopes;
  written = null;
  compactNext = gap;
  stateCleared = false;
  compactedAt = Date.now();
  deltasWritten = { bytes: 0, files: 0 };
  unverified = new Set([...expected, ...Object.keys(scopes)]);
  unverifiedSince = Date.now();
  firstLooks = new Map([...unverified].map((scope) => [scope, new Set<string>()]));
  freshDelivered = new Map();
  return true;
}

const persistJournal = (scope: string, checkActive?: () => void) => async (batches: LogFile[]) => {
  const list = (journal[scope] ??= []);
  for (const file of batches) {
    if (list.some((f) => f.device === file.device && f.seq === file.seq)) continue;
    list.push(file);
    try {
      const sealed = await sealLocal(JSON.stringify({ journal: { [scope]: [file] } }), "journal", batchPart(scope, file.seq));
      checkActive?.();
      if (checkActive && !sealed) throw new Error("Sync journal wasn't sealed.");
      if (await saveDocument(batchName(scope, file.seq), sealed) === false) {
        if (checkActive) throw new Error("Sync journal wasn't saved.");
        return;
      }
    } catch (error) {
      const current = journal[scope];
      const at = current?.findIndex((f) => f.device === file.device && f.seq === file.seq) ?? -1;
      if (at >= 0) current!.splice(at, 1);
      throw error;
    }
    checkActive?.();
  }
};

function dropBatches(scope: string, dropped: LogFile[]) {
  for (const batch of dropped) {
    if (legacyJournal.delete(batch)) continue;
    removeDocument(batchName(scope, batch.seq));
  }
}

function dropJournal(scope: string) {
  dropBatches(scope, journal[scope] ?? []);
  delete journal[scope];
  settleLegacyJournal();
}

function settleLegacyJournal() {
  if (!legacyJournalOnDisk || legacyJournal.size) return;
  legacyJournalOnDisk = false;
  writeDocument(JOURNAL, "");
}

function pruneJournal(saved: Record<string, number>) {
  if (journalRefused) return;
  for (const [scope, list] of Object.entries(journal)) {
    if (revivalBatches.has(scope)) continue;
    const left = list.filter((f) => f.seq > (saved[scope] ?? 0));
    dropBatches(scope, list.filter((f) => f.seq <= (saved[scope] ?? 0)));
    if (left.length) journal[scope] = left;
    else delete journal[scope];
  }
  settleLegacyJournal();
}

function clearJournal() {
  journalRefused = false;
  journal = {};
  legacyJournal = new Set();
  legacyJournalOnDisk = false;
  writeDocument(JOURNAL, "");
  removeAll(BATCH_PREFIX);
  compactNext = true;
}

function clearState() {
  stateEra++;
  stateCleared = true;
  stateGeneration = null;
  written = null;
  compactNext = false;
  writeDocument(STATE, "");
  removeAll(DELTA_PREFIX);
}

let sealing: Promise<void> | null = null;

const compactionDue = () =>
  compactNext ||
  !writesDeltas() ||
  !written ||
  stateGeneration?.device !== doc.deviceId ||
  deltasWritten.bytes >= COMPACT_BYTES ||
  deltasWritten.files >= COMPACT_FILES ||
  Date.now() - compactedAt >= COMPACT_MS;

function saveNativePreferences(edit: NativePreferenceEdit) {
  const expected = generation;
  const previous = pendingNativePreferences?.generation === expected ? pendingNativePreferences : undefined;
  const installation = { v: doc.v, deviceId: doc.deviceId, joinTransaction: doc.joinTransaction, enabled: doc.enabled, setupAt: doc.setupAt };
  const request = { edits: [edit], generation: expected, settle: [] as ((saved: boolean) => void)[] };
  const result = new Promise<boolean>((resolve) => request.settle.push(resolve));
  pendingNativePreferences = request;
  nativePreferenceWrites = nativePreferenceWrites.then(async (previousSaved) => {
    if (previous && !previousSaved && previous.settle.length) {
      request.edits = [...previous.edits, ...request.edits];
      request.settle.unshift(...previous.settle.splice(0));
    }
    let saved = false;
    try {
      for (let attempt = 0; attempt < 3 && expected === generation && !nativeQuitPaused() && !newerFormat; attempt++) {
        const written = await writeNativePreferences(request.edits, installation);
        if (!written) continue;
        saved = true;
        if (expected === generation && readDocument(DOC) === written.text) savedJson = written.text;
        break;
      }
    } catch {}
    const drained = pendingNativePreferences === request;
    if (drained) {
      pendingNativePreferences = undefined;
      if (expected === generation && !newerFormat) {
        let committed = savedJson;
        try { committed = readDocument(DOC) ?? savedJson; } catch {}
        try {
          const durable = committed ? logicalSyncDocument(JSON.parse(committed)) : emptyDoc();
          doc = { ...emptyDoc(), ...durable, types: { ...defaultTypes(), ...durable.types }, scopes: doc.scopes };
          savedJson = committed;
          publishUi(saved ? {} : { error: "Solara couldn’t save this sync setting. Try again." });
        } catch {}
      }
    }
    if (saved || drained || expected !== generation) {
      for (const settle of request.settle.splice(0)) settle(saved);
    }
    return saved;
  });
  return result;
}

async function writeNativePreferences(edits: NativePreferenceEdit[], installation: Pick<SyncDoc, "v" | "deviceId" | "joinTransaction" | "enabled" | "setupAt">) {
  const committed = readDocument(DOC);
  const document = committed ? logicalSyncDocument(JSON.parse(committed)) : emptyDoc();
  if (document.v !== installation.v || document.deviceId !== installation.deviceId
    || document.joinTransaction !== installation.joinTransaction || document.enabled !== installation.enabled
    || (document.setupAt ?? null) !== (installation.setupAt ?? null)) return null;
  for (const edit of edits) {
    switch (edit.field) {
      case "typeEnabled":
        document.types = { ...document.types, [edit.type]: edit.value };
        break;
      case "folder":
        if (!document.enabled) {
          document.folder = edit.value;
          document.customSyncFolder = true;
          delete document.stopCleanupPrior;
        }
        break;
      case "profileEnabled":
      case "themeAdopting": {
        const link = document.profiles?.[edit.profileId];
        if (link?.syncId !== edit.syncId) break;
        if (edit.field === "themeAdopting") delete link.themeAdopting;
        else applyProfilePreference(link, edit.value);
        break;
      }
    }
  }
  const { scopes: _scopes, ...meta } = document;
  const text = diskSyncMetadata(meta);
  const written = text === committed || (SyncNative?.writeNativeSyncPreferences
    ? await SyncNative.writeNativeSyncPreferences(committed, text)
    : writeDocumentIfCurrent(DOC, committed, text));
  return written ? { document, text } : null;
}

function receiptMetadata(value: SyncDoc) {
  const metadata = { ...emptyDoc(), ...value, types: { ...defaultTypes(), ...value.types }, scopes: {} };
  if (metadata.removing?.length === 0) delete metadata.removing;
  return metadata;
}

function preserveThemeAcknowledgements(next: SyncDoc, current = readDocument(DOC)): boolean {
  if ((current ?? "") === savedJson) return true;
  if (!current || !savedJson) return false;
  try {
    const previous = JSON.parse(savedJson) as SyncDoc;
    const durable = JSON.parse(current) as SyncDoc;
    const receipts: [string, string][] = [];
    for (const [id, before] of Object.entries(previous.profiles ?? {})) {
      const saved = durable.profiles?.[id];
      if (before.themeAdopting && saved?.syncId === before.syncId && !saved.themeAdopting) {
        delete before.themeAdopting;
        receipts.push([id, before.syncId]);
      }
    }
    const receiptsOnly = canonical(receiptMetadata(previous)) === canonical(receiptMetadata(durable));
    if ((next.v !== 1 || receiptsOnly) && durable.deviceId === next.deviceId && durable.joinTransaction === next.joinTransaction) {
      for (const [id, syncId] of receipts) {
        const link = next.profiles[id];
        if (link?.syncId === syncId) delete link.themeAdopting;
      }
    }
    return receiptsOnly;
  } catch {
    return false;
  }
}

function saveLegacyMetadata() {
  for (let attempt = 0; attempt < 3; attempt++) {
    const current = readDocument(DOC);
    if (!preserveThemeAcknowledgements(doc, current)) return;
    const { scopes, ...meta } = doc;
    const json = diskSyncMetadata(loaded ? { ...meta, seqs: Object.fromEntries(Object.entries(scopes).map(([k, s]) => [k, writtenSeq(s)])) } : meta);
    if (json === savedJson) return;
    if (json === current || writeDocumentIfCurrent(DOC, current, json)) {
      savedJson = json;
      return;
    }
  }
}

function save(preference?: NativePreferenceEdit) {
  if (!metadataLoaded) load();
  void pushBookmarkSyncLinks();
  if (newerFormat || syncHeld()) return;
  if (nativeReplicaSelected()) {
    if (preference && !stoppingWithNative && (!doc.enabled || !pairingPending() || pairingAdmitted)) return saveNativePreferences(preference);
    return;
  }
  if (doc.v === 2 && (pairingAdmission || pairingRecovery)) return;
  if (doc.v === 2 && pairingPending()) {
    if (!pairingAdmitted && doc.bootstrap?.phase !== "stopped") return;
    void writePairingDoc({ ...doc }, generation, false).catch(publishStalled);
    return;
  }
  if (doc.v === 2) {
    if (!pairingAdmitted) return;
    preserveThemeAcknowledgements(doc);
    const { scopes, ...meta } = doc;
    const json = diskSyncMetadata(loaded ? { ...meta, seqs: Object.fromEntries(Object.entries(scopes).map(([k, s]) => [k, writtenSeq(s)])) } : meta);
    if (json !== savedJson) void writePairingDoc({ ...doc }, generation, false).catch(publishStalled);
  } else {
    saveLegacyMetadata();
  }
  const { scopes } = doc;
  if (!loaded || sealing) return;
  if (!doc.enabled) {
    if (!stateCleared) clearState();
    return;
  }
  const diff = written ? deltaOf(scopes, written) : ({ whole: true } as const);
  if (!diff.whole && !diff.delta && !compactNext && stateGeneration?.device === doc.deviceId) return;
  const change = diff.whole || compactionDue() ? ({ whole: true } as const) : diff;
  const seqs = Object.fromEntries(Object.entries(scopes).map(([k, s]) => [k, writtenSeq(s)]));
  const snapshot = writtenOf(scopes);
  const era = stateEra;
  const sealedDoc = doc;
  const device = doc.deviceId ?? "";
  const next: DeltaName = change.whole
    ? { device, n: Math.max(stateGeneration?.n ?? 0, highestGeneration) + 1, epoch: newEpoch(), g: 0 }
    : { ...stateGeneration!, g: stateGeneration!.g + 1 };
  if (change.whole) highestGeneration = Math.max(highestGeneration, next.n);
  const text = change.whole ? JSON.stringify({ ...scopes, "~n": next.n, "~epoch": next.epoch, "~device": device }) : JSON.stringify(change.delta);
  const name = change.whole ? STATE : deltaName(next);
  sealing = (async () => {
    let landed = false;
    try {
      const sealed = await sealLocal(text, "state", change.whole ? undefined : deltaPart(next));
      if (sealed) {
        if (await saveDocument(name, sealed) === false) return;
        landed = true;
        stateCleared = false;
        if (era === stateEra) {
          stateGeneration = next;
          highestGeneration = Math.max(highestGeneration, next.n);
          written = snapshot;
          if (change.whole) {
            compactNext = false;
            compactedAt = Date.now();
            deltasWritten = { bytes: 0, files: 0 };
            removeAll(DELTA_PREFIX, (file) => {
              const delta = parseDeltaName(file);
              return !!delta && delta.device === device && delta.n >= next.n - 1;
            });
          } else deltasWritten = { bytes: deltasWritten.bytes + sealed.length, files: deltasWritten.files + 1 };
          if (doc === sealedDoc) pruneJournal(seqs);
        }
      }
    } catch (error) {
      console.warn("[sync] couldn't save the sync state", error);
    } finally {
      sealing = null;
    }
    if (!landed && era === stateEra) compactNext = true;
    if (landed || !doc.enabled) save();
  })();
}

function publishPresentation(state: SyncUi) {
  if (!SyncNative?.publishPresentation) return;
  const { status, enabled, folder, types, lastSyncedAt, error, pending, devices, passwordsError } = state;
  SyncNative.publishPresentation(JSON.stringify({
    generation,
    deviceId: doc.deviceId,
    status, enabled, folder, types, lastSyncedAt, error, pending, devices, passwordsError,
    remoteTabRecords: enabled ? remoteTabRecords() : {},
    profileFlags: Object.fromEntries(Object.entries(state.profiles).map(([id, link]) => [id, link.enabled])),
    heldPasswords: Object.entries(state.heldPasswords ?? {}).map(([profileId, count]) => ({ profileId, count })),
    remoteProfiles: state.remoteProfiles.map((profile) => ({
      ...profile,
      accentHex: profileAccent({ color: profile.color }),
    })),
  }));
}

function publishUi(patch: Partial<SyncUi> = {}) {
  void pushBookmarkSyncLinks();
  useSync.setState((previous) => ({
    ...previous,
    enabled: doc.enabled,
    folder: doc.folder,
    types: { ...doc.types },
    profiles: { ...doc.profiles },
    lastSyncedAt: doc.lastSyncedAt,
    ...(doc.enabled ? summarize() : { devices: [], remoteTabs: {}, remoteProfiles: [], pending: 0 }),
    heldPasswords: heldPasswordsByProfile(),
    passwordsError: passwordsPause(),
    ...patch,
  }));
  publishPresentation(useSync.getState());
}

const STORE_BACKED = ["set:", "prof:", "pth:", "share:", "devmode:", "pin", "pord:", "pgc:", "pgh:", "tilefold:"];
const storeBacked = (key: string) => STORE_BACKED.some((p) => key.startsWith(p));
type Extracted = { keys: Set<string>; ignore: (key: string) => boolean };
const extractedThisCycle = new Map<string, Map<string, Extracted>>();

function seenHooks(scope: string, state: ScopeState) {
  if (!syncRedesign.on) return {};
  return {
    beforeApply: (keys: Set<string>) => {
      for (const key of keys) {
        const record = state.records[key];
        if (record && storeBacked(key)) noteSeen(scope, key, record.o);
      }
    },
    extracted: (prefix: string, keys: Set<string>, ignore: (key: string) => boolean) => {
      if (!storeBacked(prefix)) return;
      const byPrefix = extractedThisCycle.get(scope) ?? new Map<string, Extracted>();
      byPrefix.set(prefix, { keys, ignore });
      extractedThisCycle.set(scope, byPrefix);
    },
  };
}

function pruneSeenKeys(scopes: Record<string, ScopeState>, now: number) {
  if (!syncRedesign.on) return;
  for (const [scope, state] of Object.entries(scopes)) {
    const byPrefix = extractedThisCycle.get(scope);
    pruneSeen(scope, (key) => {
      const owner = [...(byPrefix?.keys() ?? [])].filter((p) => key.startsWith(p)).sort((a, z) => z.length - a.length)[0];
      const extracted = owner ? byPrefix!.get(owner) : undefined;
      const record = state.records[key];
      return prunableSeen({
        extractedThisCycle: !!extracted,
        localHas: !!extracted?.keys.has(key),
        localIgnored: !!extracted?.ignore(key),
        record: record && { v: record.v, wall: hlcWall(record.h) },
        now,
      });
    });
  }
  extractedThisCycle.clear();
}

const ledgerScopes = () => Object.fromEntries(Object.entries(doc.profiles).map(([profileId, link]) => [engineProfile(profileId), `p:${link.syncId}`]));

export const ledgerScopeOf = (profileId: string) => `${doc.folder}\n${doc.deviceId}@${doc.setupAt ?? 0}\n${doc.profiles[profileId]?.syncId ?? ""}`;

const bookmarkSyncLinkOf = (profileId: string) => doc.enabled && doc.folder && doc.deviceId && doc.profiles[profileId]?.enabled && !doc.profiles[profileId]?.retire ? ledgerScopeOf(profileId) : null;
let sentBookmarkLinks: string | undefined;
let pendingBookmarkLinks: { signature: string; promise: Promise<boolean> } | undefined;
let bookmarkLinksQueue = Promise.resolve();

function pushBookmarkSyncLinks(): Promise<boolean> {
  if (!metadataLoaded || newerFormat || (nativeReplicaSelected() && doc.enabled && !pairingPending())) return Promise.resolve(true);
  const writer = bookmarkWriterState();
  if (writer.state !== "owned") return Promise.resolve(true);
  const links = Object.fromEntries(Object.keys(doc.profiles).flatMap((id) => {
    const link = bookmarkSyncLinkOf(id);
    return link ? [[id, link]] : [];
  }));
  const signature = JSON.stringify([writer.generation, links]);
  if (pendingBookmarkLinks?.signature === signature) return pendingBookmarkLinks.promise;
  if (!pendingBookmarkLinks && signature === sentBookmarkLinks) return Promise.resolve(true);
  const promise = bookmarkLinksQueue.then(async () => {
    if (signature === sentBookmarkLinks) return true;
    try {
      if (await setBookmarkSyncLinks(links)) {
        sentBookmarkLinks = signature;
        return true;
      }
    } catch {}
    return false;
  });
  pendingBookmarkLinks = { signature, promise };
  bookmarkLinksQueue = promise.then(() => {
    if (pendingBookmarkLinks?.promise === promise) pendingBookmarkLinks = undefined;
  });
  return promise;
}

function heldPasswordsByProfile(): Record<string, number> {
  if (nativeReplicaSelected() && !pairingPending()) {
    return doc.enabled && doc.types.passwords ? nativePasswordUi?.heldPasswords ?? {} : {};
  }
  const out: Record<string, number> = {};
  for (const [profileId, adapter] of passwordAdapters) {
    const held = (adapter as Partial<HeldPasswords>).held?.() ?? 0;
    if (held) out[profileId] = held;
  }
  return out;
}

export function resolveHeldPasswords(profileId: string, choice: "restore" | "confirm") {
  if (nativeReplicaSelected() && !pairingPending()) {
    if (nativeOwner === "native" && !nativeQuitPaused() && doc.enabled && doc.types.passwords && doc.profiles[profileId]?.enabled) {
      void SyncNative?.resolveNativeHeldPasswords?.(profileId, choice === "restore").catch(() => {
        publishStalled("Solara couldn't resolve the held passwords.");
      });
    }
    return;
  }
  (passwordAdapters.get(profileId) as Partial<HeldPasswords> | undefined)?.resolveHeld?.(choice);
  publishUi();
  forcePasswords = true;
  forceRequests++;
  scheduleSync(0);
}

export const deviceName = () => SyncNative?.deviceName() ?? "This Mac";

function appAdapters(retiring: boolean, everyType = false): Adapter[] {
  const id = doc.deviceId!;
  if (retiring) return [deviceAdapter(id, deviceName, true)];
  const enabledLinks = () => Object.fromEntries(Object.entries(doc.profiles).filter(([, l]) => l.enabled));
  return [
    ...(doc.types.settings || everyType ? [inTodaysNames(settingsAdapter)] : []),
    sharedDataAdapter(() => doc.profiles),
    withProfileRemovals(profilesAdapter(enabledLinks)),
    profileThemesAdapter(enabledLinks, () => doc.scopes[APP_SCOPE]?.records, themeAdopted),
    deviceAdapter(id, deviceName),
  ];
}

const PIN_ADAPTER_PREFIXES = new Set(["pin", "pinrow:", "pord:g:", "pgc:", "pgh:", "tilefold:"]);
const usesWrittenKeys = (prefix: string) => syncRedesign.on || (nativeOwnsWorkspace() && PIN_ADAPTER_PREFIXES.has(prefix));

function nativePinApplyOutcomes(adapter: Adapter): Adapter {
  if (!nativeOwnsWorkspace() || usesWrittenKeys(adapter.prefix)) return adapter;
  return {
    ...adapter,
    apply: async (...args) => {
      const result = await adapter.apply(...args);
      return result instanceof Set ? true : result;
    },
  };
}

function profileAdapters(profileId: string, retiring: boolean, everyType = false): Adapter[] {
  const id = doc.deviceId!;
  if (retiring) return [deviceTabsAdapter(profileId, id, deviceName, true)];
  const s = readWorkspace("profiles");
  const ownsData = !s.profiles[profileId]?.dataId;
  const t = everyType ? { ...(Object.fromEntries(Object.keys(doc.types).map((type) => [type, true])) as typeof doc.types), history: doc.types.history, passwords: doc.types.passwords } : doc.types;
  let passwords = passwordAdapters.get(profileId);
  if (!passwords) {
    const readMarked = SyncNative?.readPasswordsWithMark?.bind(SyncNative);
    const native = SyncNative;
    passwords =
      native && readMarked && sealingPasswords()
        ? ledgerPasswordsAdapter(profileId, () => cycleForcesPasswords, readMarked, () => ledgerScopeOf(profileId), {
            check: (values) => native.checkSealed!(values),
            save: (profile, origin, username, sealed, replacing) => native.saveSealedPassword!(profile, origin, username, sealed, replacing),
          })
        : passwordsAdapter(profileId, () => cycleForcesPasswords);
    passwordAdapters.set(profileId, passwords);
  }
  return [
    ...(t.pinned ? pinnedAreaAdapters(profileId) : []),
    ...(t.bookmarks && ownsData ? [inTodaysNames(bookmarksAdapter(profileId, { device: id, link: () => bookmarkSyncLinkOf(profileId) }))] : []),
    ...(t.history && ownsData ? [inTodaysNames(historyAdapter(profileId))] : []),
    inTodaysNames(deviceTabsAdapter(profileId, id, deviceName, !t.tabs)),
    ...(t.passwords && ownsData && !passwordsRefused() ? [passwords] : []),
    ...(t.settings ? [developerModeAdapter(profileId)] : []),
    ...(t.extensions && ownsData && extensionSyncAvailable() ? [extensionsOf(profileId)] : []),
  ].map(nativePinApplyOutcomes);
}

async function watchExtensions() {
  if (nativeReplicaSelected() || !doc.enabled || pairingPending() || !doc.types.extensions) return;
  const s = readWorkspace("profiles");
  const profiles = [...new Set(Object.entries(doc.profiles).filter(([id, l]) => l.enabled && s.profiles[id] && !s.profiles[id]!.dataId).map(([id]) => engineProfile(id)))].filter(engineProfileLoaded);
  if (profiles.length && (await probeExtensionSync(profiles[0]!))) watchExtensionIntents(profiles);
}

function extensionsOf(profileId: string): ExtensionsAdapter {
  let adapter = extensionAdapters.get(profileId);
  if (!adapter) extensionAdapters.set(profileId, (adapter = extensionsAdapterFor(profileId)));
  return adapter;
}

const waitingForLoad = new Set<string>();
let stopLoadWatch: (() => void) | null = null;

function watchProfileLoads() {
  stopLoadWatch ??= onLoadedProfilesChanged(() => {
    const ready = [...waitingForLoad].filter(engineProfileLoaded);
    if (!ready.length) return;
    for (const engine of ready) waitingForLoad.delete(engine);
    scheduleSync(500);
  });
}

let nativeOwner: "legacy" | "claiming" | "native" | "refused" = "legacy";
let nativeClaim: Promise<void> | null = null;
let nativeSyncPauses = 0;
const nativeQuitPaused = () => nativeOwner !== "legacy" && quitGeneration() > 0;
let stoppingWithNative: Promise<"deletionRefusedDuringPairing" | undefined> | null = null;
let legacyCycles = 0;
const nativeReplicaSelected = () => SyncNative?.nativeSyncEnabled?.() === true;

type NativeCycleProjection =
  | { status: "updated"; document: SyncDoc; pending: number; waiting: string[]; heldPasswords: Record<string, number>; ledgerPause: LedgerPause | null; wireRefused?: boolean }
  | { status: "unavailable" | "missing" | "reset" | "pairing-ready" | "pairing-offline" | "pairing-stalled" };

function reloadNativeDocument() {
  if (readDocument(DOC) === savedJson) return;
  const previous = doc;
  load();
  if (previous.deviceId !== doc.deviceId || previous.setupAt !== doc.setupAt || previous.enabled !== doc.enabled) {
    generation++;
    resetRuntime();
  } else {
    doc.scopes = previous.scopes;
  }
}

function applyNativeProjection(text: string) {
  if (nativeOwner !== "native" || nativeQuitPaused() || syncHeld()) return;
  let result: NativeCycleProjection;
  try { result = JSON.parse(text) as NativeCycleProjection; } catch { return; }
  if (result.status !== "updated") return reloadNativeDocument();
  doc = result.document;
  savedJson = readDocument(DOC) ?? "";
  waitingForLoad.clear();
  for (const engine of result.waiting) waitingForLoad.add(engine);
  recordsKnown = true;
  loaded = true;
  locked = false;
  nativePasswordUi = { heldPasswords: result.heldPasswords, ledgerPause: result.ledgerPause };
  publishUi({ pending: result.pending });
}

function applyNativePresentation(status: SyncUi["status"], error: string | null) {
  if (nativeOwner !== "native" || nativeQuitPaused() || syncHeld()) return;
  reloadNativeDocument();
  if (newerFormat) return;
  pairingAdmitted = doc.v === 2 && doc.enabled;
  locked = status === "locked";
  loaded = true;
  publishUi({ status, error });
}

const jsReplica = { ordinaryCycles: 0, bootstrapCycles: 0, baselineExtractions: 0 };

function nativeHandoverRefused() {
  nativeOwner = "refused";
  publishUi({ status: "unavailable", error: "Solara couldn't transfer ownership of sync." });
}

async function drainSyncWrites() {
  while (sealing) await sealing;
  await pairingWrites;
  await nativePreferenceWrites;
}

function followNativeSync(native: NonNullable<typeof SyncNative>) {
  if (!nativeReplicaSelected()) return;
  nativeOwner = "claiming";
  clearTimeout(timer);
  timer = undefined;
  if (!native.addListener || !native.nativeSyncStarted || !native.runNativeSync || !native.pauseNativeSync || !native.resumeNativeSync) {
    nativeHandoverRefused();
    return;
  }
  native.addListener("nativeSyncPresentation", ({ status, error }) => applyNativePresentation(status, error ?? null));
  native.addListener("nativeSyncProjection", ({ projection }) => applyNativeProjection(projection));
  native.addListener("nativeSyncStalled", () => {
    if (!nativeQuitPaused()) publishStalled("The native sync cycle ended before it completed.");
  });
  return native.nativeSyncStarted().then((started) => {
    if (!started) return nativeHandoverRefused();
    nativeOwner = "native";
  }).catch(nativeHandoverRefused);
}

function releaseNativePause() {
  nativeSyncPauses--;
  if (!nativeSyncPauses) void nativeClaim?.then(() => SyncNative?.resumeNativeSync?.()).catch(() => publishStalled("Sync could not resume."));
}

function scheduleSync(delay = AFTER_EDIT_MS) {
  if (newerFormat || !doc.enabled || pairingRecovery || nativeOwner !== "legacy") return;
  clearTimeout(timer);
  timer = setTimeout(() => { timer = undefined; void runCycle(); }, delay);
}

export async function syncNow() {
  if (nativeOwner !== "legacy") {
    await nativeClaim;
    if (nativeOwner === "native" && !nativeQuitPaused()) await SyncNative?.runNativeSync?.();
    return;
  }
  forcePasswords = true;
  forceRequests++;
  await runCycle();
}

async function runCycle({ retiring = false, interrupted }: { retiring?: boolean; interrupted?: () => boolean } = {}): Promise<"ok" | "idle" | "retry" | void> {
  if (nativeOwner !== "legacy" || nativeReplicaSelected()) return "idle";
  const native = SyncNative;
  if (pairingCompleting) { again = true; return; }
  if (doc.v === 2) {
    if (!bootstrapValid(doc)) return "idle";
    if (!pairingAdmitted) {
      if (pairingNative && !pairingRecovery && !syncHeld() && !stopping && doc.enabled) {
        await resumePairingInitialization(pairingNative);
        scheduleSync(pairingAdmitted ? 0 : CYCLE_MS);
      }
      return "idle";
    }
  }
  if (pairingPending()) return await runBootstrapCycle(interrupted);
  if (!native || newerFormat || syncHeld() || !doc.enabled || !doc.folder || !doc.deviceId || locked || !loaded || (stopping && !retiring)) return "idle";
  if (running) {
    again = true;
    return;
  }
  running = true;
  if (nativeOwner === "legacy") legacyCycles++;
  if (__DEV__) jsReplica.ordinaryCycles++;
  cycleFinished = new Promise((resolve) => { finishCycle = resolve; });
  const busyBefore = nativeBusyWrites();
  extractedThisCycle.clear();
  cycleForcesPasswords = forcePasswords;
  const forcedBy = forceRequests;
  const cycleDoc = doc;
  const cycleGeneration = generation;
  let clock: Clock | null = null;
  clearTimeout(timer);
  const cancelled = () => interrupted?.() || (stopping && !retiring) || doc !== cycleDoc || generation !== cycleGeneration;
  const slow = setTimeout(() => !cancelled() && useSync.getState().status === "updated" && publishUi({ status: "updating" }), 1000);
  const allowed = () => {
    if (cancelled() || (interrupted && (syncHeld() || !nativeOwnsWorkspace()))) {
      throw new Error("Sync no longer has access to the store.");
    }
    if (doc.v === 2 && (cycleGeneration !== generation || !doc.enabled || pairingPending() || !pairingAdmitted)) throw new Error(PAIRING_RECOVERY);
  };
  const checkActive = allowed;
  try {
    await watchExtensions();
    checkActive?.();
    const route = native.resolveCycleFolder
      ? await native.resolveCycleFolder(cycleDoc.icloudMovedFolder ?? cycleDoc.folder!)
      : { status: await native.chainStatus(cycleDoc.folder!), folder: cycleDoc.folder! };
    const { status, folder } = route;
    checkActive?.();
    if (doc.v === 2 && (cycleGeneration !== generation || doc !== cycleDoc || !doc.enabled)) return;
    if (status === "unavailable") return publishUi({ status: "offline", error: null });
    if (status === "missing") {
      if (!retiring) await resetFromElsewhere(cancelled);
      return;
    }
    if (folder !== cycleDoc.folder) cycleDoc.icloudMovedFolder = folder;
    const rawTransport = folderTransport(native, folder);
    const transport: Transport = {
      read: async (scope, known) => { allowed(); const listing = await rawTransport.read(scope, known); allowed(); return listing; },
      write: async (scope, payload) => {
        allowed();
        const receipt = await rawTransport.write(scope, payload);
        checkActive?.();
        return receipt;
      },
      remove: async (scope, ids) => { allowed(); await rawTransport.remove(scope, ids); checkActive?.(); },
    };
    allowed();
    if (sealingPasswords() && recordsKnown && !journalRefused) await migrateLedger((text) => native.migrateLedger!(text, ledgerScopes(), JSON.stringify(doc.scopes)));
    checkActive?.();
    clock = new Clock(doc.deviceId, doc.clock);
    const device = doc.deviceId;
    const app = (doc.scopes[APP_SCOPE] ??= doc.joining ? { ...emptyScope(), awaitRemote: true } : { ...emptyScope(), joined: true });
    settleAppliedThemes(app);
    if (doc.types.settings && !retiring) app.unapplied = [...new Set([...app.unapplied, ...settingsToReapply(app.records)])];
    if (!retiring && !doc.joining) linkProfiles(app);
    const appGuard = guard(APP_SCOPE, app, device, appAdapters(retiring), transport, retiring);
    const appTransport: Transport = {
      ...appGuard.transport,
      read: async (scope, known) => {
        const started = ++appReadsStarted;
        const listing = await appGuard.transport.read(scope, known);
        appReadDoneFrom = Math.max(appReadDoneFrom, started);
        return listing;
      },
    };
    appReadsAtCycleStart = appReadsStarted;
    await syncScope({
      scope: APP_SCOPE,
      state: app,
      transport: appTransport,
      adapters: fencedAdapters(appGuard.adapters, checkActive),
      clock,
      device,
      options: { persist: persistJournal(APP_SCOPE, checkActive), writtenKeysOnly: syncRedesign.on, ...seenHooks(APP_SCOPE, app) },
    });
    checkActive?.();
    appReadsAtCycleStart = null;
    appGuard.settle();
    if (app.joined) linkProfiles(app);
    confirmThemes(app);
    let pending = app.pending;
    for (const [profileId, link] of Object.entries(doc.profiles)) {
      const s = readWorkspace("profiles");
      const exists = !!s.profiles[profileId];
      const retire = retiring || !!link.retire || !exists;
      if (!retire && !link.enabled) continue;
      if (!retire && !engineProfileLoaded(engineProfile(profileId))) {
        waitingForLoad.add(engineProfile(profileId));
        continue;
      }
      const scope = `p:${link.syncId}`;
      const state = (doc.scopes[scope] ??= freshScope(scope));
      if (!await pushBookmarkSyncLinks()) throw new Error("Native bookmark sync link checkpoint refused");
      checkActive?.();
      if (doc !== cycleDoc || cycleGeneration !== generation || doc.profiles[profileId] !== link) {
        again = true;
        return;
      }
      const scopeGuard = guard(scope, state, device, profileAdapters(profileId, retire), transport, retire);
      await syncScope({
        scope,
        state,
        transport: scopeGuard.transport,
        adapters: fencedAdapters(scopeGuard.adapters, checkActive),
        clock,
        device,
        options: { expired: historyExpired, persist: persistJournal(scope, checkActive), writtenKeysOnly: syncRedesign.on || nativeOwnsWorkspace(), ...seenHooks(scope, state) },
      });
      checkActive?.();
      scopeGuard.settle();
      pending += state.pending;
      if (!retire && doc.types.extensions && !s.profiles[profileId]?.dataId && extensionSyncAvailable()) await extensionsOf(profileId).reconcile(visible(state, "ext:"), Date.now());
      checkActive?.();
      if (retire) {
        delete link.retire;
        if (!exists) {
          doc.retired = { ...doc.retired, [scope]: state.seq };
          delete doc.scopes[scope];
          dropJournal(scope);
          delete doc.profiles[profileId];
        }
      }
    }
    doc.clock = clock.last;
    doc.lastSyncedAt = Date.now();
    if (app.joined) doc.joining = false;
    pruneSeenKeys(doc.scopes, doc.lastSyncedAt);
    noteInStep(doc.scopes, doc.lastSyncedAt, (key) => !(key.startsWith("pw:") && passwordsRefused()));
    if (forceRequests === forcedBy) forcePasswords = false;
    recordsKnown = true;
    publishUi({ status: "updated", error: null, pending });
    return "ok";
  } catch (error) {
    if (cancelled()) return;
    const fault = sealedPasswordFault(error);
    if (doc.v === 2 && cycleGeneration !== generation) return;
    if (interrupted) {
      publishUi({ status: "stalled", error: fault ?? "Sync couldn't finish this cycle." });
    } else {
      console.warn("[sync] cycle failed", fault ?? error);
      publishUi({ status: "stalled", error: fault ?? errorText(error) });
    }
  } finally {
    clearTimeout(slow);
    running = false;
    finishCycle?.();
    finishCycle = null;
    cycleForcesPasswords = false;
    if (clock && doc === cycleDoc) doc.clock = clock.last;
    if (!cancelled()) save();
    if (doc.enabled && (doc.v !== 2 || cycleGeneration === generation)) {
      if (again) {
        again = false;
        scheduleSync(0);
      } else {
        busyBackoff = nativeBusyWrites() === busyBefore ? 0 : Math.min(busyBackoff ? busyBackoff * 2 : AFTER_BUSY_MS, CYCLE_MS);
        scheduleSync(busyBackoff || CYCLE_MS);
      }
    }
  }
}

function fencedAdapters(adapters: Adapter[], checkActive?: () => void): Adapter[] {
  if (!checkActive) return adapters;
  const fenced = <Args extends unknown[], Result>(work: (...args: Args) => Result) =>
    async (...args: Args): Promise<Awaited<Result>> => {
      checkActive();
      const result = await work(...args);
      checkActive();
      return result;
    };
  return adapters.map((adapter) => ({
    ...adapter,
    extract: fenced(adapter.extract.bind(adapter)),
    apply: fenced(adapter.apply.bind(adapter)),
  }));
}

function guard(scope: string, state: Guarded, device: string, adapters: Adapter[], transport: Transport, retiring: boolean) {
  const fresh = unverified.has(scope);
  if (fresh && state.outbox.length) {
    state.heldOutbox = [...(state.heldOutbox ?? []), ...state.outbox];
    state.outbox = [];
  }
  const looked = firstLooks.get(scope);
  const unlooked = (prefix: string) => !!looked && !looked.has(prefix);
  if (!fresh && !state.rebuild && !adapters.some((a) => unlooked(a.prefix))) {
    firstLooks.delete(scope);
    freshDelivered.delete(scope);
    return { adapters, transport, settle: () => settleRevival(scope, state) };
  }
  let pulled = false;
  let checked = false;
  let downloading = false;
  const delivered: Delivered = freshDelivered.get(scope) ?? new Map();
  if (looked) freshDelivered.set(scope, delivered);
  const watched: Transport = {
    ...transport,
    read: async (name, known) => {
      const listing = await transport.read(name, known);
      pulled = true;
      downloading = listing.pending.length > 0 || listing.damaged.length > 0;
      if (adapters.some((a) => unlooked(a.prefix) || rebuilding(a.prefix))) for (const file of listing.files) noteDelivered(delivered, file.payload, (key) => state.records[key]?.h);
      return listing;
    },
  };
  const waiting = () => fresh && downloading && Date.now() - unverifiedSince < FRESH_WAITS_FOR_DOWNLOADS_MS;
  const fromFolder = (key: string, value: unknown) => delivered.get(key)?.has(deliveredAs(value)) ?? false;
  const afterPull = () => {
    if (checked) return;
    checked = true;
    if (!fresh) return;
    const had = state.seq;
    state.seq = Math.max(state.seq, state.vv[device] ?? 0, ...(state.extra[device] ?? []));
    if (state.seq > had) state.rebuild ??= openRebuild();
    resendHeld(state, device);
    resendRevival(scope, state, device);
  };
  const ready = new Set<string>();
  const heldBack = new Set<string>();
  const rebuilding = (prefix: string) => !!state.rebuild && !state.rebuild.settled?.includes(prefix);
  const wrapped = adapters.map(
    (adapter): Adapter => ({
      ...adapter,
      ...(rebuilding(adapter.prefix) ? { adoptRemoteOnJoin: false } : {}),
      extract: async (base, queued, now, known, remote, stamp, downloading, agreedKeys, isUnapplied) => {
        if (!pulled || waiting()) return null;
        afterPull();
        const extraction = await adapter.extract(base, queued, now, known, remote, stamp, downloading, agreedKeys, isUnapplied);
        if (!extraction || retiring) return extraction;
        ready.add(adapter.prefix);
        if (adapter.ownsItsChanges) {
          looked?.add(adapter.prefix);
          return extraction;
        }
        if (!unlooked(adapter.prefix) && !rebuilding(adapter.prefix)) return extraction;
        const unapplied = new Set(state.unapplied);
        const stale = (key: string, value: unknown) => (unapplied.has(key) && !EDITABLE_WHILE_UNREADABLE.has(adapter.prefix)) || fromFolder(key, value);
        const guarded = guardedExtraction(scope, adapter.prefix, state, extraction, known, rebuilding(adapter.prefix) ? fromFolder : stale, rebuilding(adapter.prefix), heldBack);
        looked?.add(adapter.prefix);
        return guarded;
      },
      apply: async (visible, changed, base, records) => {
        if (waiting() || (rebuilding(adapter.prefix) && stillDownloading(state))) return false;
        const before = baselineOf(scope, adapter.prefix);
        const standIn = (key: string) => rebuilding(adapter.prefix) || heldBack.has(key);
        let refusal: ApplyRefusal | undefined;
        let ok: Awaited<ReturnType<Adapter["apply"]>>;
        try {
          ok = await adapter.apply(visible, changed, before ? (key) => base(key) ?? (standIn(key) ? parseKept(before.get(key)) : undefined) : base, records);
        } catch (error) {
          if (!(error instanceof ApplyRefusal)) throw error;
          refusal = error;
          ok = new Set([...changed].filter((key) => !error.refused.has(key)));
        }
        if (!before || ok === false) {
          if (refusal) throw refusal;
          return ok;
        }
        const noted = rebuilding(adapter.prefix) ? notedFor(state, adapter.prefix, before) : null;
        const written = (refusal || usesWrittenKeys(adapter.prefix)) && ok instanceof Set ? [...changed].filter((key) => ok.has(key)) : changed;
        for (const key of written) {
          if (visible.has(key)) before.set(key, choice(visible.get(key)));
          else before.delete(key);
          if (!noted) continue;
          if (visible.has(key)) noted[key] = digest(choice(visible.get(key)));
          else delete noted[key];
        }
        if (refusal) throw refusal;
        return ok;
      },
    }),
  );
  const settle = () => {
    if (pulled && !waiting()) unverified.delete(scope);
    settleRevival(scope, state);
    const rebuild = state.rebuild;
    if (!rebuild || !pulled || stillDownloading(state)) return;
    const prefixes = adapters.map((a) => a.prefix);
    const owner = (key: string) => prefixes.filter((p) => key.startsWith(p)).sort((a, z) => z.length - a.length)[0];
    for (const prefix of prefixes) {
      if (!ready.has(prefix) || !rebuilding(prefix) || state.unapplied.some((key) => owner(key) === prefix)) continue;
      const own = adapters.find((a) => a.prefix === prefix)?.ownsItsChanges;
      const stale = own ? [] : staleKeys(state, prefix, notedFor(state, prefix, baselineOf(scope, prefix)!)).filter((key) => owner(key) === prefix);
      if (stale.length) {
        state.unapplied = [...state.unapplied, ...stale];
        continue;
      }
      rebuild.settled = [...(rebuild.settled ?? []), prefix];
      if (rebuild.noted) delete rebuild.noted[prefix];
    }
    if (Object.values(doc.types).every(Boolean) && prefixes.every((p) => !rebuilding(p))) delete state.rebuild;
  };
  return { adapters: wrapped, transport: watched, settle };
}

function staleKeys(state: ScopeState, prefix: string, noted: Record<string, string>): string[] {
  const keys = new Set([...Object.keys(state.records), ...Object.keys(noted)].filter((key) => key.startsWith(prefix)));
  return [...keys].filter((key) => {
    const value = state.records[key]?.v;
    return (value === null || value === undefined ? undefined : digest(choice(value))) !== noted[key] && !(value === undefined && key in noted);
  });
}

function notedFor(state: Guarded, prefix: string, kept: Map<string, string>): Record<string, string> {
  const rebuild = state.rebuild!;
  rebuild.noted ??= {};
  return (rebuild.noted[prefix] ??= Object.fromEntries([...kept].map(([key, value]) => [key, digest(value)])));
}

function keepNotes() {
  for (const [scope, byPrefix] of baselines) {
    const state = doc.scopes[scope] as Guarded | undefined;
    if (!state?.rebuild) continue;
    for (const [prefix, kept] of byPrefix) {
      if (state.rebuild.settled?.includes(prefix)) continue;
      const noted = notedFor(state, prefix, kept);
      for (const [key, value] of kept) noted[key] ??= digest(value);
    }
  }
}

const deliveredAs = (value: unknown) => (value === null || value === undefined ? "null" : choice(value));

function noteDelivered(delivered: Delivered, payload: string, had: (key: string) => string | undefined) {
  let file: unknown;
  try {
    file = JSON.parse(payload);
  } catch {
    return;
  }
  if (!isObject(file)) return;
  const note = (key: unknown, value: unknown, h: unknown) => {
    if (typeof key !== "string" || typeof h !== "string") return;
    const known = had(key);
    if (known !== undefined && h <= known) return;
    const seen = delivered.get(key) ?? new Set<string>();
    seen.add(deliveredAs(value));
    delivered.set(key, seen);
  };
  if (Array.isArray(file.ops)) for (const op of file.ops) if (isObject(op)) note(op.k, op.v, op.h);
  if (isObject(file.records)) for (const [key, record] of Object.entries(file.records)) if (isObject(record)) note(key, record.v, record.h);
}

const parseKept = (text: string | undefined) => (text === undefined ? undefined : (JSON.parse(text) as unknown));

function baselineOf(scope: string, prefix: string) {
  return baselines.get(scope)?.get(prefix);
}

function noteBaseline(scope: string, prefix: string, extraction: Extraction) {
  let byPrefix = baselines.get(scope);
  if (!byPrefix) baselines.set(scope, (byPrefix = new Map()));
  if (byPrefix.has(prefix)) return false;
  byPrefix.set(prefix, new Map([...extraction.values].map(([key, value]) => [key, choice(value)])));
  if (loaded) keepNotes();
  return true;
}

function stillDownloading(state: ScopeState): boolean {
  const now = Date.now();
  const young = (at: number) => now - at <= DOWNLOAD_GIVE_UP_MS;
  return Object.values(state.pendingSince ?? {}).some(young) || Object.entries(state.damaged).some(([id, at]) => !state.files[id] && young(at));
}

function guardedExtraction(
  scope: string,
  prefix: string,
  state: Guarded,
  extraction: Extraction,
  known: (key: string) => boolean,
  fromFolder: (key: string, value: unknown) => boolean,
  rebuilding: boolean,
  heldBack: Set<string>,
): Extraction {
  noteBaseline(scope, prefix, extraction);
  const kept = baselineOf(scope, prefix)!;
  const noted = rebuilding ? notedFor(state, prefix, kept) : null;
  const downloading = rebuilding && stillDownloading(state);
  const edited = (key: string, value: unknown) => (noted ? noted[key] !== digest(choice(value)) : kept.get(key) !== choice(value));
  const recorded = (key: string, value: unknown) => {
    const record = state.records[key];
    return !!record && record.v !== null && choice(record.v) === choice(value);
  };
  const changedHere = (key: string, value: unknown) => kept.has(key) && kept.get(key) !== choice(value);
  const publishes = (key: string, value: unknown) => {
    if (extraction.stamp?.(key)) return !downloading;
    if (!known(key)) return !downloading;
    if (!rebuilding) return edited(key, value) || !fromFolder(key, value);
    return !recorded(key, value) && (changedHere(key, value) || (edited(key, value) && !fromFolder(key, value)));
  };
  const values = new Map([...extraction.values].filter(([key, value]) => publishes(key, value)));
  const gone = [...(noted ? Object.keys(noted) : kept.keys())].filter((key) => key.startsWith(prefix) && !extraction.values.has(key) && !extraction.ignore?.(key) && known(key));
  const deleted = new Set(gone.filter((key) => !rebuilding || kept.has(key) || !fromFolder(key, null)));
  const settledHere = rebuilding ? [...extraction.values].filter(([key, value]) => known(key) && !values.has(key) && edited(key, value)) : [];
  for (const key of deleted) {
    const record = state.records[key];
    if (record && record.v !== null && state.base[key] === undefined) state.base[key] = canonical(record.v);
  }
  const backToBase = new Set([...values].filter(([key, value]) => (rebuilding ? changedHere(key, value) : edited(key, value)) && state.base[key] === canonical(value)).map(([key]) => key));
  for (const [key, value] of [...values, ...settledHere]) {
    kept.set(key, choice(value));
    if (noted) noted[key] = digest(choice(value));
  }
  for (const key of gone) {
    kept.delete(key);
    if (noted) delete noted[key];
  }
  for (const key of extraction.values.keys()) if (known(key) && !values.has(key)) heldBack.add(key);
  const deferred = (key: string) => rebuilding || fromFolder(key, extraction.values.get(key) ?? null);
  return {
    ...extraction,
    values,
    remove: extraction.remove ? new Set([...extraction.remove].filter((key) => publishes(key, null))) : undefined,
    ignore: (key) => (extraction.ignore?.(key) ?? false) || (!values.has(key) && !deleted.has(key) && deferred(key)),
    republish: (key) => backToBase.has(key) || (extraction.republish?.(key) ?? false),
    published: extraction.published,
  };
}

function resendHeld(state: Guarded, device: string) {
  const held = state.heldOutbox;
  delete state.heldOutbox;
  if (!held?.length) return;
  for (const op of held) {
    const record = state.records[op.k];
    if (record && record.h === op.h) state.records[op.k] = { ...record, o: [device, state.seq + 1] };
  }
  state.outbox = [...held, ...state.outbox];
}

function settleRevival(scope: string, state: ScopeState) {
  const held = revivalBatches.get(scope);
  if (!held || held.length || state.outbox.length || state.journal?.length) return;
  revivalBatches.delete(scope);
  if (!doc.retired) return;
  delete doc.retired[scope];
  if (!Object.keys(doc.retired).length) delete doc.retired;
}

function resendRevival(scope: string, state: ScopeState, device: string) {
  const held = revivalBatches.get(scope);
  if (!held?.length) return;
  for (const file of held) {
    for (const op of file.ops) {
      const current = state.records[op.k];
      if (current && current.h >= op.h) continue;
      state.records[op.k] = { h: op.h, v: op.v, o: [device, state.seq + 1] };
      state.outbox.push(op);
    }
  }
  held.length = 0;
}

async function noteWhatThisMacHas(only?: string) {
  if (nativeReplicaSelected() && !pairingPending()) return;
  if (!await pushBookmarkSyncLinks()) throw new Error("Native bookmark sync link checkpoint refused");
  if (only === undefined) baselines = new Map();
  const scopes = [[APP_SCOPE, null] as const, ...Object.entries(doc.profiles).map(([id, link]) => [`p:${link.syncId}`, id] as const)];
  const toNote = scopes.flatMap(([scope, profileId]) =>
    (profileId === null ? appAdapters(false, true) : profileAdapters(profileId, false, true))
      .filter((adapter) => adapter.prefix !== "ext:" && !adapter.ownsItsChanges && (only === undefined || adapter.prefix === only))
      .map((adapter) => [scope, adapter] as const),
  );
  const passwordsLast = [...toNote.filter(([, a]) => a.prefix !== "pw:"), ...toNote.filter(([, a]) => a.prefix === "pw:")];
  for (const [scope, adapter] of passwordsLast) {
    if (baselineOf(scope, adapter.prefix)) continue;
    try {
      if (__DEV__) jsReplica.baselineExtractions++;
      const extraction = await adapter.extract(() => undefined, () => false, Date.now(), () => false, () => undefined, () => undefined, () => false);
      if (extraction) noteBaseline(scope, adapter.prefix, extraction);
    } catch (error) {
      const name = isObject(error) ? error.name : undefined;
      const code = isObject(error) ? error.code : undefined;
      console.warn(`[sync] ${adapterLogPrefix(adapter.prefix)} wasn't ready to note what this Mac had`, { name: typeof name === "string" ? name : "Error", ...(typeof code === "string" || typeof code === "number" ? { code } : {}) });
    }
  }
}

const rebuildingAny = () => Object.values(doc.scopes).some((state) => !!(state as Guarded).rebuild);

function freshScope(scope: string, extra: Partial<ScopeState> = {}): ScopeState {
  const seq = doc.retired?.[scope];
  if (seq === undefined) return { ...emptyScope(), ...extra };
  if (nativeReplicaSelected() && !pairingPending()) return { ...emptyScope(), ...extra, seq };
  const { [scope]: _gone, ...rest } = doc.retired!;
  if (Object.keys(rest).length) doc.retired = rest;
  else delete doc.retired;
  return { ...emptyScope(), ...extra, seq };
}

const errorText = (error: unknown) => (error instanceof Error ? error.message : String(error));

function pairedTheme(app: ScopeState, syncId: string): Pick<Profile, "theme"> | null {
  const record = app.records[`pth:${syncId}`]?.v;
  if (record) return themeFromRecord(record, app.records[themeAngleKey(syncId)]?.v);
  const profile = app.records[`prof:${syncId}`]?.v as ProfileRecord | null | undefined;
  return profile ? legacyThemeOf(profile) : null;
}

function settledTheme(app: ScopeState, syncId: string): boolean {
  const record = app.records[`pth:${syncId}`]?.v;
  return !!record && !!themeFromRecord(record);
}

function pairTheme(app: ScopeState, profileId: string, link: ProfileLink) {
  const theme = pairedTheme(app, link.syncId);
  link.themeAdopting = true;
  if (theme) {
    try {
      applySyncedProfilePatch(profileId, theme);
    } catch (error) {
      const keys = app.records[`pth:${link.syncId}`]?.v ? [`pth:${link.syncId}`, themeAngleKey(link.syncId)] : [`prof:${link.syncId}`];
      for (const key of keys) {
        if (!app.records[key] || app.base[key] !== canonical(app.records[key]!.v)) continue;
        if (key.startsWith("prof:")) {
          const profile = readWorkspace("profiles").profiles[profileId]!;
          app.base[key] = canonical({ n: profile.name, c: profile.color, i: profile.icon, ...(profileId === DEFAULT_PROFILE_ID ? { d: true } : {}) });
        } else delete app.base[key];
      }
      app.unapplied = [...new Set([...app.unapplied, ...keys.filter((key) => !!app.records[key])])];
      throw error;
    }
  }
  if (settledTheme(app, link.syncId)) delete link.themeAdopting;
  else link.themeAdopting = true;
}

function settleAppliedThemes(app: ScopeState | undefined) {
  if (!app) return;
  for (const link of Object.values(doc.profiles)) {
    if (!link.themeAdopting) continue;
    const key = `pth:${link.syncId}`;
    const record = app.records[key]?.v;
    if (record && themeFromRecord(record) && app.base[key] === canonical(record)) delete link.themeAdopting;
  }
}

function confirmThemes(app: ScopeState) {
  settleAppliedThemes(app);
  if (app.pending > 0 || Object.keys(app.damaged).length > 0) return;
  if (Object.values(app.files).some((f) => f.k === "bad")) return;
  for (const link of Object.values(doc.profiles)) {
    if (!link.themeAdopting) continue;
    if ([`prof:${link.syncId}`, `pth:${link.syncId}`, themeAngleKey(link.syncId)].some((key) => app.unapplied.includes(key))) continue;
    const record = app.records[`pth:${link.syncId}`];
    if (!record || record.v === null) delete link.themeAdopting;
  }
}

function themeAdopted(profileId: string) {
  const link = doc.profiles[profileId];
  if (link?.themeAdopting) delete link.themeAdopting;
}

let importThemeAdoptions: Promise<unknown> = Promise.resolve();

export function adoptProfileThemeForImport(profileId: string): Promise<boolean> {
  const operation = importThemeAdoptions.catch(() => {}).then(async () => {
    if (persistenceRefused()) return false;
    if (!metadataLoaded) load();
    if (newerFormat || syncHeld() || (doc.v === 2 && (pairingPending() || !pairingAdmitted))) return false;
    const profile = readWorkspace("profiles").profiles[profileId];
    if (!profile || isIncognitoProfile(profileId)) return false;
    const expected = generation;
    const link = doc.profiles[profileId];
    const marker = link?.themeAdopting;
    if (link) delete link.themeAdopting;
    let accepted = false;
    try {
      if (nativeReplicaSelected()) {
        if (link && !await saveNativePreferences({ field: "themeAdopting", profileId, syncId: link.syncId, value: undefined })) return false;
      } else if (doc.v === 2 && !nativeReplicaSelected()) {
        await writePairingDoc({ ...doc }, expected, false);
      } else {
        for (let attempt = 0; attempt < 3; attempt++) {
          const { scopes, ...meta } = doc;
          const json = diskSyncMetadata(loaded ? { ...meta, seqs: Object.fromEntries(Object.entries(scopes).map(([key, state]) => [key, writtenSeq(state)])) } : meta);
          if (await saveDocument(DOC, json) === false || expected !== generation || persistenceRefused()) return false;
          if (readDocument(DOC) !== json) return false;
          const { scopes: currentScopes, ...currentMeta } = doc;
          const current = diskSyncMetadata(loaded ? { ...currentMeta, seqs: Object.fromEntries(Object.entries(currentScopes).map(([key, state]) => [key, writtenSeq(state)])) } : currentMeta);
          if (current !== json) continue;
          savedJson = json;
          break;
        }
      }
      const persisted = JSON.parse(readDocument(DOC) ?? "null");
      accepted = expected === generation && !persistenceRefused() && !!persisted && !persisted.profiles?.[profileId]?.themeAdopting && !doc.profiles[profileId]?.themeAdopting;
      if (accepted && doc.enabled) scheduleSync(AFTER_EDIT_MS);
      return accepted;
    } catch {
      return false;
    } finally {
      if (!accepted && marker && link && doc.profiles[profileId] === link && expected === generation) link.themeAdopting = marker;
    }
  });
  importThemeAdoptions = operation;
  return operation;
}

function linkProfiles(app: ScopeState) {
  if (newerFormat || pairingPending()) return;
  const s = readWorkspace("profiles", "profileOrder");
  const remote = [...visible(app, "prof:")].map(([k, v]) => [k.slice(5), v as ProfileRecord] as const);
  const taken = new Set(Object.values(doc.profiles).map((l) => l.syncId));
  const refused: unknown[] = [];
  for (const id of s.profileOrder) {
    const profile = s.profiles[id];
    if (!profile || isIncognitoProfile(id) || doc.profiles[id]) continue;
    const match = doc.joining
      ? remote.find(([syncId, r]) => !taken.has(syncId) && (id === DEFAULT_PROFILE_ID ? r.d : r.n === profile.name))?.[0]
      : undefined;
    const syncId = match ?? SyncNative!.newDeviceId();
    doc.profiles[id] = { syncId, enabled: true };
    taken.add(syncId);
    if (match) {
      doc.scopes[`p:${syncId}`] = freshScope(`p:${syncId}`, { awaitRemote: true });
      try {
        pairTheme(app, id, doc.profiles[id]!);
      } catch (error) {
        refused.push(error);
      }
    }
  }
  for (const [id, link] of Object.entries(doc.profiles)) if (!s.profiles[id] && !link.retire) link.retire = true;
  if (refused.length) throw refused[0];
}

async function resetFromElsewhere(interrupted?: () => boolean) {
  SyncNative?.invalidatePairing?.("forget");
  if (newerFormat || doc.v === 2) return publishUi({ status: "stalled", error: PAIRING_RECOVERY });
  await SyncNative?.forget(doc.deviceId!);
  if (interrupted?.()) return;
  generation++;
  doc = { ...emptyDoc(), folder: doc.folder, customSyncFolder: doc.customSyncFolder, types: doc.types, stopGeneration: doc.stopGeneration,
    stopCleanupFolder: doc.stopCleanupFolder, syncDeleteNotices: doc.syncDeleteNotices };
  passwordAdapters.clear();
  extensionAdapters.clear();
  clearJournal();
  save();
  publishUi({ status: "reset", error: "This device is out of sync. Sync may have been reset from another device." });
}

function remoteTabRecords(): Record<string, { deviceId: string; name: string; tabs: DeviceTabs["tabs"] }[]> {
  return Object.fromEntries(Object.entries(doc.profiles).flatMap(([id, link]) => {
    const scope = doc.scopes[`p:${link.syncId}`];
    if (!scope || !link.enabled) return [];
    const records = [...visible(scope, "tabs:")].map(([key, value]) => {
      const { n: name, tabs } = value as DeviceTabs;
      return { deviceId: key.slice(5), name, tabs };
    });
    return [[id, records] as const];
  }));
}

function summarize(): Pick<SyncUi, "devices" | "remoteTabs" | "remoteProfiles"> {
  const app = doc.scopes[APP_SCOPE];
  if (!app) return { devices: [], remoteTabs: {}, remoteProfiles: [] };
  const lastSeen = new Map<string, number>();
  for (const scope of Object.values(doc.scopes)) {
    for (const [device, at] of Object.entries(scope.seen)) lastSeen.set(device, Math.max(at, lastSeen.get(device) ?? 0));
  }
  const records = new Map([...visible(app, "dev:")].map(([k, v]) => [k.slice(4), v as DeviceRecord]));
  const devices: SyncedDevice[] = [...records].map(([id, { n, version }]) => ({
    id, name: n, lastSeen: lastSeen.get(id) ?? null, current: id === doc.deviceId,
    ...(typeof version === "string" ? { version } : {}),
  }));
  devices.sort((a, b) => Number(b.current) - Number(a.current) || (b.lastSeen ?? 0) - (a.lastSeen ?? 0));
  const remoteTabs = __DEV__ ? Object.fromEntries(
    Object.entries(remoteTabRecords()).map(([profileId, entries]) => [profileId, entries
      .filter(({ deviceId, tabs }) => deviceId !== doc.deviceId && records.has(deviceId) && tabs.length > 0)
      .map(({ deviceId, name, tabs }) => ({ deviceId, name: records.get(deviceId)?.n || name || "Unknown Device", tabs: tabs.map((t) => ({ url: t.u, title: t.t })) }))]),
  ) : {};
  const linked = new Set(Object.values(doc.profiles).map((l) => l.syncId));
  const removing = new Set(doc.removing?.flatMap((r) => r.ids));
  const remoteProfiles = [...visible(app, "prof:")]
    .filter(([k]) => !linked.has(k.slice(5)) && !removing.has(k.slice(5)))
    .map(([k, v]): RemoteProfile => {
      const syncId = k.slice(5);
      const record = v as ProfileRecord;
      const { adds, sharesWith, waitingFor } = sharedDataChain(syncId);
      const ownerName = adds[1] ? remoteProfileRecord(adds[1])?.n : sharesWith ? readWorkspace("profiles").profiles[sharesWith]?.name : undefined;
      return {
        syncId,
        name: record.n,
        color: record.c,
        icon: record.i,
        ...(ownerName !== undefined ? { sharesWith: { name: ownerName, added: !!adds[1] } } : {}),
        ...(waitingFor ? { waiting: true as const } : {}),
        ...removalOffer(syncId),
      };
    });
  return { devices, remoteTabs, remoteProfiles };
}

export async function folderInfo(path?: string | null): Promise<FolderInfo | null> {
  return (await SyncNative?.folderInfo(path ?? doc.folder ?? null)) ?? null;
}

export async function moveSyncFolder(device: string, expected: number): Promise<string | null> {
  const authorize = SyncNative?.authorizeFolderMove;
  if (!authorize || stopping || nativeReplicaSelected() || syncHeld() || generation !== expected || doc.deviceId !== device) {
    return "Sync changed. Open Settings and try again.";
  }
  stopping = true;
  clearTimeout(timer);
  try {
    await cycleFinished;
    await drainSyncWrites();
    if (generation !== expected || !doc.enabled || doc.deviceId !== device) return "Sync changed. Open Settings and try again.";
    const prior = doc.customSyncFolder;
    doc.customSyncFolder = false;
    save();
    await drainSyncWrites();
    const read = readDocument(DOC);
    if (!read || logicalSyncDocument(JSON.parse(read)).customSyncFolder !== false) {
      doc.customSyncFolder = prior;
      return "Solara couldn’t save the folder choice. Try again.";
    }
    return await authorize(device, expected);
  } finally {
    stopping = false;
    scheduleSync(0);
  }
}

function setSyncFolder(path: string) {
  SyncNative?.invalidatePairing?.("folder");
  if (!metadataLoaded) load();
  if (doc.enabled || stopping || turningOn) return false;
  doc.folder = path;
  delete doc.stopCleanupPrior;
  doc.customSyncFolder = true;
  const saved = save({ field: "folder", value: path });
  publishUi();
  return saved;
}

export async function chooseSyncFolder(): Promise<string | null> {
  SyncNative?.invalidatePairing?.("folder");
  const picked = (await SyncNative?.chooseFolder(doc.folder)) ?? null;
  if (picked && await setSyncFolder(picked) === false) return null;
  return picked;
}

function deadline<T>(work: Promise<T>): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    const timeout = setTimeout(() => reject(new Error("Sync is still downloading. Try again when the folder is available.")), 10_000);
    work.then((value) => { clearTimeout(timeout); resolve(value); }, (error) => { clearTimeout(timeout); reject(error); });
  });
}

function withPairingPreferences(next: SyncDoc): SyncDoc {
  const profiles = { ...next.profiles };
  for (const [id, preference] of profilePreferences) {
    const link = profiles[id];
    if (!link || link.syncId !== preference.syncId) continue;
    profiles[id] = { ...link, enabled: preference.enabled };
    if (preference.enabled) delete profiles[id]!.retire;
    else profiles[id]!.retire = true;
  }
  return { ...next, types: { ...next.types, ...typePreferences }, profiles };
}

async function writePairingDoc(next: SyncDoc, expected: number, phaseChange = true) {
  const write = pairingWrites.catch(() => {}).then(async () => {
    if (expected !== generation || newerFormat) throw new Error(PAIRING_RECOVERY);
    let candidate = phaseChange ? next : { ...doc, ...(loaded ? { seqs: Object.fromEntries(Object.entries(doc.scopes).map(([key, state]) => [key, writtenSeq(state)])) } : {}) };
    let conflicts = 0;
    for (;;) {
      if (expected !== generation || persistenceRefused()) throw new Error(PAIRING_RECOVERY);
      candidate = withPairingPreferences(candidate);
      const current = readDocument(DOC);
      const receiptsOnly = preserveThemeAcknowledgements(candidate, current);
      if (conflicts > 0 && !receiptsOnly) throw new Error(PAIRING_RECOVERY);
      const { scopes, ...meta } = candidate;
      const json = diskSyncMetadata(meta);
      if (!(await saveDocumentIfCurrent(DOC, current, json))) {
        if (++conflicts === 3) throw new Error(PAIRING_RECOVERY);
        continue;
      }
      conflicts = 0;
      if (readDocument(DOC) !== json || expected !== generation) throw new Error(PAIRING_RECOVERY);
      const latest = withPairingPreferences(candidate);
      const { scopes: _scopes, ...latestMeta } = latest;
      if (diskSyncMetadata(latestMeta) !== json) { candidate = latest; continue; }
      if (phaseChange) doc = latest;
      else { doc.types = latest.types; doc.profiles = latest.profiles; doc.seqs = latest.seqs; }
      savedJson = json;
      break;
    }
  });
  pairingWrites = write;
  await write;
}

async function checkpointPairing(phase: Bootstrap["phase"], replica: BootstrapReplica, expected: number, links?: SyncDoc["profiles"]) {
  if (!doc.installation || expected !== generation) throw new Error(PAIRING_RECOVERY);
  replica.revision++;
  const text = JSON.stringify(replica);
  const name = `sync-bootstrap-${replica.transaction}-${replica.revision}.nns`;
  const sealed = await deadline(sealLocal(text, "state"));
  if (!sealed || expected !== generation) throw new Error(PAIRING_RECOVERY);
  if (await saveDocument(name, sealed) === false) throw new Error(PAIRING_RECOVERY);
  if (readDocument(name) !== sealed || expected !== generation) throw new Error(PAIRING_RECOVERY);
  const next = { ...doc, ...(links ? { profiles: links } : {}), joining: phase !== "ready" && phase !== "onboarding-completed" && phase !== "stopped", bootstrap: { phase, transaction: replica.transaction, generation: replica.generation, checkpoint: { name, digest: digest(text) } } };
  await writePairingDoc(next, expected);
  pairingReplica = replica;
}

function resetRuntime() {
  nativePasswordUi = undefined;
  unverified = new Set();
  firstLooks = new Map();
  freshDelivered = new Map();
  revivalBatches = new Map();
  passwordAdapters.clear();
  extensionAdapters.clear();
  journal = {};
  legacyJournal = new Set();
  legacyJournalOnDisk = false;
  journalRefused = false;
  stateGeneration = null;
  written = null;
  stateCleared = true;
  compactNext = false;
  recordsKnown = false;
  bootstrapRead = null;
}

async function initializePairing(installation: PairingInstallation, host: PairingNative, expected: number) {
  if (expected !== generation || newerFormat || doc.enabled || (doc.stopGeneration ?? 0) > installation.stopGeneration) throw new Error(PAIRING_RECOVERY);
  if (installation.priorState !== undefined && installation.priorState !== (doc.stopCleanupPrior ?? priorStateOf(savedJson))) throw new Error(PAIRING_RECOVERY);
  const next: SyncDoc = {
    ...emptyDoc(), v: 2, types: doc.types, profiles: doc.profiles, enabled: true, folder: installation.folder, deviceId: installation.deviceId,
    setupAt: Date.now(), joining: true, joinTransaction: installation.transaction, installation, stopGeneration: installation.stopGeneration,
    customSyncFolder: doc.folder === installation.folder && doc.customSyncFolder === true,
    stopCleanupFolder: doc.stopCleanupFolder, syncDeleteNotices: doc.syncDeleteNotices,
    bootstrap: { phase: "awaiting-profile", transaction: installation.transaction, generation: installation.generation },
  };
  await writePairingDoc(next, expected);
  await deadline(host.acknowledgePairingInitialization(installation.transaction, installation.generation));
  if (expected !== generation) throw new Error(PAIRING_RECOVERY);
  resetRuntime();
  pairingReadyAcknowledged = false;
  pairingNative = host;
  pairingAdmitted = true;
  pairingReplica = { transaction: installation.transaction, generation: installation.generation, revision: 0, app: { ...emptyScope(), awaitRemote: true } };
  loaded = true;
  locked = false;
  publishUi({ status: "starting", error: null });
  scheduleSync(0);
}

export async function joinFromPairing(request: PairingRequest, host: PairingNative): Promise<{ ok: true } | { error: string }> {
  if (nativeReplicaSelected()) return { error: PAIRING_RECOVERY };
  if (persistenceRefused()) return { error: SESSION_UNREADABLE };
  if (!metadataLoaded) load();
  if (pairingRecovery) await pairingRecovery;
  if (newerFormat) return { error: NEWER_FORMAT };
  if (!SyncNative || syncHeld() || doc.enabled || turningOn || stopping || pairingAdmission || pairingRecovery) return { error: "Sync cannot join while another sync operation is in progress." };
  if (!request || typeof request.handle !== "string" || !request.handle || !Number.isSafeInteger(request.stopGeneration) || request.stopGeneration < (doc.stopGeneration ?? 0) || !Number.isSafeInteger(request.generation) || request.generation <= (doc.bootstrap?.generation ?? 0)) return { error: PAIRING_RECOVERY };
  turningOn = true;
  try {
    return await admitPairing(request, host);
  } finally { turningOn = false; }
}

async function admitPairing(request: PairingRequest, host: PairingNative): Promise<{ ok: true } | { error: string }> {
  const expected = ++generation;
  const admission = { request, installation: null as PairingInstallation | null, generation: expected, host };
  pairingAdmission = admission;
  pairingNative = host;
  try {
    const installation = await deadline(host.consumeInstallation(request.handle, (doc.stopCleanupPrior ?? priorStateOf(savedJson))));
    admission.installation = installation;
    if (expected !== generation) {
      await host.stopInstallation(installation, doc.stopGeneration ?? request.stopGeneration + 1);
      return { error: PAIRING_RECOVERY };
    }
    if (!installationValid(installation) || !["folder", "folderIdentity", "cid", "generation", "stopGeneration"].every((key) => installation[key as keyof PairingInstallation] === request[key as keyof PairingRequest]) || (installation.priorState !== undefined && installation.priorState !== (doc.stopCleanupPrior ?? priorStateOf(savedJson)))) return { error: PAIRING_RECOVERY };
    if (installation.phase !== "prepared" || (doc.v === 2 && (installation.transaction === doc.joinTransaction || installation.account === doc.installation?.account))) return { error: PAIRING_RECOVERY };
    try { await deadline(host.saveInstallation(installation)); } catch {}
    const installed = await deadline(host.readInstallation(installation));
    if (expected !== generation || !installationValid(installed) || installed.phase !== "key-saved" || !sameInstallation(installation, installed)) return { error: PAIRING_RECOVERY };
    await initializePairing(installed, host, expected);
    return { ok: true };
  } catch (error) {
    if (expected === generation) publishStalled(error);
    return { error: errorText(error) };
  } finally {
    if (pairingAdmission === admission) pairingAdmission = null;
  }
}

export async function resumePairingInitialization(host: PairingNative): Promise<boolean> {
  if (nativeReplicaSelected()) return false;
  if (persistenceRefused()) return false;
  if (pairingRecovery) await pairingRecovery;
  if (newerFormat || stopping || pairingAdmission || turningOn || doc.v !== 2 || !doc.enabled || !doc.installation) return false;
  if (pairingAdmitted) return true;
  const recovery = recoverPairing(host);
  pairingRecovery = recovery;
  try {
    await recovery;
    return pairingAdmitted;
  } catch {
    publishUi({ status: "stalled", error: PAIRING_RECOVERY });
    return false;
  } finally {
    if (pairingRecovery === recovery) pairingRecovery = null;
  }
}

async function recoverPairing(host: PairingNative | null) {
  const expected = ++generation;
  pairingAdmitted = false;
  pairingReadyAcknowledged = false;
  if (doc.v === 2 && doc.bootstrap?.phase === "stopped") {
    publishUi({ status: "off", error: null });
    await SyncNative?.clearStoppedNativeCheckpoint?.(savedJson);
    return;
  }
  if (!host) throw new Error(PAIRING_RECOVERY);
  if (doc.v !== 2) {
    if (doc.enabled || turningOn) return;
    const marker = await deadline(host.recoverInstallation());
    if (!marker || expected !== generation) return;
    if (!installationValid(marker)) throw new Error(PAIRING_RECOVERY);
    const actual = await deadline(host.readInstallation(marker));
    if (expected !== generation || !installationValid(actual) || !sameInstallation(marker, actual)) throw new Error(PAIRING_RECOVERY);
    if (actual.phase === "prepared") {
      await deadline(host.stopInstallation(actual, actual.stopGeneration));
      return;
    }
    await initializePairing(actual, host, expected);
    return;
  }
  const installed = doc.installation;
  if (!installed || !bootstrapValid(doc)) throw new Error(PAIRING_RECOVERY);
  const actual = await deadline(host.readInstallation(installed));
  if (expected !== generation || !installationValid(actual) || actual.phase !== "key-saved" || !sameInstallation(installed, actual)) throw new Error(PAIRING_RECOVERY);
  const checkpoint = doc.bootstrap?.checkpoint;
  if (checkpoint) {
    const sealed = readDocument(checkpoint.name);
    const text = sealed ? await deadline(SyncNative!.openLocal(sealed, "state")) : null;
    if (!text || digest(text) !== checkpoint.digest) throw new Error(PAIRING_RECOVERY);
    const replica = JSON.parse(text) as unknown;
    if (!replicaValid(replica, installed)) throw new Error(PAIRING_RECOVERY);
    pairingReplica = replica;
    if (doc.bootstrap?.phase !== "awaiting-profile" && (!replica.plan || !bindingPlanValid(replica, replica.plan, doc.bootstrap?.phase === "ready" || doc.bootstrap?.phase === "onboarding-completed"))) throw new Error(PAIRING_RECOVERY);
    if ((doc.bootstrap?.phase === "ready" || doc.bootstrap?.phase === "onboarding-completed") && !replica.plan?.operations.every((op) => receiptMatches(op, replica.plan!.outcomes[op.key] ?? null))) throw new Error(PAIRING_RECOVERY);
  } else pairingReplica = { transaction: installed.transaction, generation: installed.generation, revision: 0, app: { ...emptyScope(), awaitRemote: true } };
  await deadline(host.acknowledgePairingInitialization(installed.transaction, installed.generation));
  if (doc.bootstrap?.phase === "ready" || doc.bootstrap?.phase === "onboarding-completed") {
    await deadline(host.acknowledgePairingReady(installed.transaction, installed.generation));
    if (expected !== generation) return;
    pairingReadyAcknowledged = true;
  }
  if (expected !== generation) return;
  loaded = true;
  locked = false;
  pairingAdmitted = true;
  if (!pairingPending()) {
    await noteWhatThisMacHas();
    if (nativeReplicaSelected()) doc.scopes = {};
    else if (readDocument(STATE)) {
      if (!(await loadState(expected)) || expected !== generation) return;
    } else doc.scopes = { [APP_SCOPE]: copyJson(pairingReplica.app) };
    keepNotes();
    if (!nativeReplicaSelected()) editJournal();
  }
  const recoveredClock = new Clock(installed.deviceId, doc.clock);
  for (const record of Object.values(pairingReplica.app.records)) recoveredClock.observe(record.h);
  doc.clock = recoveredClock.last;
  publishUi({ status: "starting", error: null });
  scheduleSync(500);
}

const validProfileRecord = (value: unknown): value is ProfileRecord => isObject(value) && typeof value.n === "string" && value.n.length > 0 && ["plum", "blue", "purple", "pink", "red", "orange", "yellow", "green", "neutral"].includes(value.c as string) && (value.i === null || typeof value.i === "string") && (value.d === undefined || value.d === true) && (value.th === undefined || value.th === null || !!legacyThemeOf(value as ProfileRecord));

export function localBootstrapValue(key: string, desired: unknown, links: SyncDoc["profiles"]) {
  const state = readWorkspace("profiles", "settings");
  if (key.startsWith("set:")) return { v: ownSetting(state.settings, key.slice(4) as keyof typeof state.settings) };
  const id = Object.entries(links).find(([, link]) => key === `prof:${link.syncId}` || key === `pth:${link.syncId}` || key === themeAngleKey(link.syncId) || key === `share:${link.syncId}`)?.[0];
  const profile = id ? state.profiles[id] : undefined;
  if (!profile) return null;
  const theme = ownTheme(profile);
  if (key.startsWith("prof:")) return { n: profile.name, c: profile.color, i: profile.icon, ...(isObject(desired) && "theme" in desired ? { theme: theme ?? null } : {}) };
  if (key.startsWith("pth:")) return key.endsWith(":angle") ? { a: theme?.angle ?? null, d: theme?.dark?.angle ?? null } : { theme: theme ?? null };
  if (key.startsWith("share:")) return { owner: profile.dataId ?? id };
  return null;
}

let bootstrapDiagnostic: { status: "offline" | "stalled"; error: string } = { status: "offline", error: "Waiting for the synced default profile and its required data." };
const incompatibleBootstrap = (error: string): null => { bootstrapDiagnostic = { status: "stalled", error }; return null; };

function bootstrapPlan(replica: BootstrapReplica): BindingPlan | null {
  bootstrapDiagnostic = { status: "offline", error: "Waiting for the synced default profile and its required data." };
  const app = replica.app;
  const remote = Object.entries(app.records).filter(([key, record]) => key.startsWith("prof:") && record.v !== null);
  if (remote.some(([, record]) => !validProfileRecord(record.v))) return incompatibleBootstrap("The synced profile metadata is invalid. Sync is paused until that profile can be recovered.");
  const defaults = remote.filter(([, record]) => (record.v as ProfileRecord).d === true);
  if (defaults.length > 1) return incompatibleBootstrap("More than one synced profile is marked as the default. Recover the default profile before this Mac can finish joining.");
  if (defaults.length !== 1 || !readWorkspace("profiles").profiles[DEFAULT_PROFILE_ID]) return null;
  const [defaultKey] = defaults[0]!;
  const defaultSyncId = defaultKey.slice(5);
  if (doc.profiles[DEFAULT_PROFILE_ID] && doc.profiles[DEFAULT_PROFILE_ID]!.syncId !== defaultSyncId) return incompatibleBootstrap("The synced default profile conflicts with this Mac’s existing profile link. Recover that link before joining can continue.");
  const links = copyJson(doc.profiles);
  links[DEFAULT_PROFILE_ID] ??= { syncId: defaultSyncId, enabled: true, themeAdopting: true };
  const taken = new Set(Object.values(links).map((link) => link.syncId));
  const store = readWorkspace("profiles", "profileOrder");
  for (const id of store.profileOrder) {
    if (id === DEFAULT_PROFILE_ID || links[id] || isIncognitoProfile(id)) continue;
    const matches = remote.filter(([key, record]) => !taken.has(key.slice(5)) && (record.v as ProfileRecord).n === store.profiles[id]?.name);
    if (matches.length === 1) {
      const syncId = matches[0]![0].slice(5);
      links[id] = { syncId, enabled: true, themeAdopting: true };
      taken.add(syncId);
    }
  }
  const keys = new Set<string>([defaultKey]);
  for (const link of Object.values(links)) {
    const key = `prof:${link.syncId}`;
    if (!app.records[key]?.v) continue;
    keys.add(key);
    const themeKey = `pth:${link.syncId}`;
    const angle = themeAngleKey(link.syncId);
    if (app.records[angle]?.v && !app.records[themeKey]?.v) return null;
    if (app.records[themeKey]?.v) {
      if (!themeFromRecord(app.records[themeKey]!.v, app.records[angle]?.v)) return null;
      keys.add(themeKey);
      if (app.records[angle]?.v) keys.add(angle);
    }
    const shareKey = `share:${link.syncId}`;
    if (app.records[shareKey]?.v) {
      const share = app.records[shareKey]!.v;
      if (!isObject(share) || typeof share.o !== "string" || !validProfileRecord(app.records[`prof:${share.o}`]?.v) || !taken.has(share.o)) return null;
      const localId = Object.entries(links).find(([, current]) => current.syncId === link.syncId)?.[0];
      const ownerId = Object.entries(links).find(([, current]) => current.syncId === share.o)?.[0];
      if (!localId || !ownerId || (store.profiles[localId]?.dataId ?? localId) !== (store.profiles[ownerId]?.dataId ?? ownerId)) return incompatibleBootstrap("The synced profile’s browser-data sharing conflicts with this Mac’s existing data groups. Existing local data has been kept; this sharing relationship needs recovery before joining can continue.");
      keys.add(shareKey);
      keys.add(`prof:${share.o}`);
    }
  }
  for (const key of Object.keys(app.records)) if (key.startsWith("set:") && app.records[key]?.v !== null && (SYNCED_SETTINGS as readonly string[]).includes(key.slice(4))) {
    const value = fromLegacy(app.records[key]!.v);
    if (!isObject(value) || !("v" in value)) return null;
    const sample = DEFAULT_SETTINGS[key.slice(4) as keyof typeof DEFAULT_SETTINGS];
    if (sample !== null && typeof value.v !== typeof sample) return null;
    if (Array.isArray(sample) !== Array.isArray(value.v)) return null;
    keys.add(key);
  }
  const plan: BindingPlan = { defaultKey, links, evidence: {}, operations: [], outcomes: {} };
  for (const key of keys) {
    const evidence = evidenceOf(app, key);
    if (!evidence) return null;
    plan.evidence[key] = evidence;
    const value = evidence.record.v;
    let desired: unknown = key.startsWith("set:") ? fromLegacy(value) : value;
    if (key.startsWith("prof:")) {
      const record = value as ProfileRecord;
      const legacy = !app.records[`pth:${key.slice(5)}`]?.v ? legacyThemeOf(record) : null;
      desired = { n: record.n, c: record.c, i: record.i, ...(legacy ? { theme: legacy.theme } : {}) };
    } else if (key.startsWith("pth:")) {
      const syncId = key.slice(4).replace(/:angle$/, "");
      const theme = themeFromRecord(app.records[`pth:${syncId}`]?.v, app.records[themeAngleKey(syncId)]?.v)?.theme ?? null;
      desired = key.endsWith(":angle") ? { a: theme?.angle ?? null, d: theme?.dark?.angle ?? null } : { theme };
    } else if (key.startsWith("share:")) {
      const owner = (value as ShareRecord).o;
      const local = Object.entries(links).find(([, link]) => link.syncId === owner)?.[0];
      if (!local) return null;
      desired = { owner: store.profiles[local]?.dataId ?? local };
    }
    const before = localBootstrapValue(key, desired, links);
    const linked = Object.values(links).find((link) => key.endsWith(link.syncId) || key === themeAngleKey(link.syncId));
    const optedOut = key.startsWith("set:") ? !doc.types.settings : linked?.enabled === false;
    plan.operations.push({ operationId: `${replica.transaction}:${replica.generation}:${key}:${evidence.record.h}:${evidence.digest}`, transaction: replica.transaction, generation: replica.generation, key, desired, before, localValue: optedOut ? before : desired, disposition: optedOut ? "opt-out" : "applied" });
  }
  return plan;
}

function historicalBindingKeys(replica: BootstrapReplica, plan: BindingPlan): string[] | null {
  const app = replica.app;
  const profiles = Object.entries(app.records).filter(([key, record]) => key.startsWith("prof:") && record.v !== null);
  if (profiles.some(([, record]) => !validProfileRecord(record.v))) return null;
  const defaults = profiles.filter(([, record]) => (record.v as ProfileRecord).d === true);
  if (defaults.length !== 1 || defaults[0]![0] !== plan.defaultKey) return null;
  const keys = new Set<string>([plan.defaultKey]);
  for (const link of Object.values(plan.links)) {
    if (!app.records[`prof:${link.syncId}`]?.v) continue;
    keys.add(`prof:${link.syncId}`);
    const theme = `pth:${link.syncId}`;
    const angle = themeAngleKey(link.syncId);
    if (app.records[angle]?.v && !app.records[theme]?.v) return null;
    if (app.records[theme]?.v) {
      if (!themeFromRecord(app.records[theme]!.v, app.records[angle]?.v)) return null;
      keys.add(theme);
      if (app.records[angle]?.v) keys.add(angle);
    }
    const share = `share:${link.syncId}`;
    if (app.records[share]?.v) {
      const value = app.records[share]!.v;
      if (!isObject(value) || typeof value.o !== "string" || !validProfileRecord(app.records[`prof:${value.o}`]?.v) || !Object.values(plan.links).some((candidate) => candidate.syncId === value.o)) return null;
      keys.add(share);
      keys.add(`prof:${value.o}`);
    }
  }
  for (const key of Object.keys(app.records)) if (key.startsWith("set:") && app.records[key]?.v !== null && (SYNCED_SETTINGS as readonly string[]).includes(key.slice(4))) keys.add(key);
  return [...keys].sort();
}

function bindingPlanValid(replica: BootstrapReplica, plan: BindingPlan, historical = false): boolean {
  if (!isObject(plan) || !isObject(plan.links) || !isObject(plan.evidence) || !Array.isArray(plan.operations) || !plan.operations.length || !isObject(plan.outcomes)) return false;
  const expected = historical ? null : bootstrapPlan(replica);
  if ((!historical && (!expected || expected.defaultKey !== plan.defaultKey)) || typeof plan.defaultKey !== "string" || !plan.links[DEFAULT_PROFILE_ID] || plan.links[DEFAULT_PROFILE_ID]!.syncId !== plan.defaultKey.slice(5)) return false;
  if (doc.bootstrap?.phase !== "binding-persisted" && doc.profiles[DEFAULT_PROFILE_ID]?.syncId !== plan.links[DEFAULT_PROFILE_ID]!.syncId) return false;
  for (const [id, link] of Object.entries(plan.links)) if (doc.profiles[id] && doc.profiles[id]!.syncId !== link.syncId) return false;
  if (!planCurrent(replica.app, plan)) return false;
  const required = historical ? historicalBindingKeys(replica, plan) : expected!.operations.map((op) => op.key).sort();
  if (!required) return false;
  if (canonical(Object.keys(plan.evidence).sort()) !== canonical(required) || canonical(plan.operations.map((op) => op.key).sort()) !== canonical(required)) return false;
  return plan.operations.every((op) => op.transaction === replica.transaction && op.generation === replica.generation && typeof op.operationId === "string" && op.operationId.startsWith(`${replica.transaction}:${replica.generation}:${op.key}:`) && ["applied", "local-choice", "opt-out"].includes(op.disposition) && (historical || canonical(op.desired) === canonical(expected!.operations.find((current) => current.key === op.key)!.desired)));
}

async function runBootstrapCycle(interrupted?: () => boolean) {
  if (__DEV__) jsReplica.bootstrapCycles++;
  if (newerFormat || syncHeld() || !doc.enabled || !doc.installation || !pairingNative || !pairingReplica || pairingRecovery || stopping || running || !loaded) return;
  running = true;
  const expected = generation;
  const bootstrapActive = () => expected === generation && !interrupted?.();
  const installed = doc.installation;
  const host = pairingNative;
  try {
    const actual = await deadline(host.readInstallation(installed));
    if (!bootstrapActive() || !installationValid(actual) || actual.phase !== "key-saved" || !sameInstallation(actual, installed)) throw new Error(PAIRING_RECOVERY);
    if (doc.bootstrap?.phase === "ready" || doc.bootstrap?.phase === "onboarding-completed") {
      await deadline(host.acknowledgePairingReady(installed.transaction, installed.generation));
      if (!bootstrapActive()) return;
      pairingReadyAcknowledged = true;
      doc.scopes = { [APP_SCOPE]: copyJson(pairingReplica.app) };
      recordsKnown = true;
      publishUi({ status: "starting", error: null });
      return;
    }
    if (bootstrapRead && bootstrapRead.generation === expected && !bootstrapRead.settled) {
      publishUi({ status: "offline", error: "Waiting for the existing sync-folder read to finish." });
      return;
    }
    if (!bootstrapRead || bootstrapRead.generation !== expected) {
      const replica = copyJson(pairingReplica);
      const clock = new Clock(installed.deviceId, doc.clock);
      const read = { generation: expected, replica, clock, settled: false, promise: Promise.resolve(new Set<string>()) };
      read.promise = (async () => {
        const route = await SyncNative!.resolveCycleFolder?.(doc.icloudMovedFolder ?? installed.folder);
        if (!bootstrapActive() || (route && route.status !== "ok")) throw new Error(PAIRING_RECOVERY);
        return pull(replica.app, folderTransport(SyncNative!, route?.folder ?? installed.folder), APP_SCOPE, clock, Date.now());
      })();
      bootstrapRead = read;
      void read.promise.then(() => { read.settled = true; }, () => { read.settled = true; });
    }
    const reading = bootstrapRead;
    let changed: Set<string>;
    try { changed = await deadline(reading.promise); } catch (error) {
      if (reading.settled && bootstrapRead === reading) bootstrapRead = null;
      throw error;
    }
    if (!bootstrapActive()) return;
    const { replica, clock } = reading;
    if (bootstrapRead === reading) bootstrapRead = null;
    doc.clock = clock.last;
    replica.app.unapplied = [...new Set([...replica.app.unapplied, ...changed])];
    if (replica.plan && !bindingPlanValid(replica, replica.plan)) {
      (replica.superseded ??= []).push(replica.plan);
      delete replica.plan;
      await checkpointPairing("awaiting-profile", replica, expected);
      if (!bootstrapActive()) return;
    }
    if (!replica.plan) {
      const plan = bootstrapPlan(replica);
      if (!plan) {
        if (!doc.bootstrap?.checkpoint || canonical(replica.app) !== canonical(pairingReplica.app)) await checkpointPairing("awaiting-profile", replica, expected);
        if (bootstrapActive()) publishUi(bootstrapDiagnostic);
        return;
      }
      replica.plan = plan;
      await checkpointPairing("binding-persisted", replica, expected);
    }
    const plan = replica.plan;
    if (!plan || !bootstrapActive()) return;
    if (doc.bootstrap?.phase === "binding-persisted") await checkpointPairing("applying", replica, expected, plan.links);
    const adapters = appAdapters(false).filter((adapter) => adapter.prefix !== "dev:");
    for (const operation of plan.operations) {
      if (!bootstrapActive()) return;
      const current = localBootstrapValue(operation.key, operation.desired, plan.links);
      const prior = plan.outcomes[operation.key];
      const journalChoice = editJournal()?.entry(APP_SCOPE, operation.key);
      const priorIntent = canonical({ disposition: operation.disposition, value: operation.localValue });
      const chosenSetting = operation.key.startsWith("set:") && readWorkspace("settings").settings.chosen?.includes(operation.key.slice(4) as typeof SYNCED_SETTINGS[number]);
      if (operation.disposition !== "opt-out" && (journalChoice || chosenSetting || (canonical(current) !== canonical(operation.before) && canonical(current) !== canonical(operation.desired)))) {
        operation.disposition = "local-choice";
        operation.localValue = current;
      }
      const link = Object.values(plan.links).find((value) => operation.key.endsWith(value.syncId) || operation.key === themeAngleKey(value.syncId));
      if ((operation.key.startsWith("set:") && !doc.types.settings) || link?.enabled === false) {
        operation.disposition = "opt-out";
        operation.localValue = current;
      }
      if (priorIntent !== canonical({ disposition: operation.disposition, value: operation.localValue })) {
        operation.operationId = `${installed.transaction}:${installed.generation}:${operation.key}:intent-${replica.revision + 1}`;
        delete plan.outcomes[operation.key];
        await checkpointPairing("applying", replica, expected, plan.links);
        if (!bootstrapActive()) return;
      }
      if (prior && receiptMatches(operation, prior) && canonical(current) === canonical(operation.localValue)) continue;
      const durable = canonical(current) === canonical(operation.localValue)
        ? await deadline(host.reconcileApplied(operation))
        : null;
      if (!bootstrapActive()) return;
      if (receiptMatches(operation, durable) && canonical(current) === canonical(operation.localValue)) {
        plan.outcomes[operation.key] = durable;
        await checkpointPairing("applying", replica, expected, plan.links);
        continue;
      }
      if (operation.disposition === "applied" && canonical(current) !== canonical(operation.desired)) {
        const adapter = adapters.find((a) => operation.key.startsWith(a.prefix));
        if (!adapter) throw new Error(PAIRING_RECOVERY);
        const result = await deadline(Promise.resolve(adapter.apply(visible(replica.app, adapter.prefix), new Set([operation.key]), (key) => replica.app.base[key] ? JSON.parse(replica.app.base[key]!) as unknown : undefined, { known: (key) => key in replica.app.records, stamp: (key) => replica.app.records[key]?.h, now: Date.now(), horizon: 90 * 86_400_000, joined: false })));
        if (!bootstrapActive()) return;
        if (result === false || (result instanceof Set && !result.has(operation.key))) throw new Error("A required synced setting could not be applied.");
      }
      const local = localBootstrapValue(operation.key, operation.desired, plan.links);
      if (canonical(local) !== canonical(operation.localValue)) throw new Error("A required synced setting has not been applied yet.");
      const receipt = await deadline(host.checkpointApplied({ ...operation, localValue: local }));
      if (!bootstrapActive()) return;
      if (!receiptMatches(operation, receipt)) throw new Error(PAIRING_RECOVERY);
      if (canonical(localBootstrapValue(operation.key, operation.desired, plan.links)) !== canonical(operation.localValue)) throw new Error("A local choice changed while its sync application was being saved. Sync will reconcile it before continuing.");
      plan.outcomes[operation.key] = receipt;
      if (operation.disposition === "applied") replica.app.base[operation.key] = canonical(replica.app.records[operation.key]!.v);
      replica.app.unapplied = replica.app.unapplied.filter((key) => key !== operation.key);
      await checkpointPairing("applying", replica, expected, plan.links);
    }
    if (!bootstrapActive() || !plan.operations.every((op) => receiptMatches(op, plan.outcomes[op.key] ?? null))) return;
    replica.app.joined = true;
    delete replica.app.awaitRemote;
    await checkpointPairing("ready", replica, expected, plan.links);
    if (!bootstrapActive()) return;
    await deadline(host.acknowledgePairingReady(installed.transaction, installed.generation));
    if (!bootstrapActive()) return;
    pairingReadyAcknowledged = true;
    doc.scopes = { [APP_SCOPE]: copyJson(replica.app) };
    doc.clock = clock.last;
    recordsKnown = true;
    publishUi({ status: "starting", error: null });
  } catch (error) {
    if (bootstrapActive()) publishStalled(error);
  } finally {
    running = false;
    if (bootstrapActive() && doc.enabled && !persistenceRefused()) scheduleSync(CYCLE_MS);
  }
}

async function stopPairing(deleteData = false): Promise<SettingsStopResult | undefined> {
  if (stopping) return;
  const stoppedDevice = doc.deviceId ?? undefined;
  const deletionRefused = deleteData && (pairingPending() || doc.joining === true || !!pairingAdmission || !!pairingRecovery);
  const notice = deleteNotice(deleteData && !deletionRefused);
  stopping = true;
  const admission = pairingAdmission;
  const installed = doc.installation ?? admission?.installation ?? undefined;
  const host = pairingNative ?? admission?.host;
  const request = admission?.request;
  const expected = ++generation;
  pairingAdmitted = false;
  clearTimeout(timer);
  const stopGeneration = Math.max(doc.stopGeneration ?? 0, installed?.stopGeneration ?? request?.stopGeneration ?? 0) + 1;
  const transaction = installed?.transaction ?? doc.joinTransaction;
  const { removing: _droppedRemovals, ...kept } = doc;
  const next: SyncDoc = { ...kept, stoppedDevice, syncDeleteNotices: notice ? [...(kept.syncDeleteNotices ?? []), notice] : kept.syncDeleteNotices, v: 2, enabled: false, joining: false, stopGeneration, ...(installed ? { installation: installed, joinTransaction: installed.transaction, folder: installed.folder, deviceId: installed.deviceId } : {}), bootstrap: { phase: "stopped", transaction: transaction ?? null, generation: installed?.generation ?? request?.generation ?? doc.bootstrap?.generation ?? 0 } };
  try {
    let committed = false;
    try {
      await writePairingDoc(next, expected);
      committed = true;
    }
    catch (error) {
      adoptStopReadback();
      if (doc.enabled || doc.stopGeneration !== stopGeneration) throw error;
    }
    locked = false;
    loaded = true;
    publishUi({ status: "off", error: null });
    if (stoppedDevice) await finishLocalStop(SyncNative, stoppedDevice);
    if (host) {
      try { await deadline(host.stopInstallation(null, stopGeneration)); } catch {}
    }
    try { await SyncNative?.clearStoppedNativeCheckpoint?.(savedJson); } catch {}
    if (deletionRefused) return "deletionRefusedDuringPairing";
    return committed || !notice ? "stopped" : "remoteDeletionFailed";
  } catch (error) {
    publishStalled(error);
  } finally {
    stopping = false;
  }
}

export async function completePairingOnboarding(transaction: string): Promise<boolean> {
  if (nativeReplicaSelected()) {
    await nativeClaim;
    if (nativeQuitPaused() || syncHeld()) return false;
    nativeSyncPauses++;
    try {
      await SyncNative?.pauseNativeSync?.(false);
      if (nativeQuitPaused()) return false;
      const complete = await SyncNative?.completeNativePairing?.(transaction) ?? false;
      if (complete) await refreshNativePresentation();
      return complete;
    } finally { releaseNativePause(); }
  }
  if (newerFormat || pairingCompleting || !pairingReadyAcknowledged || !doc.enabled || doc.joinTransaction !== transaction || doc.installation?.route !== "onboarding" || (doc.bootstrap?.phase !== "ready" && doc.bootstrap?.phase !== "onboarding-completed") || !pairingReplica) return false;
  if (doc.bootstrap.phase === "onboarding-completed") return true;
  pairingCompleting = true;
  const expected = generation;
  const native = nativeOwner === "native" ? SyncNative : null;
  if (native) nativeSyncPauses++;
  try {
    await cycleFinished;
    if (native) {
      await native.pauseNativeSync?.(false);
      await drainSyncWrites();
      if (nativeQuitPaused()) return false;
    }
    if (expected !== generation || !doc.enabled || doc.joinTransaction !== transaction || !pairingReplica) return false;
    await checkpointPairing("onboarding-completed", copyJson(pairingReplica), expected);
    return true;
  } finally {
    pairingCompleting = false;
    if (native) releaseNativePause();
    if (expected === generation && doc.enabled) scheduleSync(again ? 0 : CYCLE_MS);
  }
}

function begin(folder: string, deviceId: string, joining: boolean) {
  generation++;
  resetRuntime();
  doc = { ...emptyDoc(), types: doc.types, enabled: true, folder, deviceId, setupAt: Date.now(), joining,
    customSyncFolder: doc.folder === folder && doc.customSyncFolder === true,
    stopGeneration: doc.stopGeneration, stopCleanupFolder: doc.stopCleanupFolder, syncDeleteNotices: doc.syncDeleteNotices };
  locked = false;
  loaded = true;
  clearJournal();
  save();
  publishUi({ status: "starting", error: null });
  scheduleSync(0);
}

export async function turnOnSync(folder: string, inspectionID?: string): Promise<{ ok: true } | { error: string }> {
  if (stopping) return { error: "Finish stopping sync before starting again." };
  if (nativeReplicaSelected()) {
    await nativeClaim;
    if (nativeQuitPaused() || syncHeld() || stoppingWithNative) return { error: syncHeld() ?? SESSION_UNREADABLE };
    const result = await SyncNative?.createNativeInstallation?.(folder, inspectionID ?? null) ?? { error: SESSION_UNREADABLE };
    if ("ok" in result) await refreshNativePresentation();
    return result;
  }
  const native = SyncNative;
  if (!native) return { error: "Sync isn’t available in this build." };
  if (!metadataLoaded) load();
  if (newerFormat) return { error: NEWER_FORMAT };
  if (doc.v === 2 && doc.bootstrap?.phase !== "stopped") return { error: PAIRING_RECOVERY };
  const held = syncHeld();
  if (held) return { error: held };
  if (doc.enabled || turningOn || pairingRecovery) return { error: "Sync is already on." };
  native.invalidatePairing?.("rekey");
  turningOn = true;
  try {
    return await turnOn(native, folder, inspectionID);
  } finally {
    turningOn = false;
  }
}

async function turnOn(native: NonNullable<typeof SyncNative>, folder: string, inspectionID?: string): Promise<{ ok: true } | { error: string }> {
  if (typeof native.createSync !== "function") return { error: "Sync creation isn’t available in this build. Rebuild the app." };
  const captured = generation;
  let deviceId: string | null = null;
  try {
    deviceId = await native.createSync(folder, inspectionID ?? null);
    if (!deviceId) return { error: "Couldn’t save the sync key in your Keychain." };
    if (captured !== generation || doc.enabled || newerFormat || syncHeld()) {
      await native.forget(deviceId);
      return { error: "Sync changed while the folder was checked. Try again." };
    }
  } catch {
    if (deviceId) await native.forget(deviceId);
    return { error: "The sync folder changed or couldn't be checked. Check it again before starting a separate sync." };
  }
  begin(folder, deviceId, false);
  return { ok: true };
}

export async function enterRecoveryPhrase(folder: string, text: string): Promise<PhraseResult | { error: "unavailable" }> {
  if (stopping) return { error: "unavailable" };
  if (nativeReplicaSelected()) {
    await nativeClaim;
    if (nativeQuitPaused() || syncHeld() || stoppingWithNative) return { error: "unavailable" };
    const result = await SyncNative?.recoverNativeInstallation?.(folder, text) ?? { error: "unavailable" };
    if ("ok" in result) await refreshNativePresentation();
    return result;
  }
  const native = SyncNative;
  if (!native) return { error: "unavailable" };
  if (!metadataLoaded) load();
  if (newerFormat || pairingRecovery || (doc.v === 2 && doc.bootstrap?.phase !== "stopped" && pairingPending())) return { error: "unavailable" };
  if (doc.enabled && doc.deviceId && locked) {
    if (phraseEntry) return phraseEntry;
    native.invalidatePairing?.("rekey");
    phraseEntry = unlockWithPhrase(native, folder, text);
    try {
      return await phraseEntry;
    } finally {
      phraseEntry = null;
    }
  }
  if (newerFormat || syncHeld() || doc.enabled || turningOn) return { error: "unavailable" };
  native.invalidatePairing?.("rekey");
  turningOn = true;
  try {
    const deviceId = native.newDeviceId();
    const result = await native.enterPhrase(deviceId, text, folder);
    if ("ok" in result) begin(folder, deviceId, true);
    return result;
  } finally {
    turningOn = false;
  }
}

async function unlockWithPhrase(native: NonNullable<typeof SyncNative>, folder: string, text: string): Promise<PhraseResult> {
  const unlocking = generation;
  const result = await native.enterPhrase(doc.deviceId!, text, doc.folder ?? folder);
  if (!("ok" in result)) return result;
  if (unlocking !== generation) return { error: "interrupted" };
  try {
    if (!nativeReplicaSelected() && (!(await loadState(unlocking)) || unlocking !== generation)) return { error: "interrupted" };
    loaded = true;
    keepNotes();
    if (rebuildingAny()) save();
  } catch (error) {
    if (unlocking === generation) showLocked(error);
    return { error: "keychain" };
  }
  locked = false;
  loaded = true;
  publishUi({ status: "starting", error: null });
  scheduleSync(0);
  return result;
}

const LOCKED_MESSAGE = "Enter your recovery phrase to keep syncing on this Mac.";

function showLocked(error?: unknown) {
  locked = true;
  loaded = false;
  if (error) console.warn("[sync] couldn't open the saved sync state", error);
  publishUi({ status: "locked", error: LOCKED_MESSAGE });
}

type SettingsStopResult = "stopped" | "remoteDeletionFailed" | "deletionRefusedDuringPairing" | "refused";

export async function stopSyncForSettings(deleteData: boolean, expected: number, device: string): Promise<SettingsStopResult> {
  const interrupted = () => generation !== expected || doc.deviceId !== device;
  if (nativeReplicaSelected() || interrupted() || !doc.enabled) return "refused";
  const nativeStop = nativeCheckpointOnly;
  const previousNotice = doc.syncDeleteNotices?.at(-1)?.id;
  const result = await stopSyncInstallation(deleteData, interrupted);
  if (doc.enabled || !result) return "refused";
  if (result === "stopped" && !nativeStop) void attemptNewDeletion(previousNotice);
  return result === "deletionRefusedDuringPairing" ? result : "stopped";
}

export async function stopSync({ deleteData = false } = {}) {
  if (!nativeReplicaSelected()) {
    if (!metadataLoaded && !persistenceRefused()) load();
    const nativeStop = nativeCheckpointOnly;
    const previousNotice = doc.syncDeleteNotices?.at(-1)?.id;
    const result = await stopSyncInstallation(deleteData);
    if (result === "stopped" && !nativeStop) void attemptNewDeletion(previousNotice);
    return result;
  }
  const held = syncHeld();
  if (held) return publishUi({ status: "unavailable", error: held });
  if (stoppingWithNative) return await stoppingWithNative;
  if (nativeQuitPaused()) {
    publishStalled("Sync is paused while Solara is quitting. Try again if you cancel quit.");
    return;
  }
  stoppingWithNative = stopNativeSyncInstallation(deleteData);
  try { return await stoppingWithNative; }
  finally { stoppingWithNative = null; }
}

async function stopNativeSyncInstallation(deleteData: boolean) {
  const epoch = quitGeneration();
  const interrupted = () => epoch !== quitGeneration();
  await nativeClaim;
  if (interrupted()) return;
  let stopped: SettingsStopResult | undefined;
  try { stopped = await SyncNative?.stopNativeInstallation?.(deleteData, syncRedesign.on); }
  catch {}
  if (interrupted()) return;
  await refreshNativePresentation();
  if (!stopped || stopped === "refused") publishStalled("Solara couldn't finish stopping sync.");
  if (stopped === "deletionRefusedDuringPairing") return stopped;
}

async function stopSyncInstallation(deleteData: boolean, interrupted?: () => boolean): Promise<SettingsStopResult | undefined> {
  if (persistenceRefused()) {
    publishUi({ status: "unavailable", error: SESSION_UNREADABLE });
    return;
  }
  SyncNative?.invalidatePairing?.("stop");
  if (!metadataLoaded) load();
  if (nativeCheckpointOnly && !interrupted?.()) {
    if (stopping) return;
    stopping = true;
    try {
      const previousGeneration = generation;
      let stopped: SettingsStopResult | undefined;
      try { stopped = await SyncNative?.stopNativeInstallation?.(deleteData, syncRedesign.on); }
      catch {}
      adoptStopReadback();
      if (!stopped || stopped === "refused") {
        publishStalled("Solara couldn't finish stopping sync.");
        return;
      }
      if (generation === previousGeneration) generation++;
      publishUi({ status: "off", error: null });
      return stopped === "deletionRefusedDuringPairing" ? stopped : "stopped";
    } finally {
      stopping = false;
    }
  }
  if (newerFormat || interrupted?.()) return;
  if (doc.v === 2 || pairingAdmission || pairingRecovery) {
    return await stopPairing(deleteData);
  }
  const native = SyncNative;
  if (!native || stopping) return;
  stopping = true;
  try {
    if (doc.enabled && !interrupted?.()) {
      const stopGeneration = (doc.stopGeneration ?? 0) + 1;
      const stopped = await turnOff(native, deleteData, interrupted);
      if (stopped && pairingNative) {
        try { await deadline(pairingNative.stopInstallation(null, stopGeneration)); } catch {}
      }
      return stopped;
    }
    if (!doc.enabled && pairingNative) {
      try { await deadline(pairingNative.stopInstallation(null, (doc.stopGeneration ?? 0) + 1)); } catch {}
    }
  } finally {
    stopping = false;
  }
}

function deleteNotice(deleteData: boolean): SyncDeleteNotice | undefined {
  if (!deleteData || !doc.folder || !doc.deviceId) return;
  try {
    const target = SyncNative?.recordedSyncDeleteTarget?.(doc.deviceId, doc.folder);
    const id = SyncNative?.newDeviceId();
    if (id) return { ...target, folder: doc.folder, id };
  } catch {}
  return { folder: doc.folder, id: `stop-${doc.deviceId}-${Date.now()}-${generation}` };
}

async function attemptNewDeletion(previous: string | undefined) {
  const notice = doc.syncDeleteNotices?.at(-1);
  if (!notice || notice.id === previous) return;
  try { await SyncNative?.attemptSyncDeletion?.(notice.id); } catch {}
}

async function finishLocalStop(native: typeof SyncNative, device: string) {
  try { await native?.forget(device); } catch {}
}

async function turnOff(native: NonNullable<typeof SyncNative>, deleteData: boolean, interrupted?: () => boolean) {
  clearTimeout(timer);
  if (interrupted?.()) return;
  const prior = doc;
  const folder = prior.folder;
  const device = prior.deviceId;
  const notice = deleteNotice(deleteData);
  clearTimeout(timer);
  const next: SyncDoc = { ...emptyDoc(), folder, customSyncFolder: doc.customSyncFolder, types: doc.types, stopGeneration: (doc.stopGeneration ?? 0) + 1,
    stopCleanupFolder: doc.stopCleanupFolder, syncDeleteNotices: notice ? [...(doc.syncDeleteNotices ?? []), notice] : doc.syncDeleteNotices, stoppedDevice: device ?? undefined };
  const { scopes: _scopes, ...meta } = next;
  const text = diskSyncMetadata({ ...meta, seqs: {} });
  let acknowledged = false;
  try {
    const committed = readDocument(DOC);
    const active = committed ? logicalSyncDocument(JSON.parse(committed)) : null;
    if (committed && active?.enabled && active.deviceId === device && active.v === doc.v) {
      acknowledged = await native.writeStoppedSyncMetadata?.(committed, text) === true;
    }
  } catch {}
  adoptStopReadback();
  if (savedJson !== text) {
    publishStalled("Solara couldn't save the stopped sync installation.");
    return;
  }
  clearJournal();
  clearState();
  publishUi({ status: "off", error: null });
  if (device) {
    if (deleteData || locked || !folder) await finishLocalStop(native, device);
    else void retireStoppedDevice(native, prior, folder, device, text);
  }
  return acknowledged || !notice ? "stopped" as const : "remoteDeletionFailed" as const;
}

async function retireStoppedDevice(native: NonNullable<typeof SyncNative>, prior: SyncDoc, folder: string, device: string, stopped: string) {
  try {
    const route = native.resolveCycleFolder
      ? await native.resolveCycleFolder(prior.icloudMovedFolder ?? folder)
      : { status: await native.chainStatus(folder), folder };
    if (route.status !== "ok" || readDocument(DOC) !== stopped) return;
    const publisher = native.newDeviceId();
    const clock = new Clock(publisher, prior.clock);
    const at = Date.now();
    const records: [string, string][] = [[APP_SCOPE, `dev:${device}`], ...Object.values(prior.profiles).map((link): [string, string] => [`p:${link.syncId}`, `tabs:${device}`])];
    for (const [scope, key] of records) {
      if (readDocument(DOC) !== stopped) return;
      const log: LogFile = { v: 1, kind: "log", device: publisher, seq: 1, at, ops: [{ k: key, h: clock.tick(), v: null }] };
      await native.write(route.folder, scope, JSON.stringify(log));
    }
  } catch {
  } finally {
    await finishLocalStop(native, device);
  }
}

function adoptStopReadback() {
  const previous = doc;
  load();
  if (previous.enabled === doc.enabled && previous.deviceId === doc.deviceId && previous.setupAt === doc.setupAt
    && previous.joinTransaction === doc.joinTransaction && previous.folder === doc.folder) {
    doc.scopes = previous.scopes;
    return;
  }
  generation++;
  stateEra++;
  resetRuntime();
  locked = false;
  loaded = !doc.enabled;
  publishUi({ status: doc.enabled ? "starting" : "off", error: null });
}

export function setTypeSynced(type: DataType, enabled: boolean) {
  if (nativeReplicaSelected() && SyncNative?.setNativeTypeSynced) {
    return SyncNative.setNativeTypeSynced(type, enabled);
  }
  if (persistenceRefused()) return;
  if (!metadataLoaded) load();
  if (newerFormat) return;
  if (!nativeReplicaSelected() && (doc.v === 2 || pairingAdmission)) typePreferences[type] = enabled;
  doc.types = { ...doc.types, [type]: enabled };
  const saved = save({ field: "typeEnabled", type, value: enabled });
  publishUi();
  scheduleSync(0);
  return saved;
}

function applyProfilePreference(link: ProfileLink, enabled: boolean) {
  link.enabled = enabled;
  if (enabled) delete link.retire;
  else link.retire = true;
}

export function setProfileSynced(profileId: string, enabled: boolean) {
  if (nativeReplicaSelected() && SyncNative?.setNativeProfileSynced) {
    return SyncNative.setNativeProfileSynced(profileId, enabled);
  }
  if (persistenceRefused()) return;
  if (!metadataLoaded) load();
  if (newerFormat) return;
  const link = doc.profiles[profileId];
  if (!link) return;
  if (!nativeReplicaSelected() && (doc.v === 2 || pairingAdmission)) profilePreferences.set(profileId, { syncId: link.syncId, enabled });
  doc.profiles[profileId] = { ...link };
  applyProfilePreference(doc.profiles[profileId]!, enabled);
  const saved = save({ field: "profileEnabled", profileId, syncId: link.syncId, value: enabled });
  publishUi();
  scheduleSync(0);
  void pushBookmarkSyncLinks();
  return saved;
}

const remoteProfileRecord = (syncId: string) => (doc.scopes[APP_SCOPE]?.records[`prof:${syncId}`]?.v ?? undefined) as ProfileRecord | undefined;

const sharedDataOwner = (syncId: string): string | null => {
  const owner = (doc.scopes[APP_SCOPE]?.records[`share:${syncId}`]?.v as ShareRecord | null | undefined)?.o;
  return owner && owner !== syncId ? owner : null;
};

const linkedProfileId = (syncId: string): string | null => {
  const profiles = readWorkspace("profiles").profiles;
  return Object.entries(doc.profiles).find(([id, link]) => link.syncId === syncId && !link.retire && profiles[id])?.[0] ?? null;
};

function sharedDataChain(syncId: string): { adds: string[]; sharesWith: string | null; waitingFor?: string } {
  const adds = [syncId];
  for (let at = syncId; ; ) {
    const owner = sharedDataOwner(at);
    if (!owner) return { adds, sharesWith: null };
    const here = linkedProfileId(owner);
    if (here) return { adds, sharesWith: here };
    if (!remoteProfileRecord(owner)) return { adds, sharesWith: null, waitingFor: owner };
    if (adds.includes(owner)) {
      const lowest = adds.slice(adds.indexOf(owner)).sort()[0]!;
      return { adds: adds.slice(0, adds.indexOf(lowest) + 1), sharesWith: null };
    }
    adds.push(owner);
    at = owner;
  }
}

export const appScopeRecords = () => doc.scopes[APP_SCOPE]?.records ?? {};

export function addRemoteProfile(syncId: string): string | null {
  if (persistenceRefused()) return null;
  if (nativeReplicaSelected()) {
    void SyncNative?.addNativeRemoteProfile?.(syncId).catch(() => publishStalled("Solara couldn't add the synced profile."));
    return null;
  }
  if (!metadataLoaded) load();
  if (newerFormat || pairingPending() || pairingCompleting) return null;
  if (!remoteProfileRecord(syncId) || linkedProfileId(syncId)) return null;
  const { adds, sharesWith, waitingFor } = sharedDataChain(syncId);
  if (waitingFor) return null;
  if (doc.removing) {
    const added = new Set(adds);
    const kept = doc.removing.filter((r) => !r.ids.some((id) => added.has(id)));
    if (kept.length) doc.removing = kept;
    else delete doc.removing;
  }
  let shareWith = sharesWith;
  for (const add of adds.reverse()) shareWith = addLinkedProfile(add, remoteProfileRecord(add)!, shareWith);
  save();
  publishUi();
  scheduleSync(0);
  return shareWith;
}

function addLinkedProfile(syncId: string, record: ProfileRecord, shareWith: string | null): string {
  const id = runWorkspaceCommand("createProfile", { name: record.n, color: record.c, icon: record.i, shareWith });
  const app = doc.scopes[APP_SCOPE];
  doc.profiles[id] = { syncId, enabled: true };
  if (app) pairTheme(app, id, doc.profiles[id]!);
  else {
    const theme = legacyThemeOf(record);
    if (theme) applySyncedProfilePatch(id, theme);
    doc.profiles[id]!.themeAdopting = true;
  }
  doc.scopes[`p:${syncId}`] = freshScope(`p:${syncId}`, { awaitRemote: true });
  return id;
}

let appReadsStarted = 0;
let appReadDoneFrom = 0;
let appReadsAtCycleStart: number | null = null;
let removalReadsFrom = new WeakMap<ProfileRemoval, number>();

function loadRemovals() {
  const valid = (r: unknown): r is ProfileRemoval =>
    isObject(r) && typeof r.root === "string" && Array.isArray(r.ids) && r.ids.includes(r.root) && r.ids.every((id) => typeof id === "string") &&
    isObject(r.h) && r.ids.every((id) => typeof (r.h as Record<string, unknown>)[id] === "string");
  const removing = Array.isArray(doc.removing) ? doc.removing.filter(valid) : [];
  if (removing.length) doc.removing = removing;
  else delete doc.removing;
  removalReadsFrom = new WeakMap();
}

const liveProfileRecord = (syncId: string) => {
  const record = doc.scopes[APP_SCOPE]?.records[`prof:${syncId}`];
  return record && record.v !== null ? record : undefined;
};

function profilesRemovedWith(syncId: string): string[] {
  const records = doc.scopes[APP_SCOPE]?.records ?? {};
  const dependents = new Map<string, string[]>();
  for (const [key, record] of Object.entries(records)) {
    if (!key.startsWith("share:") || !isObject(record.v)) continue;
    const id = key.slice(6);
    const owner = (record.v as ShareRecord).o;
    if (typeof owner !== "string" || owner === id || !liveProfileRecord(id)) continue;
    dependents.set(owner, [...(dependents.get(owner) ?? []), id]);
  }
  const set = new Set([syncId]);
  for (const id of set) for (const dependent of dependents.get(id) ?? []) set.add(dependent);
  return [syncId, ...[...set].filter((id) => id !== syncId).sort()];
}

function removalOf(syncId: string): ProfileRemoval | null {
  if (!liveProfileRecord(syncId)) return null;
  const ids = profilesRemovedWith(syncId);
  const linked = new Set(Object.values(doc.profiles).map((l) => l.syncId));
  const h: Record<string, string> = {};
  for (const id of ids) {
    const record = liveProfileRecord(id);
    if (!record || linked.has(id) || (record.v as ProfileRecord).d) return null;
    h[id] = record.h;
  }
  return { root: syncId, ids, h };
}

const removalToken = (removal: ProfileRemoval) => [removal.root, ...[...removal.ids].sort().map((id) => `${id}@${removal.h[id]}`)].join(",");

function removalOffer(syncId: string): Pick<RemoteProfile, "removal"> {
  const removal = removalOf(syncId);
  if (!removal) return {};
  const names = removal.ids.map((id) => (liveProfileRecord(id)!.v as ProfileRecord).n);
  return { removal: { ids: removal.ids, names, token: removalToken(removal) } };
}

const removalsHeld = () => !doc.enabled || doc.joining || newerFormat || !!syncHeld() || pairingPending() || pairingCompleting;

export function removeRemoteProfileForSettings(syncId: string, token: string, expected: number, device: string): boolean {
  return generation === expected && doc.deviceId === device && removeRemoteProfile(syncId, token);
}

export function removeRemoteProfile(syncId: string, token?: string): boolean {
  if (!metadataLoaded) load();
  if (removalsHeld()) return false;
  if (nativeReplicaSelected()) {
    if (!SyncNative?.removeNativeRemoteProfile?.(syncId, token ?? null)) return false;
    const text = readDocument(DOC);
    doc.removing = text ? (JSON.parse(text) as SyncDoc).removing : doc.removing;
    savedJson = text ?? "";
    publishUi();
    scheduleSync(0);
    return true;
  }
  const removal = removalOf(syncId);
  if (!removal || (token !== undefined && removalToken(removal) !== token) || doc.removing?.some((r) => r.ids.some((id) => removal.ids.includes(id)))) {
    publishUi();
    return false;
  }
  doc.removing = [...(doc.removing ?? []), removal];
  removalReadsFrom.set(removal, appReadsStarted);
  save();
  publishUi();
  scheduleSync(0);
  return true;
}

function dueProfileRemovals(): Pick<Extraction, "remove"> | null {
  const app = doc.scopes[APP_SCOPE];
  if (!doc.removing?.length || !app || removalsHeld()) return null;
  const removedHere = (request: ProfileRemoval) =>
    request.ids.every((id) => {
      const record = app.records[`prof:${id}`];
      return !!record && record.v === null && record.o?.[0] === doc.deviceId;
    });
  const sentAll = !app.outbox.length && !app.journal?.length;
  const standing = doc.removing.filter((request) => {
    if (removedHere(request)) return !sentAll;
    const now = removalOf(request.root);
    return !!now && removalToken(now) === removalToken(request);
  });
  if (standing.length !== doc.removing.length) {
    if (standing.length) doc.removing = standing;
    else delete doc.removing;
  }
  if (appReadsAtCycleStart === null || appReadDoneFrom <= appReadsAtCycleStart || stillDownloading(app)) return null;
  const due = standing.filter((request) => {
    if (removedHere(request)) return false;
    const readsFrom = removalReadsFrom.get(request) ?? (removalReadsFrom.set(request, appReadsAtCycleStart!), appReadsAtCycleStart!);
    return appReadDoneFrom > readsFrom;
  });
  if (!due.length) return null;
  return { remove: new Set(due.flatMap((r) => r.ids.map((id) => `prof:${id}`))) };
}

function withProfileRemovals(adapter: Adapter): Adapter {
  return {
    ...adapter,
    extract: async (...args) => {
      const extraction = await adapter.extract(...args);
      const due = extraction && dueProfileRemovals();
      return due ? { ...extraction, ...due } : extraction;
    },
  };
}

let watchingBrowser = false;
function watchBrowserChanges() {
  if (watchingBrowser || nativeReplicaSelected()) return;
  watchingBrowser = true;
  const bookmarksChanged = () => {
    if (!doc.enabled) return;
    if (!pairingPending() && !running) void noteWhatThisMacHas("bm:");
    if (!running) scheduleSync();
  };
  onBookmarkProjectionChanged(bookmarksChanged);
  onBookmarkWriterState(bookmarksChanged);
  onSyncHistoryReady(() => {
    if (doc.enabled && !pairingPending()) void noteWhatThisMacHas("h:");
  });
  watchWorkspaceProjection(({ settings, profiles, groups }) => {
    if (doc.enabled && !running && (settings || profiles || groups)) scheduleSync();
  });
}

export function startSync(host?: PairingNative) {
  if (!SyncNative || started) return;
  started = true;
  SyncNative.addListener?.("nativeSyncThemeAcknowledged", ({ profile, syncId, deviceId }) => {
    if (doc.deviceId !== deviceId) return;
    const link = doc.profiles[profile];
    if (link?.syncId !== syncId) return;
    delete link.themeAdopting;
    if (doc.enabled) scheduleSync(AFTER_EDIT_MS);
  });
  const held = syncHeld();
  if (held) return publishUi({ status: "unavailable", error: held });
  if (nativeReplicaSelected()) {
    nativeOwner = "claiming";
    nativeClaim = Promise.resolve(startAdmittedSync(host)).then(() => undefined, nativeHandoverRefused);
    return;
  }
  startPreparedSync(host);
}

function startPreparedSync(host?: PairingNative) {
  const native = SyncNative;
  if (!native) return;
  const checkpoint = native.nativeCheckpointPending?.();
  const legacy = !nativeReplicaSelected();
  const lifecycle = legacy && native.nativeLifecyclePending?.();
  const recoverLifecycle = async () => {
    try { await native.recoverNativeLifecycleForLegacy?.(); } catch {}
  };
  if (!checkpoint && !lifecycle) {
    const started = startAdmittedSync(host);
    if (legacy && !doc.enabled && doc.stoppedDevice) void recoverLifecycle();
    return started;
  }

  return (async () => {
    if (lifecycle) await recoverLifecycle();
    if (checkpoint) {
      const before = readDocument(DOC);
      const stopped = before && logicalSyncDocument(JSON.parse(before)).enabled === false;
      if (!stopped) {
        recoveringNativeState = true;
        newerFormat = true;
        if (!await native.recoverNativeCheckpoint?.()) return refuseSyncRecovery();
        recoveringNativeState = false;
        newerFormat = false;
      }
    }
    return startAdmittedSync(host);
  })().catch(() => refuseSyncRecovery());
}

function refuseSyncRecovery(error = "Solara couldn't recover the saved sync checkpoint.") {
  recoveringNativeState = false;
  newerFormat = true;
  metadataLoaded = true;
  publishUi({ status: "unavailable", error });
}

async function refreshNativePresentation() {
  if (nativeOwner !== "native" || nativeQuitPaused() || syncHeld()) return;
  const current = SyncNative?.nativeSyncPresentation?.();
  applyNativePresentation(current?.status ?? (doc.enabled ? "starting" : "off"), current?.error ?? null);
}

function startAdmittedSync(host?: PairingNative) {
  if (!SyncNative) return;
  if (__DEV__ && SyncNative.nativeSyncTestSealed?.()) syncRedesign.on = true;
  if (nativeReplicaSelected() && SyncNative.nativeSyncMetadataAdmitted?.() === false) return refuseSyncRecovery();
  load();
  if (newerFormat) return nativeCheckpointOnly
    ? publishUi({ status: "stalled", error: NATIVE_CHECKPOINT })
    : publishUi({ status: "unavailable", error: NEWER_FORMAT });
  if (__DEV__) {
    (globalThis as { acSync?: object }).acSync = {
      useSync, syncNow, turnOnSync, enterRecoveryPhrase, stopSync, moveSyncFolder, setTypeSynced, setProfileSynced, addRemoteProfile, removeRemoteProfile, setSyncFolder, folderInfo,
      resolveHeldPasswords, completePairingOnboarding,
      doc: () => doc,
      native: SyncNative,
      nativeReplicaSelected,
      sealing: sealingPasswords,
      ownership: () => ({ owner: nativeOwner, legacyCycles, timerArmed: timer !== undefined }),
      replicaEntries: () => ({ ...jsReplica }),
    };
  }
  const claim = followNativeSync(SyncNative);
  watchBrowserChanges();
  watchProfileLoads();
  if (nativeReplicaSelected()) {
    if (sealingPasswords()) SyncNative.useSealedPasswords!();
    SyncNative.addListener?.("pairingInstallationReady", () => { void refreshNativePresentation().catch(publishStalled); });
    return claim?.then(refreshNativePresentation);
  }
  pairingNative = host ?? pairingNative;
  if (doc.v === 2 || host) {
    const recovery = recoverPairing(host ?? null);
    const recovering = generation;
    pairingRecovery = recovery.catch((error) => { if (recovering === generation) publishUi({ status: "unavailable", error: errorText(error) }); }).finally(() => {
      pairingRecovery = null;
      if (doc.v === 2 && doc.enabled) scheduleSync(500);
    });
    if (doc.v === 2) return claim;
  }
  if (sealingPasswords()) SyncNative.useSealedPasswords!();
  if (!nativeReplicaSelected()) editJournal();
  publishUi({ status: doc.enabled ? "starting" : "off" });
  void watchExtensions();
  if (doc.enabled && doc.deviceId) {
    loaded = false;
    void noteWhatThisMacHas();
    const unlocking = ++generation;
    loading = SyncNative.unlock(doc.deviceId)
      .then(async (ok) => {
        if (unlocking !== generation) return;
        if (!ok) return showLocked();
        if (!nativeReplicaSelected() && (!(await loadState(unlocking)) || unlocking !== generation)) return;
        loaded = true;
        keepNotes();
        if (rebuildingAny()) save();
        settleAppliedThemes(doc.scopes[APP_SCOPE]);
        publishUi();
        scheduleSync(500);
      })
      .catch((error) => {
        if (unlocking === generation) showLocked(error);
      })
      .finally(() => {
        if (unlocking === generation) loading = null;
      });
  }

  return claim;
}
