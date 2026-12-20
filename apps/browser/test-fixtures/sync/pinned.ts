import { readWorkspace } from "../store/workspaceReads";
import { assignPositions, type Adapter, type ApplyRecords, type Extraction } from "@solara/sync";
import { ancestorIds, depthOf } from "../store/groups";
import { groupChoiceKey, orderChoiceKey, placeChoiceKey } from "../store/organize";
import { parkedAnchors, parkedAreaKeys, pinnedAnchors, pinnedAreaKeys } from "../store/pinnedArea";
import { pinnedGroupMembers } from "../store/pinHomes";
import { pinKeyOf } from "../store/pinMirror";
import { tileFolderOf } from "../store/tileFolders";
import type { Tab, TabGroup, TileFolder } from "../store/types";
import { inTodaysNames } from "./adapters";
import { NativeStoreBusy, nativeWrite } from "../store/nativeStore";
import { asSyncOrigin } from "../store/syncOrigin";



type SyncPinsKind = "pins" | "rows" | "order" | "looks" | "homes" | "tileFolders";

function frozenPinInputs(visible: Map<string, unknown>, changed: Set<string>, base: (key: string) => unknown, records: ApplyRecords) {
  const ids = new Set<string>();
  const prefixes = ["pin:t:", "pin:g:", "pinn:g:", "pinn:t:", "pinrow:", "pord:g:", "pgc:", "pgh:", "tilefold:"];
  for (const key of [...visible.keys(), ...changed]) {
    const prefix = prefixes.find((prefix) => key.startsWith(prefix));
    if (prefix) ids.add(key.slice(prefix.length));
  }
  for (const value of visible.values()) {
    if (!value || typeof value !== "object") continue;
    for (const key of ["g", "p"]) {
      const id = (value as Record<string, unknown>)[key];
      if (id) ids.add(String(id));
    }
  }
  const state = readWorkspace("tabs", "groups", "parkedPins");
  for (const table of [state.tabs, state.groups]) {
    for (const entity of Object.values(table)) {
      ids.add(entity.id);
      if (entity.pinKey) ids.add(entity.pinKey);
    }
  }
  for (const park of Object.values(state.parkedPins)) {
    for (const entity of [...park.tabs, ...park.groups]) ids.add(entity.id);
  }
  const values: Record<string, unknown> = {};
  for (const id of ids) {
    for (const prefix of prefixes) {
      const key = `${prefix}${id}`;
      const value = base(key);
      if (value !== undefined) values[key] = value;
    }
    const folder = syncedFolderId(values[`${TILE_FOLDER}${id}`]);
    if (folder) {
      const nameKey = `${FOLDER_NAME}${folder}`;
      const name = base(nameKey);
      if (name !== undefined) values[nameKey] = name;
    }
  }
  return JSON.parse(JSON.stringify({
    visible: [...visible], changed: [...changed], base: values,
    known: [...ids].map((id) => `pin:g:${id}`).filter((key) => records.known(key)), now: records.now, horizon: records.horizon,
  }));
}

function applyNativePins(profileId: string, kind: SyncPinsKind, visible: Map<string, unknown>, changed: Set<string>, base: (key: string) => unknown, records: ApplyRecords): boolean | Set<string> {
  const inputs = frozenPinInputs(visible, changed, base, records);
  try {
    const response = asSyncOrigin(() => nativeWrite({ name: "syncPinsApply", args: [profileId, { kind, ...inputs }] }));
    if (!response || response.busy || response.error || response.result === false) return false;
    if (Array.isArray(response.result) && response.result.every((key) => typeof key === "string")) return new Set(response.result);
    return response.result === true;
  } catch (error) {
    if (error instanceof NativeStoreBusy) return false;
    throw error;
  }
}

