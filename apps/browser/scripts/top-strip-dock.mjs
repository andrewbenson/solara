import assert from "node:assert/strict";

const duration = 0.260;
const maxStep = 1 / 60;

export function dockSlide(from, to, velocity, seconds) {
  if (seconds >= duration) return { position: to, velocity: 0, done: true };
  if (!seconds) return { position: from, velocity, done: false };
  if (velocity) {
    const room = velocity > 0 ? 1 - from : from;
    const brake = Math.min(duration, 3 * room / Math.abs(velocity));
    const t = seconds / duration, b = Math.min(1, seconds / brake);
    return {
      position: from + (to - from) * t ** 2 * (3 - 2 * t) + velocity * seconds * (1 - b) ** 2,
      velocity: (to - from) * 6 * t * (1 - t) / duration + velocity * (1 - b) * (1 - 3 * b), done: false,
    };
  }
  const x1 = 0.32, x2 = 0, y1 = from + (to - from) * 0.72;
  const point = (a, b, c, d, u) => a * (1 - u) ** 3 + 3 * b * u * (1 - u) ** 2 + 3 * c * u * u * (1 - u) + d * u ** 3;
  let lo = 0, hi = 1;
  for (let i = 0; i < 40; i++) {
    const u = (lo + hi) / 2;
    if (point(0, x1, x2, 1, u) < seconds / duration) lo = u;
    else hi = u;
  }
  const u = (lo + hi) / 2;
  const slope = (a, b, c, d) => (b - a) * (1 - u) ** 2 + 2 * (c - b) * u * (1 - u) + (d - c) * u * u;
  return { position: point(from, y1, to, to, u), velocity: slope(from, y1, to, to) / slope(0, x1, x2, 1) / duration, done: false };
}

