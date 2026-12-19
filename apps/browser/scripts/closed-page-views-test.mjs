import { execFileSync } from "node:child_process";
import { mkdirSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { parseArgs } from "node:util";
import { escapeHtml } from "../../../scripts/lib/fixture-html.mjs";
import { attach, session, sleep } from "../../../scripts/lib/instance.mjs";

const { positionals, values } = parseArgs({
  allowPositionals: true,
  options: { closes: { type: "string", default: "8" }, help: { type: "boolean" } },
});
if (values.help || positionals.length !== 2) {
  console.log("Usage: node apps/browser/scripts/closed-page-views-test.mjs <Debug app> <new scratch directory> [--closes 8]");
  process.exit(values.help ? 0 : 64);
}
const [appPath, outputPath] = positionals.map((path) => resolve(path));
const closes = Number(values.closes);
if (!Number.isSafeInteger(closes) || closes < 1) throw new Error("--closes must be a positive integer");
const ac = fileURLToPath(new URL("../../../scripts/agent/ac", import.meta.url));
const data = join(outputPath, "data");
const windowId = "w1";
let requests = 0;
const fixture = createServer((request, response) => {
  if (request.url.startsWith("/closing-")) requests++;
  response.writeHead(200, { "Content-Type": "text/html; charset=utf-8", "Cache-Control": "no-store" });
  response.end(`<!doctype html><meta charset="utf-8"><title>${escapeHtml(request.url.slice(1))}</title><h1>${escapeHtml(request.url)}</h1>`);
});
const pageCommand = (app, action, args = {}) => app.probe("page.driver", { action, windowId, ...args }, { timeout: 10000 });
const alive = async (app) => (await app.probe("page.driver", { action: "closedPageViews" }, { timeout: 10000 })).alive;

mkdirSync(outputPath);
await new Promise((start, reject) => {
  fixture.once("error", reject);
  fixture.listen(0, "127.0.0.1", start);
});
let app;
try {
  const base = `http://127.0.0.1:${fixture.address().port}`;
  const seed = join(outputPath, "session.json");
  writeFileSync(seed, JSON.stringify(session({ tabs: [{ id: "tab-0", url: `${base}/seed` }] })));
  console.log(execFileSync(ac, ["launch", appPath, "--data", data, "--session", seed, "--onboarded"],
    { timeout: 95000, encoding: "utf8" }).trim());
  app = attach(data);
  await (await app.page(`${base}/seed`, { timeout: 15000 })).close();
  for (let index = 0; index < closes; index++) {
    const before = requests;
    const { id: tabId } = await pageCommand(app, "openTab", { url: `${base}/closing-${index}` });
    if (!tabId) throw new Error("could not open a fixture tab");
    const deadline = Date.now() + 8000;
    while (requests === before && Date.now() < deadline) await sleep(25);
    if (requests === before) throw new Error(`tab ${index} never requested its page`);
    await sleep(150);
    await pageCommand(app, "closeTab", { tabId });
    await sleep(150);
  }
  const deadline = Date.now() + 10000;
  let left = await alive(app);
  while (left > 0 && Date.now() < deadline) {
    await sleep(250);
    left = await alive(app);
  }
  console.log(`closed=${closes} pageViewsAlive=${left}`);
  if (left > 0) throw new Error(`${left} of ${closes} closed tabs' page views are still alive 10 s after closing`);
  console.log("PASS closed tabs' page views deallocate");
} finally {
  fixture.close();
  if (app) console.log(execFileSync(ac, ["quit", data], { timeout: 20000, encoding: "utf8" }).trim());
}