export function pinnedAreaAdapters(profileId: string): Adapter[] {
  return [
    tileFoldersAdapter(profileId),
    pinnedRowsAdapter(profileId),
    pinnedOrderAdapter(profileId),
    groupLooksAdapter(profileId),
    inTodaysNames(pinnedHomesAdapter(profileId)),
    inTodaysNames(pinnedAdapter(profileId)),
  ];
}

type PinValue = { g: string | null; u: string; t: string | null; i: string | null; ti: string; pos: string };
type PinGroupValue = { n: string; i: string | null; c: TabGroup["color"]; pos: string };
type NestGroupValue = { n: string; i: string | null; c: TabGroup["color"]; p: string };
type NestTabValue = { g: string };
const PIN_NEST = "pinn:";
const GROUP_LOOK = "pgc:";
const NO_BOX = "none";

const legacyColor = (color: TabGroup["color"]): TabGroup["color"] => (color === "none" ? null : color);

const store = () => readWorkspace("windows", "windowOrder", "tabs", "groups", "parkedPins", "pinChoices", "pinSync", "ui");

type Window = ReturnType<typeof store>["windows"][string];


const openWindows = (s: ReturnType<typeof store>) => s.windowOrder.map((id) => s.windows[id]).filter((w): w is Window => !!w && !w.incognito && w.kind !== "small");

function homeWindow(s: ReturnType<typeof store>, profileId: string): Window | undefined {
  const order = [...s.ui.focusOrder, ...s.windowOrder].map((id) => s.windows[id]).filter((w): w is Window => !!w && !w.incognito && w.kind !== "small");
  const shows = (w: Window) => w.tabIds.some((id) => s.tabs[id]?.profileId === profileId);
  return order.find((w) => w.profileId === profileId && shows(w)) ?? order.find(shows) ?? order.find((w) => w.profileId === profileId) ?? order[0];
}

