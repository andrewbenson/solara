import assert from "node:assert/strict";
import { readFileSync, readdirSync } from "node:fs";
import { test } from "node:test";
import { fileURLToPath } from "node:url";
import { documentWrites } from "../test-native/shell.ts";

const calls = [];
const listeners = new Map();
let current = { revision: 0 };
globalThis.acTestNativeModules = {
  SolaraSettings: {
    liveInitialReplica: () => current,
    liveCommand: async (name, payloadJSON) => {
      calls.push({ name, payload: JSON.parse(payloadJSON) });
      return JSON.stringify({ revision: current.revision });
    },
    addListener: (name, listener) => { listeners.set(name, listener); return { remove: () => listeners.delete(name) }; },
  },
};

const store = await import("./store.ts");

test("dismiss sends one command and catches up to the command revision", async () => {
  let latest;
  const stop = store.onLiveSnapshot((replica) => { latest = replica; });
  current = { revision: 2, meetingAlertJSON: "null" };
  await store.dismissAlert("o");
  assert.deepEqual(calls, [{ name: "dismissAlert", payload: { occurrence: "o" } }]);
  assert.equal(latest, current);
  assert.equal(documentWrites.includes("live.json"), false);
  stop();
});

test("source tree has no live.json write through a literal or alias", () => {
  const root = fileURLToPath(new URL("../", import.meta.url));
  const visit = (dir) => readdirSync(dir, { withFileTypes: true }).flatMap((entry) => entry.isDirectory() ? visit(`${dir}/${entry.name}`) : [`${dir}/${entry.name}`]);
  for (const path of visit(root).filter((path) => /\.(?:[cm]?[jt]sx?)$/.test(path))) {
    const source = readFileSync(path, "utf8");
    const aliases = [...source.matchAll(/(?:const|let)\s+(\w+)\s*=\s*["']live\.json["']/g)].map((match) => match[1]);
    const writes = [...source.matchAll(/writeDocument\s*\(\s*([A-Za-z_$][\w$]*|"[^"]*"|'[^']*')/g)];
    for (const match of writes) assert.equal(match[1] === '"live.json"' || match[1] === "'live.json'" || aliases.includes(match[1]), false, path);
  }
});

test("calendar and meeting alert replicas update their UI stores without replacing unchanged values", async () => {
  const calendar = await import("./calendar.ts");
  const alerts = await import("./alerts.ts");
  const beforeEvents = calendar.useCalendar.getState().events;
  const event = { id: "standup", occurrence: "standup@1", calendarId: "work", color: "#123456", title: "Standup", start: 10, end: 20, allDay: false, location: "", notes: "", url: "", cancelled: false, declined: false, organizer: null, attendees: [] };
  const calendarJSON = JSON.stringify({ access: "fixture", calendars: [], events: [event], loading: false, error: null, lastFetch: 10 });
  listeners.get("onLiveReplica")({ revision: 11, calendarJSON, meetingAlertJSON: JSON.stringify(event) });
  assert.notEqual(calendar.useCalendar.getState().events, beforeEvents);
  assert.deepEqual(calendar.useCalendar.getState().events, [event]);
  assert.deepEqual(alerts.useMeetingAlert.getState().event, event);
  const appliedEvents = calendar.useCalendar.getState().events;
  const appliedAlert = alerts.useMeetingAlert.getState().event;
  listeners.get("onLiveReplica")({ revision: 12, calendarJSON, meetingAlertJSON: JSON.stringify(event) });
  assert.equal(calendar.useCalendar.getState().events, appliedEvents);
  assert.equal(alerts.useMeetingAlert.getState().event, appliedAlert);
  listeners.get("onLiveReplica")({ revision: 10, calendarJSON: "{}", meetingAlertJSON: "null" });
  assert.equal(alerts.useMeetingAlert.getState().event, appliedAlert);
  assert.equal(documentWrites.includes("live.json"), false);
});

test("live source no longer reads EventKit events or schedules moved polling", () => {
  const root = fileURLToPath(new URL("./", import.meta.url));
  for (const name of ["calendar.ts", "alerts.ts"]) {
    const source = readFileSync(`${root}/${name}`, "utf8");
    assert.doesNotMatch(source, /\b(?:systemCalendars|systemCalendarEvents|calendarAuthorization|requestCalendarAccess|onCalendarChanged|everySlowly)\b/, name);
  }
});
