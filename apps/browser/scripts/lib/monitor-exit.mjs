import assert from "node:assert/strict";
import { spawn } from "node:child_process";

export const monitorExit = async (pid, { requireSuccess = true } = {}) => {
  const source = `import json,os,select,sys
queue=select.kqueue()
queue.control([select.kevent(int(sys.argv[1]),filter=select.KQ_FILTER_PROC,flags=select.KQ_EV_ADD|select.KQ_EV_ONESHOT,fflags=select.KQ_NOTE_EXIT|0x04000000)],0,0)
print("READY",flush=True)
events=queue.control(None,1,15)
if not events:
    raise TimeoutError("process did not exit within 15 seconds")
event=events[0]
print(json.dumps({"flags":event.fflags,"raw":event.data,"code":os.waitstatus_to_exitcode(event.data)}),flush=True)
`;
  const helper = spawn("python3", ["-u", "-c", source, String(pid)], { stdio: ["ignore", "pipe", "pipe"], timeout: 18000 });
  let output = "", errors = "";
  const ended = new Promise((resolve) => helper.once("exit", (code, signal) => resolve({ code, signal })));
  await new Promise((resolve, reject) => {
    const timer = setTimeout(() => { helper.kill(); reject(new Error("exit monitor did not register within 3 seconds")); }, 3000);
    const fail = (error) => { clearTimeout(timer); reject(error); };
    helper.once("error", fail);
    helper.once("exit", (code) => { if (!output.includes("READY\n")) fail(new Error(`exit monitor failed (${code}): ${errors}`)); });
    helper.stderr.on("data", (data) => { errors += data; });
    helper.stdout.on("data", (data) => {
      output += data;
      if (output.includes("READY\n")) { clearTimeout(timer); resolve(); }
    });
  });
  return async () => {
    const status = await ended;
    assert.equal(status.code, 0, `exit monitor: ${errors || status.signal}`);
    const exit = JSON.parse(output.trim().split("\n").at(-1));
    assert.ok((exit.flags & 0x04000000) !== 0, "kernel did not provide NOTE_EXITSTATUS");
    if (requireSuccess) {
      assert.equal(exit.raw, 0, "app did not exit with raw wait status 0");
      assert.equal(exit.code, 0, "app did not exit 0");
    }
    return exit;
  };
};
