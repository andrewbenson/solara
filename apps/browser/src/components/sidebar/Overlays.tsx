import { useWindowId } from "../../store/hooks";
import { MeetingAlert } from "../live/MeetingAlert";

export function SidebarOverlays({ windowWidth }: { windowWidth: number }) {
  const windowId = useWindowId();
  return <MeetingAlert windowId={windowId} windowWidth={windowWidth} />;
}
