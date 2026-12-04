const DIGITS = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
const BASE = DIGITS.length;
const digit = (c: string | undefined) => (c === undefined ? 0 : DIGITS.indexOf(c));
const ANCHOR = /^[0-9A-Za-z]*[1-9A-Za-z]$/;
const usableAnchor = (p: unknown): p is string => typeof p === "string" && ANCHOR.test(p);

function positionBetween(a: string, b: string | null): string {
  if (b !== null && a >= b) throw new Error(`positionBetween: ${a} >= ${b}`);
  if (b !== null) {
    let n = 0;
    while ((a[n] ?? "0") === b[n]) n++;
    if (n > 0) return b.slice(0, n) + positionBetween(a.slice(n), b.slice(n));
  }
  const da = digit(a[0]);
  const db = b !== null ? digit(b[0]) : BASE;
  if (db - da > 1) return DIGITS[Math.round((da + db) / 2)]!;
  if (b !== null && b.length > 1) return b.slice(0, 1);
  return DIGITS[da]! + positionBetween(a.slice(1), null);
}

export function assignPositions(existing: (string | undefined)[], bookmarks?: { key: string; id: string }[]): string[] {
  const tails: number[] = [];
  const previous = new Array<number>(existing.length).fill(-1);
  existing.forEach((p, i) => {
    if (!usableAnchor(p)) return;
    let lo = 0;
    let hi = tails.length;
    while (lo < hi) {
      const mid = (lo + hi) >> 1;
      const anchor = tails[mid]!;
      if (existing[anchor]! < p || (bookmarks && existing[anchor] === p && bookmarks[anchor]!.key < bookmarks[i]!.key)) lo = mid + 1;
      else hi = mid;
    }
    if (lo > 0) previous[i] = tails[lo - 1]!;
    tails[lo] = i;
  });
  const keep = new Set<number>();
  for (let i = tails.length ? tails[tails.length - 1]! : -1; i >= 0; i = previous[i]!) keep.add(i);

  if (bookmarks) {
    let previous = -1;
    for (let i = 0; i < existing.length; i++) {
      if (!keep.has(i)) continue;
      if (previous >= 0 && existing[i] === existing[previous] && i !== previous + 1) keep.delete(i);
      else previous = i;
    }
  }

  const out = new Array<string>(existing.length);
  for (const i of keep) out[i] = existing[i]!;
  let before = "";
  for (let i = 0; i < existing.length; i++) {
    if (keep.has(i)) {
      before = out[i]!;
      continue;
    }
    let next: string | null = null;
    for (let j = i + 1; j < existing.length; j++) {
      if (keep.has(j)) {
        next = out[j]!;
        break;
      }
    }
    let position = positionBetween(before, next);
    if (bookmarks) {
      while (next?.startsWith(position)) position = positionBetween(position, next);
      position += bookmarks[i]!.id + "1";
    }
    out[i] = position;
    before = out[i]!;
  }
  return out;
}
