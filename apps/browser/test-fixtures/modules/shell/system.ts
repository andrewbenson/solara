import { nativeModule, optionalNativeModule } from "./nativeModules";

export type MenuShortcut = {
  id: string;
  title: string;
  path: string[];
  key: string;
  modifiers: ShortcutModifier[];
  defaultKey: string;
  defaultModifiers: ShortcutModifier[];
  remappable: boolean;
  aliases?: string[][];
  bindings: [key: string, ...modifiers: ShortcutModifier[]][];
  precedence?: ShortcutPrecedence;
  defaultPrecedence?: ShortcutPrecedence;
  precedenceFixed?: boolean;
};

export type ShortcutHints = [id: string, hint: string][];

export type ShortcutPrecedence = "solara" | "website" | "both";

export type ShortcutModifier = "control" | "option" | "shift" | "command" | "function";

type LaunchAtLoginStatus = "enabled" | "requiresApproval" | "notRegistered" | "notFound";

export type SystemNative = {
  backgroundInstance?: boolean;
  isDefaultBrowser(): Promise<boolean>;
  setAsDefaultBrowser(): Promise<boolean>;
  launchAtLoginStatus(): Promise<LaunchAtLoginStatus>;
  setLaunchAtLogin(enabled: boolean): Promise<void>;
  fileExists(path: string): boolean;
  openFile(path: string): Promise<boolean>;
  revealFile(path: string): Promise<boolean>;
  moveToTrash(path: string): Promise<boolean>;
  fileIcon(path: string, size: number): Promise<string | null>;
  appIcon(pid: number, size: number): Promise<string | null>;
  hapticTick(): void;
  menuShortcuts(): Promise<MenuShortcut[]>;
  shortcutHints(): Promise<ShortcutHints>;
  recordShortcut(): Promise<{ key: string; modifiers: ShortcutModifier[] } | null>;
  cancelRecording(): Promise<void>;
  setThinScrollBars?(thin: boolean): Promise<void>;
};

const System = nativeModule("SolaraSystem");

export const backgroundInstance = System.backgroundInstance === true;
export const isDefaultBrowser = () => System.isDefaultBrowser();
export const setAsDefaultBrowser = () => System.setAsDefaultBrowser();
export const launchAtLoginStatus = () => System.launchAtLoginStatus();
export const setLaunchAtLogin = (enabled: boolean) => System.setLaunchAtLogin(enabled);

export const fileExists = (path: string) => System.fileExists(path);
export const openFile = (path: string) => System.openFile(path);
export const revealFile = (path: string) => System.revealFile(path);
export const moveToTrash = (path: string) => System.moveToTrash(path);
export const fileIcon = (path: string, size = 32) => System.fileIcon(path, size);
export const runningAppIcon = (pid: number, size = 32) => System.appIcon(pid, size);
export const hapticTick = () => System.hapticTick();
export const menuShortcuts = () => System.menuShortcuts();
export const shortcutHints = (): Promise<ShortcutHints> => System.shortcutHints();
export const recordShortcut = () => System.recordShortcut();
export const cancelShortcutRecording = () => System.cancelRecording();
export const setThinScrollBars = (thin: boolean) => System.setThinScrollBars?.(thin) ?? Promise.resolve();

export type MiddleClickEvent = { shiftKey: boolean; altKey: boolean; metaKey: boolean };
