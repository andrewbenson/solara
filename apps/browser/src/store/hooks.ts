import { createContext, useContext } from "react";

export const WindowContext = createContext<string | null>(null);

export function useWindowId(): string {
  return useContext(WindowContext) ?? "";
}

export const PageProfileContext = createContext<string | null>(null);
