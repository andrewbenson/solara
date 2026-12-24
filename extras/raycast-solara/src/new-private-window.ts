import { closeMainWindow } from "@raycast/api";
import { showFailureToast } from "@raycast/utils";
import { client } from "./solara";

export default async function Command() {
  try {
    await closeMainWindow();
    await client.newPrivateWindow();
  } catch (error) {
    await showFailureToast(error, { title: "Couldn’t open a private window" });
  }
}
