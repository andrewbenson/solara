import assert from "node:assert/strict";
import test from "node:test";
import { waitForScripting } from "./ratchet.mjs";

test("a restored page can precede the scripting delegate", async () => {
  let calls = 0;
  const channel = { async send(action, args, timeout) {
    assert.equal(action, "scriptingReady");
    assert.ok(timeout > 0 && timeout <= 15000);
    if (++calls === 1) throw Error("scriptingReady: native scripting is unavailable");
    return { ready: calls > 2 };
  } };
  await waitForScripting(channel);
  assert.equal(calls, 3);
});

test("a real channel failure immediately fails the ratchet", async () => {
  const failure = Error("instance exited during native command scriptingReady");
  let calls = 0;
  await assert.rejects(waitForScripting({ async send() { calls++; throw failure; } }), error => error === failure);
  assert.equal(calls, 1);
});

test("a missing scripting delegate reaches the deadline", async () => {
  const channel = { async send() { throw Error("scriptingReady: native scripting is unavailable"); } };
  await assert.rejects(waitForScripting(channel, 20), /timed out.*native scripting is unavailable/);
});
