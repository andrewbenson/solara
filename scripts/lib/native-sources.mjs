import { execFileSync } from "node:child_process";
import { readFileSync, realpathSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const read = path => readFileSync(join(root, path), "utf8");

export function checkNative(mac = join(root, "apps/browser/macos")) {
  const tools = read("scripts/lib/sparkle-tools.sh");
  if (!tools.includes("\nversion=2.9.6\n") || !tools.includes("\nsha=52bf9e88cdd972fc0c81501377a880e90d47031bd8ca5462488f843e2609e192\n")) throw Error("Sparkle pin drift");
  return execFileSync("python3", ["scripts/lib/native-project.py", "--compare", mac], { cwd: root, encoding: "utf8", stdio: "pipe" });
}

if (process.argv[1] && realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  process.stdout.write(checkNative());
}