export function pinnedAdapter(profileId: string): Adapter {
  return {
    prefix: "pin",
    extract: (base, queued, now) => {
      const s = store();
      type Pin = Pick<Tab, "id" | "url" | "title" | "customTitle" | "customIcon"> & Partial<Pick<Tab, "pinnedUrl" | "pinnedAsRow">>;
      type Node = { pin: Pin } | { group: string };
      const area: Node[] = [];
      const inside = new Map<string, Node[]>();
      const info = new Map<string, Pick<TabGroup, "name" | "icon" | "color"> & { parent: string | null }>();
      const enter = (chain: (Pick<TabGroup, "name" | "icon" | "color"> & { key: string })[]) =>
        chain.forEach((g, i) => {
          if (info.has(g.key)) return;
          const parent = chain[i - 1]?.key ?? null;
          info.set(g.key, { name: g.name, icon: g.icon, color: g.color, parent });
          inside.set(g.key, []);
          (parent ? inside.get(parent)! : area).push({ group: g.key });
        });
      const pinned = Object.values(s.groups).filter((g) => g.pinned && g.profileId === profileId);
      const pinnedGroupOf = new Map<string, TabGroup>();
      for (const g of pinned.map((g) => [g, depthOf(s.groups, g.id)] as const).sort((a, z) => a[1] - z[1]).map(([g]) => g)) g.tabIds.forEach((id) => pinnedGroupOf.set(id, g));
      const seen = new Set<string>();
      const home = homeWindow(s, profileId);
      for (const w of home ? [home, ...openWindows(s).filter((w) => w.id !== home.id)] : openWindows(s)) {
        for (const id of w.tabIds) {
          const t = s.tabs[id];
          if (!t || t.profileId !== profileId || seen.has(pinKeyOf(t))) continue;
          const g = pinnedGroupOf.get(id);
          if (t.pinned) area.push({ pin: { ...t, id: pinKeyOf(t) } });
          else if (g) {
            const chain = [...ancestorIds(s.groups, g.id).reverse().map((x) => s.groups[x]!).filter((x) => x.pinned), g];
            enter(chain.map((x) => ({ ...x, key: pinKeyOf(x) })));
            inside.get(pinKeyOf(g))!.push({ pin: { ...t, id: pinKeyOf(t) } });
          } else continue;
          seen.add(pinKeyOf(t));
        }
      }
      const park = s.parkedPins[profileId];
      const parkGroups = new Map((park?.groups ?? []).map((g) => [g.id, g]));
      const parkChain = (key: string) => {
        const chain: (Pick<TabGroup, "name" | "icon" | "color"> & { key: string })[] = [];
        for (let g = parkGroups.get(key); g && !chain.some((c) => c.key === g!.id); g = g.parentId ? parkGroups.get(g.parentId) : undefined) chain.unshift({ ...g, key: g.id });
        return chain;
      };
      for (const p of park?.tabs ?? []) {
        if (!p.groupId) area.push({ pin: p });
        else if (parkGroups.has(p.groupId)) (enter(parkChain(p.groupId)), inside.get(p.groupId)!.push({ pin: p }));
      }
      for (const g of park?.groups ?? []) enter(parkChain(g.id));
      const values = new Map<string, unknown>();
      const chosen = s.pinChoices[profileId] ?? {};
      const sync = s.pinSync[profileId] ?? {};
      const baseTab = (key: string) => base(`pin:t:${key}`) as PinValue | undefined;
      const baseGroup = (key: string) => base(`pin:g:${key}`) as PinGroupValue | undefined;
      const pinValue = (t: Pin, group: string | null, pos: string): PinValue => {
        const was = baseTab(t.id);
        const entry = was ? sync[t.id] : undefined;
        const waiting = !group && !!was?.g && entry?.g === was.g && now < (entry.w ?? 0);
        return {
          g: waiting ? was!.g : group,
          u: (group ? t.url : t.pinnedUrl || t.url) || "",
          t: t.customTitle,
          i: t.customIcon,
          ti: t.title,
          pos: waiting ? was!.pos : pos,
        };
      };
      const flat = (key: string): { pin: Pin; inner: string }[] => inside.get(key)!.flatMap((n) => ("pin" in n ? [{ pin: n.pin, inner: key }] : flat(n.group)));
      const nest = (key: string) => {
        for (const n of inside.get(key)!) {
          if (!("group" in n)) continue;
          const g = info.get(n.group)!;
          values.set(`${PIN_NEST}g:${n.group}`, { n: g.name, i: g.icon, c: legacyColor(g.color), p: key } satisfies NestGroupValue);
          nest(n.group);
        }
      };
      const legacyRank = (n: Node) => ("pin" in n ? (n.pin.pinnedAsRow ? 1 : 0) : 2);
      area.sort((a, z) => legacyRank(a) - legacyRank(z));
      const areaPositions = assignPositions(area.map((n) => ("pin" in n ? ((baseTab(n.pin.id)?.g ?? null) === null ? baseTab(n.pin.id)?.pos : undefined) : baseGroup(n.group)?.pos)));
      area.forEach((n, i) => {
        if ("pin" in n) {
          values.set(`pin:t:${n.pin.id}`, pinValue(n.pin, null, areaPositions[i]!));
          return;
        }
        const g = info.get(n.group)!;
        values.set(`pin:g:${n.group}`, { n: g.name, i: g.icon, c: legacyColor(g.color), pos: areaPositions[i]! } satisfies PinGroupValue);
        const members = flat(n.group);
        const positions = assignPositions(members.map(({ pin }) => (baseTab(pin.id)?.g === n.group ? baseTab(pin.id)?.pos : undefined)));
        members.forEach(({ pin, inner }, j) => {
          values.set(`pin:t:${pin.id}`, pinValue(pin, n.group, positions[j]!));
          if (inner !== n.group) values.set(`${PIN_NEST}t:${pin.id}`, { g: inner } satisfies NestTabValue);
        });
        nest(n.group);
      });
      const choiceOf = (k: string) => (k.startsWith("pin:g:") ? groupChoiceKey(k.slice(6)) : placeChoiceKey(k.slice(6)));
      return {
        values,
        ignore: (k) => k.startsWith(PIN_ROW),
        republish: (k) => k.startsWith("pin:") && choiceOf(k) in chosen && !queued(k),
        published: (keys) =>
          settleChoices(profileId, Object.fromEntries([...keys].filter((k) => k.startsWith("pin:")).map(choiceOf).filter((c) => c in chosen).map((c) => [c, chosen[c]!]))),
      } satisfies Extraction;
    },
    apply: (visible, changed, base, records) => {
      return applyNativePins(profileId, "pins", visible, changed, base, records);
    },
  };
}

