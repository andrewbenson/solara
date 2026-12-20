import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { test } from "node:test";
import { runInNewContext } from "node:vm";

const read = (path) => readFileSync(new URL("../../../../" + path, import.meta.url), "utf8");
const ui = (path) => read("native/SolaraKit/Sources/SolaraUI/" + path + ".swift");
const runner = ui("Services/TabSleepRunner");
const issuer = ui("TabPool/PageIssuer");
const host = read("packages/settings/ios/TabPool/TabPoolHost.swift");
const native = read("packages/store/ios/NativeTabSleep.swift");
const view = read("packages/solaracore/ios/SolaraCoreWebView.mm");
const command = ui("Services/EngineCommand").split("private static func unsavedWorkProbe")[1];
const probe = command.split('return """')[1].split('"""')[0]
  .replace("\\(fields)", command.split('let fields = forSleep ? """')[1].split('"""')[0])
  .replace("\\(editable)", command.split('let editable = forSleep ? "')[1].split('"')[0])
  .replace("\\(check)", command.split('let check = forSleep ? """')[1].split('"""')[0]);
const frame = (fields = [], ...frames) => ({ frames, document: { querySelectorAll: () => fields } });
const work = (window) => {
  let result;
  runInNewContext(probe, { window, post: (_, value) => { result = JSON.parse(value); } }, { timeout: 500 });
  return result;
};

test("nested drafts, cleared defaults, disabled files and beforeunload", () => {
  const fields = [];
  const child = frame(fields);
  const root = frame([], frame([], child));
  assert.equal(work(root), false);
  for (const field of [
    { type: "textarea", value: "draft", defaultValue: "" },
    { type: "text", value: "", defaultValue: "original" },
    { type: "file", disabled: true, files: [{}] },
  ]) {
    fields[0] = field;
    assert.equal(work(root), true);
  }
  fields.length = 0;
  child.onbeforeunload = () => {};
  assert.equal(work(root), true);
});

test("frame limits protect the tab and only cross-origin access errors are skipped", () => {
  const opaque = { get document() { throw { name: "SecurityError" }; }, frames: [] };
  assert.equal(work(frame([], opaque)), false);
  opaque.frames.push(frame([{ type: "text", value: "draft", defaultValue: "" }]));
  assert.equal(work(frame([], opaque)), true);
  assert.equal(work(frame([], { get document() { throw new Error(); } })), true);
  let root = frame([], ...Array.from({ length: 254 }, () => frame()));
  assert.equal(work(root), false);
  root.frames.push(frame());
  assert.equal(work(root), true);
  root = frame();
  for (let i = 0; i < 16; i++) root = frame([], root);
  assert.equal(work(root), true);
});

test("paused controls cannot hide another stream or suppress its stop report", () => {
  const source = read("packages/solaracore/ios/page_script.js");
  const reports = [];
  const audio = { paused: true, duration: 42 }, video = { paused: false, muted: true };
  const report = runInNewContext(source.slice(source.indexOf("const isPlaying ="), source.indexOf("const onMediaEvent =")) + "\nreportNowPlaying", {
    active: audio, heard: new WeakSet([audio]), tracked: new WeakSet(), document: { querySelectorAll: () => [video, audio] },
    session: { playbackState: "paused" }, positionState: null, frame: "main", actions: new Map(),
    TextEncoder, addEventListener() {}, later: (f) => f, serialize: JSON.stringify, send: (_, value) => reports.push(value), post: (_, json) => reports.push(JSON.parse(json)),
  });
  report();
  video.paused = true;
  report();
  assert.deepEqual(reports.filter((r) => r.playbackState).map((r) => [r.playbackState, r.anyPlaying]), [["paused", true], ["paused", false]]);
  assert.match(view, /for \(NSDictionary \*report in frames\.allValues\)[\s\S]*?@"anyPlaying" : @\(anyPlaying\)/);
});

