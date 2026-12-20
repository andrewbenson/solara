import { fixtureProbe } from "./driver-b-probe.mjs";
import { randomUUID } from "node:crypto";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { sleep } from "./instance.mjs";

export function bookmarkProbe(app, profileId = "default", windowId = "w1") {
  const drive = (action, args = {}) => fixtureProbe(app, { action, windowId, ...args }, { timeout: 120000 });
  const read = async () => {
    const { profiles, views } = JSON.parse((await drive("bookmarkProjection")).projection);
    const binding = profiles[profileId];
    return binding && { ...binding, ...views[binding.engine] };
  };
  const ready = async () => {
    for (const end = Date.now() + 60000; Date.now() < end; await sleep(80)) {
      const view = await read().catch(error => {
        if (error.code !== "notReady") throw error;
        return null;
      });
      if (view?.readyForSync) return view;
    }
    throw new Error(`Bookmark writer not ready for ${profileId}`);
  };
  const mutate = async (method, ...args) => {
    const { engine, generation } = await drive("bookmarkBinding", { profileId });
    const requestId = randomUUID();
    writeFileSync(join(app.data, `mutations-${requestId}.json`), JSON.stringify([{ method, args }]), { flag: "wx" });
    const receipt = await drive("bookmarkMutations", { profileId, requestId, engine, generation });
    return JSON.parse(receipt.results)[0];
  };
  return { drive, read, ready, mutate, document: async () => (await read()).document };
}
