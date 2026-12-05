import { nativeSettingsAvailable, publishSettingsTopic, serveNativeSettings, type SettingsHandler } from "@solara/settings";
import { compactMemory } from "../../lib/memoryTrim";
import { autofillHandlers } from "./native/autofill";
import { passwordsHandlers, publishPasswords } from "./native/passwords";
import { privacyHandlers, publishPrivacy } from "./native/privacy";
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

const coreHandlers: Record<string, SettingsHandler> = {
  "memory.compact": () => compactMemory(),
};

function updateChecksNote() {
  return null;
}

export function startNativeSettings(): boolean {
  if (!bridgeStarted) {
    bridgeStarted = true;
    Object.assign(
      handlers,
      coreHandlers,
      privacyHandlers,
      passwordsHandlers,
      autofillHandlers,
      syncHandlers,
    );
    serveNativeSettings(handlers);
  }
  if (started) return true;
  if (!nativeSettingsAvailable()) return false;
  started = true;
  publishSettingsTopic("about.updateChecksNote", updateChecksNote());
  for (const publish of [publishPrivacy, publishPasswords, ...publishers]) publish();
  return true;
}
