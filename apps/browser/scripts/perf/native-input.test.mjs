import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { exercisePage } from "./native-input.mjs";
import { microCounts } from "./ratchet.mjs";

test("core-only samples cover every active micro ceiling", () => {
  const { micro } = JSON.parse(readFileSync(new URL("./ratchet.json", import.meta.url)));
  const counts = microCounts();
  assert.deepEqual(Object.keys(counts).sort(), Object.keys(micro).filter((key) => key.startsWith("suggest.")).sort());
  for (const [key, count] of Object.entries(counts)) assert.ok(count > 0 && count <= micro[key], key);
});

test("page input checks typed text and scrolling and closes the CDP client", async () => {
  const url = "http://127.0.0.1:8000/test";
  let value = "", closed = 0, scrolled = false;
  const instance = {
    async page(matches) {
      assert.ok(matches({ url }));
      return {
        async send(name, args) {
          if (name === "Input.insertText") value += args.text;
          else {
            assert.equal(name, "Input.dispatchMouseEvent");
            assert.equal(args.type, "mouseWheel");
            scrolled = args.deltaY > 0;
          }
        },
        async eval(code) { return code.includes(".value") ? value : scrolled; },
        close() { closed++; },
      };
    },
  };
  await assert.rejects(exercisePage(instance, "https://outside.example/"), /loopback/);
  const times = await exercisePage(instance, url);
  assert.ok(times.typingMs >= 0 && times.scrollMs >= 0 && scrolled);
  assert.equal(value, "solara fixture");
  await assert.rejects(exercisePage(instance, url), /typing failed/);
  assert.equal(closed, 2);
});
