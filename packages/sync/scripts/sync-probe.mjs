import { sleep } from "../../../scripts/lib/instance.mjs";

export function syncProbe(app) {
  const run = (action, args = {}) => app.probe("sync.driver", { action, ...args }, { timeout: 45000 });
  const drive = (action, args = {}) => app.probe("sync.drive", { action, ...args }, { timeout: 45000 });
  return {
    run, drive,
    create: () => run("create"),
    state: () => run("state"),
    ownership: () => run("ownership"),
    sleep: (sleeping) => run("sleep", { sleeping }),
    sync: () => drive("syncNow"),
    words: async () => (await drive("words")).words,
    recover: (phrase) => drive("recover", { phrase }),
    evidence: (scope) => run("folderEvidence", { scope }),
  };
}

export async function syncReady(app, check, timeout = 45000) {
  const deadline = Date.now() + timeout;
  const sync = syncProbe(app);
  while (Date.now() < deadline && app.alive) {
    try {
      if (await check(sync)) return;
    } catch (error) {
      if (!String(error.message).includes("notReady")) throw error;
    }
    await sleep(200);
  }
  throw new Error("Native sync driver did not become ready");
}
