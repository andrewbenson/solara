import { type GroupPlacement, type TabPlacement } from "./organize";

export type Drop =
  | { type: "tabs"; placement: TabPlacement }
  | { type: "group"; groupId: string; placement: GroupPlacement }
  | { type: "live" }
  | { type: "onto"; targetId: string }
  | { type: "folder"; ontoId: string; beforeId?: string | null }
  | { type: "none" };

export type ClickMods = { metaKey?: boolean; shiftKey?: boolean; altKey?: boolean };