export function assertDockTrace(rows, { fps, native, reversal = false }) {
  assert.ok(rows.length > 6 && rows.length <= 256, `bounded dock samples: ${rows.length}`);
  assert.ok([30, 60, 120].includes(fps), `supported display rate: ${fps}`);
  for (const row of rows) {
    assert.equal(row.length, 10);
    assert.ok(row.every(Number.isFinite), `finite sample: ${row}`);
  }
  const startIndex = rows.findIndex((r) => r[9] === 1);
  assert.ok(startIndex > 0, "armed before the command started moving");
  const start = rows[startIndex];
  assert.equal(start[1], 1 - start[3], "command starts at the opposite exact endpoint");
  assert.equal(start[2], 0, "first command starts at rest");
  for (let i = 1; i < rows.length; i++) {
    const gap = rows[i][0] - rows[i - 1][0];
    assert.ok(gap >= 0, "trace time is monotonic");
    if (rows[i - 1][9] === 1) {
      assert.ok(gap <= (native ? 1.75 : 3.5) * 1000 / fps, `missing display sample: ${gap} ms at ${fps} Hz`);
    }
  }
  const turnIndex = rows.findIndex((r, i) => i > startIndex && r[3] !== start[3]);
  assert.equal(turnIndex >= 0, reversal, "only the reversal leg changes target mid-run");
  const end = rows.findLast((r) => r[9] === 0);
  assert.ok(end, "a settled sample was recorded");
  const target = reversal ? 1 : start[3];
  assert.equal(end[1], target, "exact dock endpoint");
  if (native) {
    assert.ok(end[5] === (target ? 0 : -42), "exact strip endpoint");
    assert.equal(end[6], target ? 42 : 6, "exact card endpoint");
    assert.equal(end[7], target ? 20.75 : -21.25, "exact button endpoint");
    for (const row of rows) {
      assert.ok(Math.abs(row[5] - -42 * (1 - row[1])) <= 0.5, "strip follows dock");
      assert.ok(Math.abs(row[6] - (6 + 36 * row[1])) <= 0.5, "card follows dock");
      assert.ok(Math.abs(row[7] - (20.75 - Math.round(42 * (1 - row[1]) * 2) / 2)) <= 0.01, "buttons follow dock");
    }
  }
  const phases = reversal ? [rows.slice(startIndex, turnIndex), rows.slice(turnIndex)] : [rows.slice(startIndex)];
  const framesToSettle = Math.ceil(duration / Math.min(1 / fps, maxStep));
  let worst = 0;
  for (const [index, phase] of phases.entries()) {
    const origin = phase[0];
    const movingSamples = phase.slice(1).filter((row) => row[9] === 1 && row[1] !== origin[1]).length;
    const minimum = reversal && !index ? 3 : framesToSettle - 2;
    assert.ok(movingSamples >= minimum, `phase ${index} has ${movingSamples} intermediate moving samples; expected at least ${minimum}`);
    if (index === 1) {
      assert.ok(Math.abs(origin[1] - rows[turnIndex - 1][1]) <= 0.01, "reversal keeps the preceding position");
    }
    if (!index) assert.equal(phase[1][1], origin[1], "first frame holds the start");
    let elapsed = 0, retained = 0, reset = 0;
    for (let i = index ? 1 : 2; i < phase.length; i++) {
      const row = phase[i];
      const previous = !native && index && i === 1 ? rows[turnIndex - 1] : phase[i - 1];
      elapsed += Math.min(maxStep, (row[0] - previous[0]) / 1000);
      assert.ok(row[1] >= 0 && row[1] <= 1, "no overshoot");
      const model = dockSlide(origin[1], origin[3], origin[2], elapsed);
      retained = Math.max(retained, Math.abs(row[1] - model.position));
      if (index) reset = Math.max(reset, Math.abs(row[1] - dockSlide(origin[1], origin[3], 0, elapsed).position));
    }
    worst = Math.max(worst, retained);
    if (index) assert.ok(retained < reset, "reversal fits inherited velocity better than a restart");
  }
  assert.ok(worst <= 0.05, `frame-by-frame slide error ${worst} exceeds 0.05`);
  const settled = rows.findIndex((r, i) => i > startIndex && r[1] === target && r[9] === 0);
  assert.ok(settled > startIndex, "settle is observed after motion");
  if (!reversal) {
    const endpoint = rows.find((r, i) => i > startIndex && r[1] === target);
    const frames = (endpoint[0] - rows[startIndex + 1][0]) * fps / 1000;
    assert.ok(Math.abs(frames - framesToSettle) <= 1, `settles in ${frames.toFixed(2)} frames at ${fps} Hz; expected ${framesToSettle}±1`);
  } else {
    const turn = rows[turnIndex], prior = rows[turnIndex - 1];
    assert.ok(Math.abs((turn[0] - start[0]) * fps / 1000 - 6) <= 2, "reverses about six display frames into hide");
    assert.ok(Math.abs(turn[2]) > 0.01, "reversal inherits a nonzero velocity");
    assert.ok(Math.abs(turn[2] - prior[2]) <= 0.01, "reversal keeps the preceding velocity");
    assert.ok(rows.slice(turnIndex + 1).some((r) => Math.abs(r[1] - turn[1]) > 0.001), "reversal moves");
    assert.ok(rows.every((r) => r[8] === 0), "interrupted hide never admits peek");
  }
  if (target === 0) {
    const away = rows.findIndex((r) => r[4] === 1);
    const enabled = rows.findIndex((r) => r[8] === 1);
    assert.ok(away >= settled, "away waits for settle");
    assert.ok(enabled >= away, "peek waits for away");
    assert.ok(rows.slice(startIndex, settled).every((r) => r[8] === 0), "peek stays disabled during hide");
    if (native) {
      assert.equal(away, settled, "native away changes on settle sample");
      assert.equal(enabled, settled, "native peek enables on settle sample");
    } else {
      assert.ok(enabled >= 0 && rows[enabled][0] - rows[away][0] <= 1000 / fps + 2, "RN peek mounts within one frame of away");
    }
  } else {
    assert.equal(end[4], 0, "shown dock is not away");
    assert.equal(end[8], 0, "shown dock disables peek");
  }
  return { fps, worst, samples: rows.length };
}