const PIN_ORDER = "pord:g:";
type PinOrderValue = { a: string | null };

export function pinnedOrderAdapter(profileId: string): Adapter {
  const shownIn = (s: ReturnType<typeof store>) => openWindows(s).filter((w) => w.tabIds.some((id) => s.tabs[id]?.profileId === profileId));
  return {
    prefix: PIN_ORDER,
    extract: (base, queued, _now, _known, remote, stamp) => {
      const s = store();
      const home = homeWindow(s, profileId);
      const shown = !!home && shownIn(s).includes(home);
      const gone = (key: string) => remote(key) === null;
      const ignore = (k: string) => !gone(`pin:g:${k.slice(PIN_ORDER.length)}`);
      if (!shown && !s.parkedPins[profileId]) return { values: new Map(), ignore } satisfies Extraction;
      const anchors = shown ? pinnedAnchors(s, home!, profileId) : parkedAnchors(s, profileId);
      const chosen = s.pinChoices[profileId] ?? {};
      const choiceOf = (k: string) => orderChoiceKey(k.slice(PIN_ORDER.length));
      const rows = new Set((shown ? pinnedAreaKeys(s, home!, profileId) : parkedAreaKeys(s, profileId)).filter((k) => k.startsWith("t:")).map((k) => k.slice(2)));
      const values = new Map<string, unknown>();
      for (const [group, a] of anchors) {
        const was = base(`${PIN_ORDER}${group}`) as PinOrderValue | undefined;
        const since = stamp(`${PIN_ORDER}${group}`);
        const changedSince = (key: string) => since !== undefined && (stamp(key) ?? "") > since;
        const pin = was?.a ? (remote(`pin:t:${was.a}`) as PinValue | null | undefined) : undefined;
        const leftRows = !!was?.a && changedSince(`pin:t:${was.a}`) && (pin === null || (!!pin && pin.g !== null));
        const madeTile = !!was?.a && changedSince(`${PIN_ROW}${was.a}`) && remote(`${PIN_ROW}${was.a}`) !== ROW;
        const settled = leftRows || madeTile;
        const waiting = !(orderChoiceKey(group) in chosen) && !!was?.a && was.a !== a && !rows.has(was.a) && !settled;
        values.set(`${PIN_ORDER}${group}`, waiting ? was! : ({ a } satisfies PinOrderValue));
      }
      return {
        values,
        ignore,
        republish: (k) => choiceOf(k) in chosen && !queued(k),
        published: (published) => settleChoices(profileId, Object.fromEntries([...published].map(choiceOf).filter((c) => c in chosen).map((c) => [c, chosen[c]!]))),
      } satisfies Extraction;
    },
    apply: (visible, changed, base, records) => {
      return applyNativePins(profileId, "order", visible, changed, base, records);
    },
  };
}

const PIN_ROW = "pinrow:";
const ROW = 1;
const TILE = 0;

function settleChoices(profileId: string, published: Record<string, number>) {
  asSyncOrigin(() => nativeWrite({ name: "settlePinChoices", args: [profileId, JSON.parse(JSON.stringify(published))] }));
}

