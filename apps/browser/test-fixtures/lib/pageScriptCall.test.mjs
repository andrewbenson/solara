import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { runInNewContext } from "node:vm";

const read = (name) => readFileSync(new URL("../../../../packages/solaracore/ios/" + name, import.meta.url), "utf8");
const chromium = read("page_script.js");
const webkit = [...read("WebKitPageScript.swift").matchAll(/#"""([\s\S]*?)"""#/g)].map((m) => m[1]);

function fixture(engine) {
  const reports = [], pending = [];
  class Session {
    playbackState = "none";
    setActionHandler(name) { if (name === "unsupported") throw new Error("unsupported"); }
    setMicrophoneActive(value) { if (value === null) throw new Error("invalid"); return this; }
    setCameraActive() {}
  }
  class Node extends EventTarget { get isConnected() { return true; } }
  class Element extends Node {
    hasAttribute(name) { return name === "disablepictureinpicture" && this.opted === true; }
  }
  class HTMLMediaElement extends Element { play() {} }
  class HTMLVideoElement extends HTMLMediaElement {
    async requestPictureInPicture() { return this; }
  }
  const request = HTMLVideoElement.prototype.requestPictureInPicture;
  const session = new Session();
  class Document extends Node {
    ended = [];
    get pictureInPictureElement() { return this.owner ?? null; }
    async exitPictureInPicture() { this.owner = null; }
    addEventListener(type, handler, options) {
      if (type === "ended") this.ended.push(handler);
      super.addEventListener(type, handler, options);
    }
  }
  const document = Object.assign(new Document(), { title: "", readyState: "loading", querySelectorAll: () => [] });
  const window = { webkit: { messageHandlers: { solara: { postMessage: (message) => reports.push(message) } } } };
  const context = {
    window, document, navigator: { mediaSession: session }, location: { protocol: "https:" },
    setTimeout: (fn) => pending.push(fn), addEventListener() {}, TextEncoder, HTMLMediaElement,
    Node, Document, Element, HTMLVideoElement, DOMException, EventTarget, Event, MouseEvent: Event, CustomEvent,
    post: (kind, json) => reports.push({ kind, data: JSON.parse(json) }),
  };
  let press;
  if (engine === "Chromium") {
    const end = chromium.indexOf("  const seekablePiPDuration =");
    assert.ok(end > 0);
    press = runInNewContext(chromium.slice(0, end) + "return handlers.media; })(post)", context);
  } else {
    assert.equal(webkit.length, 2);
    for (const source of webkit) runInNewContext(source, context);
    press = ({ action }) => window.__solara.media(action);
  }
  return {
    session, document, press, HTMLVideoElement, request,
    end(target, isTrusted = true) {
      for (const handler of document.ended) handler({ type: "ended", target, isTrusted });
    },
    report() {
      while (pending.length) pending.shift()();
      return reports.findLast((r) => r.kind === "nowPlaying")?.data;
    },
  };
}

for (const engine of ["Chromium", "WebKit"]) {
  test(engine + " leaves end-of-video behavior to the engine", () => {
    const { document, HTMLVideoElement, report, end } = fixture(engine);
    const video = new HTMLVideoElement(), next = new HTMLVideoElement();
    video.ended = next.ended = true;
    document.owner = video;
    end(next);
    end(video, false);
    report();
    assert.equal(document.owner, video);
    end(video);
    document.owner = next;
    report();
    assert.equal(document.owner, next);
    end(next);
    next.ended = false;
    report();
    assert.equal(document.owner, next);
    next.ended = true;
    end(next);
    report();
    assert.equal(document.owner, next);
  });

  test(engine + " records the same action name the platform accepted", () => {
    const { session, report, press } = fixture(engine);
    let conversions = 0;
    const calls = [];
    session.setActionHandler({ toString: () => ++conversions === 1 ? "togglecamera" : "hangup" }, ({ action }) => calls.push(action));
    assert.equal(conversions, 1);
    assert.deepEqual([...report().actions], ["togglecamera"]);
    press({ action: "hangup" });
    assert.deepEqual(calls, []);
    press({ action: "togglecamera" });
    assert.deepEqual(calls, ["togglecamera"]);
  });

  test(engine + " reports device changes without an element and dispatches only registered presses", () => {
    const { session, document, press, report } = fixture(engine);
    const log = [];
    const actions = ["togglemicrophone", "togglecamera", "hangup"];
    for (const name of actions) session.setActionHandler(name, (detail) => log.push(detail.action));
    assert.throws(() => session.setActionHandler("unsupported", () => {}));
    assert.equal(session.setMicrophoneActive(true), session);
    session.setCameraActive(false);
    assert.deepEqual([...report().actions], actions);
    assert.equal(report().playbackState, "none");
    assert.equal(report().microphoneActive, true);
    assert.equal(report().cameraActive, false);
    assert.throws(() => session.setMicrophoneActive(null));
    session.setCameraActive(true);
    assert.equal(report().microphoneActive, true);
    assert.equal(report().cameraActive, true);
    document.dispatchEvent(new CustomEvent("solara:media-action", { detail: '{"action":"hangup"}' }));
    assert.deepEqual(log, []);
    for (const action of actions) press({ action });
    assert.deepEqual(log, actions);
    session.setMicrophoneActive(false);
    assert.equal(report().microphoneActive, false);
    for (const action of actions) session.setActionHandler(action, null);
    assert.equal(report(), null);
    press({ action: "hangup" });
    assert.deepEqual(log, actions);
  });
}

test("WebKit leaves the native page PiP method and its promise alone", async () => {
  const { HTMLVideoElement, request } = fixture("WebKit");
  assert.equal(HTMLVideoElement.prototype.requestPictureInPicture, request);
  class Player extends HTMLVideoElement {}
  const video = new Player();
  video.opted = true;
  video.disablePictureInPicture = true;
  assert.equal(await video.requestPictureInPicture(), video);
  assert.equal(video.opted, true);
  assert.equal(video.disablePictureInPicture, true);
});