test("native freeze is disabled before CPU sampling", () => {
  assert.match(native, /private func sweep\(\) \{\s*guard ReactNativeLaunch\.startsThisLaunch/);
  assert.match(runner, /func canFreeze[^}]+guard ReactNativeLaunch\.startsThisLaunch/);
});

test("holder drop paths and external transfers propagate incomplete replay", () => {
  for (const limit of ["containsObject:kind", "kHeldPageStateEntries", "kHeldPageStateBytes", "kHeldPageStateTotalBytes", "_calls.count >= 2000", "!mediaFrame"]) {
    assert.ok(view.split("\n").some((line) => line.includes(limit) && line.includes("_replayIncomplete = YES")), limit);
  }
  assert.ok(view.includes("replayComplete:[launch replayCompleteForTab:tab]"));
  assert.ok(host.includes('payload["replayComplete"] as? Bool == true'));
  assert.ok(issuer.includes('payload["replayed"]?.bool == false'));
});

test("pooled gate distinguishes conversion loss, consumed reports and rejection", () => {
  assert.match(host, /switch issuer\.pooledEvent[\s\S]*?case \.consumed: return true\s*case \.failed: return false/);
  const gate = issuer.split("static let protectionEvents")[1].split("public func noteDelivery")[0];
  for (const event of ["onNavigationChange", "onMedia", "onDocumentCommitted", "onDiscarded", "onMediaAccess", "onNowPlaying", "onPictureInPicture"]) {
    assert.ok(gate.includes('"' + event + '"'), event);
  }
  assert.match(gate, /protectionHistoryLost = true\s*binding\.documentRevision &\+= 1/);
});

