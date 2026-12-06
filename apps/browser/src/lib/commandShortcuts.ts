import { onAppEvent, shortcutHints, type ShortcutHints } from "@solara/shell";
import { useEffect } from "react";
import { create } from "zustand";

const useHints = create<{ hints: ReadonlyMap<string, string>; revision: number }>(() => ({ hints: new Map(), revision: 0 }));
let guests = 0;
let stopListening: (() => void) | undefined;

export function setShortcutHints(hints: ShortcutHints) {
  useHints.setState((state) => ({ hints: new Map(hints), revision: state.revision + 1 }));
}

export function startShortcutHints() {
  if (guests++ === 0) {
    const subscription = onAppEvent((event) => {
      if (event.type === "shortcutHints") setShortcutHints(event.hints);
    });
    const stop = () => subscription.remove();
    stopListening = stop;
    const revision = menuBarRevision();
    void shortcutHints().then((hints) => {
      if (stopListening === stop && menuBarRevision() === revision) setShortcutHints(hints);
    }, () => {});
  }
  return () => {
    if (--guests !== 0) return;
    stopListening?.();
    stopListening = undefined;
  };
}

export const menuBarRevision = () => useHints.getState().revision;
export const shortcutHint = (id: string) => useHints.getState().hints.get(id);

export function withShortcut(title: string, hint: string | undefined): string {
  return hint ? `${title} (${hint})` : title;
}

export function useShortcutHint(id: string) {
  useEffect(startShortcutHints, []);
  return useHints((state) => state.hints.get(id));
}
