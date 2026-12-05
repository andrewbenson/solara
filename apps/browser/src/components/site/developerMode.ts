import { create } from "zustand";

export const useUrlEdit = create<{ tabId: string | null; request: number }>(() => ({ tabId: null, request: 0 }));

export function endUrlEdit(tabId: string) {
  if (useUrlEdit.getState().tabId === tabId) useUrlEdit.setState({ tabId: null });
}