test("automatic sweep checks grace and caps attempts before async probes", () => {
  assert.match(runner, /automaticAfter = .*300_000/);
  assert.match(runner, /func sweep\(\)[^{]+\{\s*guard launchGraceRemaining == 0/);
  assert.match(runner, /while attempted.count < policy.perSweep[\s\S]*attempted.insert\(id\)[\s\S]*await discard/);
});

test("sleep uses a cached engine download list with no progress deadline", () => {
  assert.ok(native.includes('SolaraCoreServices.call("ac_downloads_list"'));
  assert.match(runner, /if downloads\.clear\[profile\] == nil .*await downloadsClear\(profile\)/);
  const check = runner.split("static func downloadsAreClear")[1].split("public func canFreeze")[0];
  assert.match(check, /case "downloading": return row\["paused"\]/);
  assert.doesNotMatch(check, /startTime|received|speed/);
});

const script = read("packages/solaracore/ios/page_script.js");
function reporter(metadata, send, events = {}, actions = new Map()) {
  const video = { paused: false, muted: true };
  const report = runInNewContext(script.slice(script.indexOf("const isPlaying ="), script.indexOf("const onMediaEvent =")) + "\nreportNowPlaying", {
    active: video, heard: new WeakSet(), tracked: new WeakSet(), document: { querySelectorAll: () => [video] },
    session: { playbackState: "none", metadata }, positionState: null, frame: "child", actions,
    later: (f) => f, serialize: JSON.stringify, send, post: (kind, json) => send(kind, JSON.parse(json)), URL, TextEncoder, addEventListener(name, fn) { events[name] = fn; }, location: { href: "https://example.org/" },
  });
  return { report, video };
}

test("activity precedes byte-bounded metadata and normal covers survive", () => {
  const huge = "🎶".repeat(350000);
  const messages = [];
  const { report } = reporter({ title: huge, album: huge, artist: huge, artwork: [
    { src: "data:image/png;base64," + "a".repeat(1400000), sizes: "512x512" }, { src: "/cover.jpg", sizes: "128x128" },
  ] }, (kind, data) => messages.push({ kind, data }));
  report();
  assert.equal(messages[0].kind, "anyPlaying");
  assert.equal(messages[0].data.anyPlaying, true);
  assert.ok(JSON.stringify(messages[0]).length < 128);
  const full = messages[1].data;
  for (const key of ["title", "artist", "album"]) {
    assert.ok(Buffer.byteLength(full[key]) <= 1024);
    assert.ok(full[key].endsWith("🎶"));
  }
  assert.equal(full.artwork, "https://example.org/cover.jpg");
  assert.ok(Buffer.byteLength(JSON.stringify(full)) < 16384);
});

test("failed sends retry and a throwing metadata getter cannot mask playback", () => {
  const sent = [];
  const md = { get title() { throw Error("metadata"); } };
  const { report } = reporter(md, (kind) => {
    sent.push(kind);
    if (sent.length === 1 || sent.length === 3) throw Error("transport");
  });
  assert.throws(report);
  assert.throws(report);
  delete md.title;
  assert.throws(report);
  report();
  report();
  assert.deepEqual(sent, ["anyPlaying", "anyPlaying", "nowPlaying", "nowPlaying"]);
});

test("only a new primary document can acknowledge a live commit", () => {
  const hello = script.match(/send\("hello", .*?\);/)[0];
  for (const [prerendering, activationStart, fresh] of [[true, 0, false], [false, 1, false], [false, undefined, false], [false, 0, true]]) {
    runInNewContext(hello, { isTop: true, document: { prerendering }, location: { href: "https://example.org/" },
      performance: { getEntriesByType: () => [{ activationStart }] }, send: (_, data) => assert.equal(data.fresh, fresh) });
  }
  assert.match(view, /main && !_replayingLaunch .*@"fresh"/);
  assert.match(issuer, /binding.freshDocumentRevision == binding.documentRevision/);
});

test("hidden frames stay retired until a trusted cached return republishes activity", () => {
  const events = {}, messages = [];
  const { report, video } = reporter({}, (kind, data) => messages.push([kind, data?.anyPlaying]), events);
  report();
  events.pagehide({ isTrusted: true });
  video.paused = true;
  report();
  events.pageshow({ isTrusted: false, persisted: true });
  assert.equal(messages.length, 2);
  video.paused = false;
  events.pageshow({ isTrusted: true, persisted: true });
  assert.deepEqual(messages, [["anyPlaying", true], ["nowPlaying", true], ["anyPlaying", true], ["nowPlaying", true]]);
});

test("oversize reports and explicit send failures leave deduplication retryable", () => {
  const messages = [];
  const actions = new Map([["a".repeat(1400000), true]]);
  const { report } = reporter({}, (kind) => { messages.push(kind); return messages.length !== 2; }, {}, actions);
  report();
  assert.deepEqual(messages, ["anyPlaying"]);
  actions.clear();
  report();
  report();
  report();
  assert.deepEqual(messages, ["anyPlaying", "nowPlaying", "nowPlaying"]);
});

test("retiring and replacing frames recomputes playback", () => {
  for (const kind of ["hello", "peekGone"]) {
    assert.ok(view.split('else if ([kind isEqualToString:@"' + kind + '"]) {').at(-1).split("} else if")[0].includes("retireMediaFrame:frameId"));
  }
  assert.match(view, /retireMediaFrame:\(NSString \*\)frameId[^}]+removeObjectForKey:frameId[^}]+publishNowPlaying/);
});

test("final discard checks live downloads for the target profile after work", () => {
  assert.match(runner, /work == .bool\(false\)[\s\S]*?await downloadsClear\(profile\)[\s\S]*?\.sleepIfEligible/);
  assert.doesNotMatch(runner, /store.downloadRevision ==/);
});

test("command checks reuse ranking and establish only captured registrations", () => {
  assert.doesNotMatch(runner, /candidateIDs\(\).contains|pages.descriptors.first/);
  assert.match(issuer, /capture\(\).compactMap[^}]*\}[\s\S]{0,100}ensurePageEstablished\(binding\)/);
});
