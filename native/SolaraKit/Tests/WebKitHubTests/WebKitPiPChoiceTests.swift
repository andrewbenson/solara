import JavaScriptCore
import Testing

struct WebKitPiPChoiceTests {
  @Test func activeFrameWinsThenPlaybackSoundAndArea() throws {
    let active = try #require(WebKitPiPChoice(["frame": "active", "active": true]))
    let ranked = try [(0, 500.0), (1, 200.0), (2, 50.0), (2, 100.0)].map { rank, area in
      try #require(WebKitPiPChoice(["frame": "frame", "rank": rank, "area": area]))
    }
    #expect((ranked + [active]).reversed().sorted() == ranked + [active])
    #expect(active.active)
    #expect(!ranked[0].active)
    #expect(WebKitPiPChoice(nil) == nil)
    #expect(WebKitPiPChoice(["frame": "empty", "area": 0.0, "rank": 1]) == nil)
  }

  @Test func mostRecentAudibleFrameWinsBeforeArea() throws {
    let old = try #require(WebKitPiPChoice(["frame": "old", "rank": 2, "area": 90000.0, "since": 10.0]))
    let new = try #require(WebKitPiPChoice(["frame": "new", "rank": 2, "area": 10000.0, "since": 11.0]))
    #expect(old < new)
  }

  @Test func automaticEligibilityAndRevalidation() throws {
    let context = try #require(JSContext())
    context.evaluateScript("""
      const window = globalThis, events = {}, videos = [], navigator = {};
      const document = { readyState: "loading", querySelectorAll: () => videos, addEventListener: (type, fn) => events[type] = fn };
      const addEventListener = () => {}, setTimeout = () => {}, getComputedStyle = () => ({ visibility: "visible" });
      const location = { href: "https://example.test/" }, clearTimeout = () => {};
      class AbortController { abort() {} }
      class MutationObserver { observe() {} disconnect() {} }
      let clock = 1;
      const performance = { timeOrigin: 1000, now: () => clock++ }, innerWidth = 900, innerHeight = 600;
      class HTMLMediaElement {
        constructor(size) {
          Object.assign(this, { isConnected: true, readyState: 4, volume: 1, playbackRate: 1, videoWidth: 640,
            muted: false, paused: false, ended: false, disablePictureInPicture: false,
            audioTracks: [{ enabled: true }], size });
          videos.push(this);
          events.play({ target: this, type: "play" });
        }
        addEventListener() {}
        removeEventListener() {}
        webkitSupportsPresentationMode() { return true; }
        webkitSetPresentationMode(mode) { this.webkitPresentationMode = mode; }
        getBoundingClientRect() { return { left: 0, top: 0, right: this.size, bottom: this.size }; }
      }
      """)
    context.evaluateScript(WebKitPageScript.source)
    context.evaluateScript("""
      const HTMLVideoElement = HTMLMediaElement;
      const first = new HTMLMediaElement(300), last = new HTMLMediaElement(100);
      const pick = () => window.__solara.pipChoice(true), choice = pick();
      """)
    try #require(context.exception == nil)
    #expect(context.evaluateScript("choice.area")?.toInt32() == 10000)
    #expect(context.evaluateScript("window.__solara.pipChoice().area")?.toInt32() == 90000)
    context.evaluateScript("last.disablePictureInPicture = true; last.hasAttribute = name => name === 'disablepictureinpicture'; first.disablePictureInPicture = true")
    #expect(context.evaluateScript("pick().area")?.toInt32() == 10000)
    #expect(context.evaluateScript("window.__solara.pipChoice().area")?.toInt32() == 90000)
    for change in ["muted: true", "volume: 0", "paused: true", "ended: true", "size: 99",
                   "audioTracks: []", "audioTracks: [{ enabled: false }]", "readyState: 1"] {
      let result = context.evaluateScript("""
        (() => {
          const saved = { ...last };
          Object.assign(last, { \(change) });
          const fallback = pick()?.area;
          first.paused = true;
          const excluded = !pick();
          const stale = window.__solara.pictureInPicture(true, choice.frame, "request", choice.since);
          first.paused = false;
          Object.assign(last, saved);
          return fallback === 90000 && excluded && stale === false;
        })()
        """)
      #expect(result?.toBool() == true, "\(change)")
      try #require(context.exception == nil)
    }
    let revalidated = context.evaluateScript("""
      (() => {
        const api = window.__solara;
        const before = pick();
        last.paused = true;
        events.pause({ type: "pause", target: last });
        last.paused = false;
        events.play({ type: "play", target: last });
        if (api.pictureInPicture(true, before.frame, "old", before.since) || pick().since <= before.since) return false;
        api.mute(true);
        if (pick() || !last.muted) return false;
        api.mute(false);
        if (last.muted || pick()?.area !== 10000) return false;
        const tracks = last.audioTracks;
        events.playing({ type: "playing", target: last });
        last.audioTracks = [];
        if (pick()?.area !== 10000) return false;
        events.emptied({ type: "emptied", target: last });
        if (pick()?.area !== 90000) return false;
        last.webkitAudioDecodedByteCount = 200;
        if (pick()?.area !== 10000) return false;
        last.audioTracks = [{ enabled: false }];
        if (pick()?.area !== 90000) return false;
        last.audioTracks = tracks;
        const selected = pick();
        last.webkitSetPresentationMode = () => {};
        if (!api.pictureInPicture(true, selected.frame, "cancel", selected.since)) return false;
        api.pictureInPicture(false, null, "cancel");
        delete last.webkitSetPresentationMode;
        clock += 4000;
        last.webkitSetPresentationMode("picture-in-picture");
        events.webkitpresentationmodechanged({ target: last, isTrusted: true });
        if (!api.pipActive()) return false;
        last.webkitSetPresentationMode("inline");
        events.webkitpresentationmodechanged({ target: last, isTrusted: true });
        return !api.pipActive();
      })()
      """)
    try #require(context.exception == nil)
    #expect(revalidated?.toBool() == true)
    let opened = context.evaluateScript("""
      (() => {
        const api = window.__solara, selected = pick();
        const enter = frame => api.pictureInPicture(true, frame, "current", selected.since);
        if (enter("old-page") || !enter(selected.frame)) return false;
        events.webkitpresentationmodechanged({ target: last, isTrusted: true });
        if (api.pictureInPicture(false, null, "old-request") || !api.pipActive()) return false;
        if (!api.pictureInPicture(false, null, "current") || api.pipActive()) return false;
        return !enter(selected.frame);
      })()
      """)
    try #require(context.exception == nil)
    #expect(opened?.toBool() == true)
  }
}
