export async function sampleShortcutHandoff(gap, paste, measure, discard = () => {}) {
  for (let attempt = 1; ; attempt++) {
    const sample = await measure();
    const routed = sample.inDestination && !String(sample.inPage).includes(paste);
    const onTime = sample.held >= gap - 1 && sample.held < gap + 30;
    if (onTime || !routed || attempt === 3) return { ...sample, passed: routed && onTime };
    discard(sample);
  }
}
