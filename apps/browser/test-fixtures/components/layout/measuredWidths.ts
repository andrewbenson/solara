import { createStore as create } from "zustand/vanilla";

export const useWidths = create<Record<string, number>>()(() => ({}));

export function setNativeMeasuredWidths(widths: Record<string, number>) {
  const changed: Record<string, number> = {};
  const current = useWidths.getState();
  for (const [key, width] of Object.entries(widths)) {
    if (current[key] !== width) changed[key] = width;
  }
  if (Object.keys(changed).length) useWidths.setState(changed);
}

export function dropNativeMeasuredWidth(key: string) {
  useWidths.setState((state) => {
    const next = { ...state };
    delete next[key];
    return next;
  }, true);
}