export function pinnedRowsAdapter(profileId: string): Adapter {
  const keyOf = (k: string) => k.slice(PIN_ROW.length);
  return {
    prefix: PIN_ROW,
    extract: (base, queued) => {
      const s = store();
      const values = new Map<string, unknown>();
      const known = new Set<string>();
      const chosen = s.pinChoices[profileId] ?? {};
      const home = homeWindow(s, profileId);
      const mark = (key: string, row: boolean | undefined) => {
        if (row) values.set(`${PIN_ROW}${key}`, ROW);
        else if (key in chosen || base(`${PIN_ROW}${key}`) !== undefined) values.set(`${PIN_ROW}${key}`, TILE);
      };
      const windows = home ? [home, ...openWindows(s).filter((w) => w.id !== home.id)] : openWindows(s);
      for (const w of windows) {
        for (const id of w.tabIds) {
          const t = s.tabs[id];
          if (!t?.pinned || t.profileId !== profileId || known.has(pinKeyOf(t))) continue;
          known.add(pinKeyOf(t));
          mark(pinKeyOf(t), t.pinnedAsRow);
        }
      }
      for (const p of s.parkedPins[profileId]?.tabs ?? []) {
        if (p.groupId || known.has(p.id)) continue;
        known.add(p.id);
        mark(p.id, p.pinnedAsRow);
      }
      return {
        values,
        ignore: (k) => !known.has(keyOf(k)) && base(`pin:t:${keyOf(k)}`) === undefined,
        republish: (k) => keyOf(k) in chosen && !queued(k),
        published: (keys) => settleChoices(profileId, Object.fromEntries([...keys].map(keyOf).filter((k) => k in chosen).map((k) => [k, chosen[k]!]))),
      } satisfies Extraction;
    },
    apply: (visible, changed, base, records) => {
      return applyNativePins(profileId, "rows", visible, changed, base, records);
    },
  };
}

export function groupLooksAdapter(profileId: string): Adapter {
  const keyOf = (k: string) => k.slice(GROUP_LOOK.length);
  const groupRecords = (key: string) => [`pin:g:${key}`, `${PIN_NEST}g:${key}`];
  return {
    prefix: GROUP_LOOK,
    extract: (_base, _queued, _now, recorded, remote) => {
      const s = store();
      const values = new Map<string, unknown>();
      const known = new Set<string>();
      const offer = (key: string, color: TabGroup["color"]) => {
        if (known.has(key)) return;
        known.add(key);
        if (color === "none") values.set(`${GROUP_LOOK}${key}`, NO_BOX);
      };
      for (const g of Object.values(s.groups)) if (g.pinned && g.profileId === profileId) offer(pinKeyOf(g), g.color);
      for (const g of s.parkedPins[profileId]?.groups ?? []) offer(g.id, g.color);
      const gone = (key: string) => groupRecords(key).some(recorded) && groupRecords(key).every((k) => (remote(k) ?? null) === null);
      return { values, ignore: (k) => !known.has(keyOf(k)) && !gone(keyOf(k)) } satisfies Extraction;
    },
    apply: (visible, changed, base, records) => {
      return applyNativePins(profileId, "looks", visible, changed, base, records);
    },
  };
}

const PIN_HOME = "pgh:";


export function pinnedHomesAdapter(profileId: string): Adapter {
  const keyOf = (k: string) => k.slice(PIN_HOME.length);
  return {
    prefix: PIN_HOME,
    publishAfterPull: true,
    extract: (base, _queued, _now, recorded, remote) => {
      const s = store();
      const values = new Map<string, unknown>();
      const known = new Set<string>();
      const held = new Set<string>();
      const offer = (key: string, member: boolean, home: string | null | undefined) => {
        if (known.has(key)) return;
        known.add(key);
        if (!member) return;
        const k = `${PIN_HOME}${key}`;
        if (!home) held.add(key);
        else if (base(k) !== undefined || (remote(k) ?? null) === null) values.set(k, home);
      };
      const members = pinnedGroupMembers(s);
      const home = homeWindow(s, profileId);
      for (const w of home ? [home, ...openWindows(s).filter((w) => w.id !== home.id)] : openWindows(s)) {
        for (const id of w.tabIds) {
          const t = s.tabs[id];
          if (t?.profileId === profileId && (t.pinned || members.has(id))) offer(pinKeyOf(t), !t.pinned, t.pinnedUrl);
        }
      }
      for (const p of s.parkedPins[profileId]?.tabs ?? []) offer(p.id, !!p.groupId, p.pinnedUrl || p.url);
      const unpinned = (key: string) => recorded(`pin:t:${key}`) && remote(`pin:t:${key}`) === null;
      return {
        values,
        ignore: (k) => held.has(keyOf(k)) || (!known.has(keyOf(k)) && base(`pin:t:${keyOf(k)}`) === undefined && !unpinned(keyOf(k))),
      } satisfies Extraction;
    },
    apply: (visible, changed, base, records) => {
      return applyNativePins(profileId, "homes", visible, changed, base, records);
    },
  };
}

