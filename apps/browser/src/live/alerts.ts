import { create } from "zustand";
import { joinLiveMeeting } from "@solara/settings";
import type { CalendarEvent } from "./meetings";
import { onLiveSnapshot, dismissAlert } from "./store";

export const useMeetingAlert = create<{ event: CalendarEvent | null }>()(() => ({ event: null }));

let alertJSON = "null";

export function applyMeetingAlertReplica(meetingAlertJSON: string): void {
  if (meetingAlertJSON === alertJSON) return;
  alertJSON = meetingAlertJSON;
  useMeetingAlert.setState({ event: JSON.parse(meetingAlertJSON) as CalendarEvent | null });
}

onLiveSnapshot((replica) => { if (replica.meetingAlertJSON) applyMeetingAlertReplica(replica.meetingAlertJSON); });

export function joinEvent(event: CalendarEvent, openAll = false, windowId?: string) {
  void joinLiveMeeting(event, windowId ?? null, openAll).then((joined) => {
    if (joined) dismiss(event);
  }).catch(() => {});
}

export function dismiss(event: CalendarEvent) {
  if (useMeetingAlert.getState().event?.occurrence === event.occurrence) useMeetingAlert.setState({ event: null });
  void dismissAlert(event.occurrence).catch(() => {
    if (useMeetingAlert.getState().event === null) useMeetingAlert.setState({ event });
  });
}
