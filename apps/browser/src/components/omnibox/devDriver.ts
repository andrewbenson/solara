import { useEffect, useRef, type RefObject } from "react";
import { perfProbeEnabled } from "../../lib/perfProbe";
import { omniboxActionDriver } from "./nativeActions";
import type { NativeOmniboxHandle, NewTabMenuChoice } from "@solara/settings";

type OmniboxDriver = {
  type(text: string): void;
  clear(): void;
  key(key: string, mods?: { metaKey?: boolean; altKey?: boolean; shiftKey?: boolean; ctrlKey?: boolean }): void;
  submit(): void;
  applyMenu(choice: NewTabMenuChoice): void;
  select(start: number, end: number): void;
  state(): unknown;
  measure(): Promise<{ x: number; y: number; width: number; height: number }>;
};

const drivers = new Map<string, OmniboxDriver>();
const nativePanels = new Map<string, RefObject<NativeOmniboxHandle | null>>();

type OmniboxTrace = { bar: string; typed: string; heard: number; committed: number };
let trace: OmniboxTrace[] | null = null;

export function traceOmnibox(entry: OmniboxTrace) {
  if (__DEV__ && trace) trace.push(entry);
}

export const omniboxDrivers = {
  actions: omniboxActionDriver,
  get: (id: string) => drivers.get(id),
  nativePanel: (windowId: string) => nativePanels.get(windowId)?.current ?? null,
  ids: () => [...drivers.keys()],
  trace: {
    start: () => void (trace = []),
    stop: () => {
      const out = trace ?? [];
      trace = null;
      return out;
    },
  },
};

export function useOmniboxDriver(id: string, driver: OmniboxDriver) {
  const latest = useRef(driver);
  latest.current = driver;
  useEffect(() => {
    if (!id || (!__DEV__ && !perfProbeEnabled)) return;
    const proxy: OmniboxDriver = {
      type: (text) => latest.current.type(text),
      clear: () => latest.current.clear(),
      key: (key, mods) => latest.current.key(key, mods),
      submit: () => latest.current.submit(),
      applyMenu: (choice) => latest.current.applyMenu(choice),
      select: (start, end) => latest.current.select(start, end),
      state: () => latest.current.state(),
      measure: () => latest.current.measure(),
    };
    drivers.set(id, proxy);
    return () => {
      if (drivers.get(id) === proxy) drivers.delete(id);
    };
  }, [id]);
}

export function useNativePanelDriver(windowId: string, ref: RefObject<NativeOmniboxHandle | null>) {
  useEffect(() => {
    nativePanels.set(windowId, ref);
    return () => { if (nativePanels.get(windowId) === ref) nativePanels.delete(windowId); };
  }, [windowId, ref]);
}