const TILE_FOLDER = "tilefold:";
const FOLDER_NAME = `${TILE_FOLDER}n:`;
type TileFolderValue = { f: string };
type FolderNameValue = { n: string };

const syncedFolderId = (value: unknown) => {
  const v = value as TileFolderValue | undefined;
  return v && typeof v.f === "string" ? v.f : undefined;
};
const syncedName = (value: unknown) => {
  const v = value as FolderNameValue | undefined;
  return v && typeof v.n === "string" ? v.n : undefined;
};
const localFolders = new Map<string, Set<string>>();

export function tileFoldersAdapter(profileId: string): Adapter {
  const keyOf = (k: string) => k.slice(TILE_FOLDER.length);
  return {
    prefix: TILE_FOLDER,
    extract: (base, _queued, _now, recorded, remote) => {
      const s = store();
      const values = new Map<string, unknown>();
      const known = new Set<string>();
      const local = new Map<string, TileFolder>();
      const mark = (key: string, folder: TileFolder | undefined) => {
        known.add(key);
        if (!folder) return;
        values.set(`${TILE_FOLDER}${key}`, { f: folder.id } satisfies TileFolderValue);
        const was = local.get(folder.id);
        if (!was || (folder.renamedAt ?? -1) > (was.renamedAt ?? -1)) local.set(folder.id, folder);
      };
      const unpinned = (key: string) => recorded(`pin:t:${key}`) && remote(`pin:t:${key}`) === null;
      const home = homeWindow(s, profileId);
      for (const w of home ? [home, ...openWindows(s).filter((w) => w.id !== home.id)] : openWindows(s)) {
        for (const id of w.tabIds) {
          const t = s.tabs[id];
          if (t?.pinned && t.profileId === profileId && !known.has(pinKeyOf(t))) mark(pinKeyOf(t), tileFolderOf(t));
        }
      }
      for (const p of s.parkedPins[profileId]?.tabs ?? []) if (!p.groupId && !known.has(p.id)) mark(p.id, p.pinnedAsRow ? undefined : p.tileFolder);
      for (const [folderId, folder] of local) {
        const synced = base(`${FOLDER_NAME}${folderId}`);
        if (folder.renamedAt !== undefined && syncedName(synced) !== folder.name) values.set(`${FOLDER_NAME}${folderId}`, { n: folder.name } satisfies FolderNameValue);
        else if (synced !== undefined) values.set(`${FOLDER_NAME}${folderId}`, synced);
      }
      const had = localFolders.get(profileId) ?? new Set();
      localFolders.set(profileId, new Set(local.keys()));
      const ignore = (k: string) => {
        if (k.startsWith(FOLDER_NAME)) return !had.has(k.slice(FOLDER_NAME.length));
        return !known.has(keyOf(k)) && base(`pin:t:${keyOf(k)}`) === undefined && !unpinned(keyOf(k));
      };
      return { values, ignore } satisfies Extraction;
    },
    apply: (visible, changed, base, records) => {
      return applyNativePins(profileId, "tileFolders", visible, changed, base, records);
    },
  };
}
