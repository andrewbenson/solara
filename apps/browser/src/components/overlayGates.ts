export function pillPresence(mounted: boolean, revealed: boolean, shown: boolean) {
  return { mounted: mounted || shown, shown: shown && revealed };
}
