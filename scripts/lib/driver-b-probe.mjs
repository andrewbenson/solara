import { sleep } from "./instance.mjs";
import { windowFixture } from "./window-fixture.mjs";

export function driverProbe(app, windowId = "w1") {
  const call = (action, args = {}, options) => app.probe("driver.b", { action, windowId, ...args }, options);
  const mouse = (phase, x, y, count) => call("windowMouse", { phase, x, y, ...(count === undefined ? {} : { count }) });
  const pointer = (x, y) => call("pointer", { x, y });
  return {
    call,
    mouse,
    pointer,
    hit: async (x, y) => (await call("hit", { x, y })).hit,
    state: (options) => app.probe("settings.workspace", { action: "state" }, options),
    switchProfile: (profileId) => app.probe("settings.workspace", { action: "switchProfile", windowId, profileId }),
    window: windowFixture(app, windowId),
    async click(x, y, count = 1) {
      await mouse("down", x, y, count);
      await sleep(30);
      await mouse("up", x, y, count);
      await sleep(60);
    },
    async move(x, y) {
      await pointer(x, y);
      await mouse("moved", x, y);
    },
  };
}
