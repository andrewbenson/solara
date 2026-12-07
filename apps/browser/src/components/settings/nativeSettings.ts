import { nativeSettingsAvailable, publishSettingsTopic, serveNativeSettings, type SettingsHandler } from "@solara/settings";
import { syncHandlers } from "./native/sync";

const handlers: Record<string, SettingsHandler> = {};
const publishers: (() => void)[] = [];
let started = false;
let bridgeStarted = false;

export function addNativeSettingsHandlers(added: Record<string, SettingsHandler>, publish?: () => void) {
  Object.assign(handlers, added);
  if (!publish) return;
  publishers.push(publish);
  if (started) publish();
}

function updateChecksNote() {
  return null;
}

export function startNativeSettings(): boolean {
  if (!bridgeStarted) {
    bridgeStarted = true;
    Object.assign(
      handlers,
      syncHandlers,
    );
    serveNativeSettings(handlers);
  }
  if (started) return true;
  if (!nativeSettingsAvailable()) return false;
  started = true;
  publishSettingsTopic("about.updateChecksNote", updateChecksNote());
  for (const publish of publishers) publish();
  return true;
}
