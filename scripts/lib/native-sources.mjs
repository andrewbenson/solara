import { execFileSync } from "node:child_process";
import { readFileSync, realpathSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "../..");
const read = path => readFileSync(join(root, path), "utf8");

export function checkNative(mac = join(root, "apps/browser/native-macos")) {
  const legacy = read("scripts/verify-pods.sh");
  const tools = read("scripts/lib/sparkle-tools.sh");
  for (const key of ["VERSION", "SHA256"]) {
    const pin = legacy.match(new RegExp(`^SPARKLE_${key}="([^"]+)"`, "m"))?.[1];
    if (!pin || !tools.includes(`\n${key === "VERSION" ? "version" : "sha"}=${pin}\n`)) throw Error("Sparkle pin drift");
  }
  return execFileSync("python3", ["scripts/lib/native-project.py", "--compare", mac], { cwd: root, encoding: "utf8", stdio: "pipe" });
}

if (process.argv[1] && realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  process.stdout.write(checkNative());
}
