export type NativeActionOwnership = { nativeActions?: boolean };

let disabled = false;
let received: Record<string, number> = {};
export function recordOmniboxFallback(name: string, ownership: NativeActionOwnership | undefined): void {
  if (__DEV__ && !ownership?.nativeActions) received[name] = (received[name] ?? 0) + 1;
}

export const omniboxActionDriver = {
  disableJS(value: boolean) {
    if (__DEV__) disabled = value;
  },
  reset() {
    received = {};
  },
  state: () => ({ disabled, received: { ...received }, executed: {} }),
};
