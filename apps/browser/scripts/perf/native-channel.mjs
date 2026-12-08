import { execFileSync } from "node:child_process";
import { randomUUID } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { sleep } from "../../../../scripts/lib/instance.mjs";

const source = (name) => fileURLToPath(new URL(name, import.meta.url));

export function nativeChannelLibrary(directory) {
  const lib = join(directory, "native-channel.dylib");
  const swift = source("NativeChannel.swift");
  const constructor = source("native-channel-start.c");
  const stamp = [swift, constructor].map((file) => readFileSync(file, "utf8")).join("\n");
  if (existsSync(lib) && existsSync(lib + ".src") && readFileSync(lib + ".src", "utf8") === stamp) return lib;
  mkdirSync(directory, { recursive: true });
  const object = join(directory, "native-channel-start.o");
  execFileSync("clang", ["-c", constructor, "-o", object]);
  execFileSync("swiftc", ["-O", "-emit-library", swift, object, "-o", lib], { stdio: "inherit" });
  execFileSync("codesign", ["--force", "--sign", "-", lib]);
  writeFileSync(lib + ".src", stamp);
  return lib;
}

export class NativeChannel {
  constructor(data, alive) {
    this.alive = alive;
    this.directory = join(data, "native-bench");
    mkdirSync(this.directory, { mode: 0o700 });
  }

  async send(action, args = {}, timeout = 15_000) {
    if (this.pending) throw new Error("native bench commands must run serially");
    this.pending = true;
    const id = randomUUID();
    const end = Date.now() + timeout;
    const temp = join(this.directory, id);
    const reply = join(this.directory, "reply.json");
    try {
      writeFileSync(temp, JSON.stringify({ ...args, id, action, expires: end }), { mode: 0o600, flag: "wx" });
      renameSync(temp, join(this.directory, "request.json"));
      while (Date.now() < end) {
        if (!this.alive()) throw new Error(`instance exited during native command ${action}`);
        let response;
        try {
          response = JSON.parse(readFileSync(reply, "utf8"));
        } catch (error) {
          if (error.code !== "ENOENT") throw error;
        }
        if (response?.id === id) {
          if (response.error) throw new Error(`${action}: ${response.error}`);
          return response.result;
        }
        await sleep(15);
      }
      throw new Error(`native command ${action} timed out`);
    } finally {
      this.pending = false;
      rmSync(temp, { force: true });
    }
  }
}

export async function awaitQuiet(cancelled = () => false) {
  const limit = Number(process.env.BENCH_MAX_LOAD);
  if (!Number.isFinite(limit) || limit <= 0) return;
  const deadline = Date.now() + 20 * 60_000;
  while (!cancelled()) {
    const load = Number(execFileSync("sysctl", ["-n", "vm.loadavg"], { encoding: "utf8" }).trim().split(/\s+/)[1]);
    if (!Number.isFinite(load)) throw new Error("could not read the 1-minute load average");
    if (load < limit) return;
    if (Date.now() >= deadline) throw new Error(`1-minute load ${load} did not fall below ${limit} within 20 minutes`);
    await sleep(30_000);
  }
  throw new Error("the bench is stopping");
}
