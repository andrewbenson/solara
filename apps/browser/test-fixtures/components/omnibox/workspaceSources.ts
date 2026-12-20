import type { BrowserState } from "../../store/workspaceTypes";
export const queryTabRows = (state: Pick<BrowserState, "tabs">, profileId: string) => Object.values(state.tabs)
  .filter((tab) => tab.profileId === profileId)
  .map((tab) => ({ id: tab.id, url: tab.url, title: tab.title, favicon: tab.favicon ?? null }));
