import AppKit
import Testing
import WebKit

@Suite(.serialized) @MainActor struct WebKitPiPCaptionsTests {
  private let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../../../..").standardizedFileURL

  private func run(host: String, mode: String = "showing", fixture: String, checks: String) async throws -> [String] {
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: configuration)
    let source = repo.appendingPathComponent("packages/solaracore/ios")
    let readers = try String(contentsOf: source.appendingPathComponent("caption_readers.js"), encoding: .utf8)
    let mirror = try String(contentsOf: source.appendingPathComponent("webkit_pip_captions.js"), encoding: .utf8)
    view.loadHTMLString(fixture, baseURL: nil)
    let deadline = ContinuousClock.now + .seconds(5)
    while view.isLoading && ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(20))
    }
    try #require(!view.isLoading)

    let result = try await view.callAsyncJavaScript("""
      \(readers)
      \(mirror)
      const reports = [];
      const captions = createWebKitPiPCaptions(host, mode, (report) => reports.push(report));
      const video = document.querySelector("video");
      const settled = () => new Promise((resolve) => queueMicrotask(resolve));
      const text = (track) => Array.from(track?.cues ?? [], (cue) => cue.getCueAsHTML().textContent).join("|");
      \(checks)
      """, arguments: ["host": host, "mode": mode],
      in: nil, contentWorld: WebKitHub.world)
    return try #require(result as? [String])
  }

  @Test func netflixMirrorsLiveTextAndIgnoresDecoys() async throws {
    let results = try await run(host: "www.netflix.com", fixture: """
      <div class="VideoContainer">
        <video muted></video>
        <div class="player-timedtext"><div class="player-timedtext-text-container">First &lt;line&gt; &amp; text</div></div>
      </div>
      <div class="VideoContainer">
        <video id="decoy"></video>
        <div class="player-timedtext"><div class="player-timedtext-text-container">Decoy text</div></div>
      </div>
      """, checks: """
      captions.enter(video);
      captions.enter(video);
      await settled();
      const track = video.textTracks[0];
      const initial = [track?.mode, String(video.textTracks.length), text(track), String(track?.cues?.[0]?.startTime), String(document.adoptedStyleSheets[0]?.cssRules.length)];
      captions.leave(document.querySelector("#decoy"));
      const overlay = video.parentElement.querySelector(".player-timedtext");
      overlay.firstElementChild.textContent = "Second line";
      await settled();
      initial.push(text(track));
      overlay.hidden = true;
      await settled();
      initial.push(String(track?.cues?.length));
      captions.leave(video);
      return [...initial, String(video.textTracks.length), String(document.adoptedStyleSheets.length), String(reports.at(-1).cueCount), reports.at(-1).reason];
      """)
    #expect(results == ["showing", "1", "First <line> & text", "0", "1", "Second line", "0", "0", "0", "0", "leave"])
  }

  @Test func youtubeHiddenModeFollowsCCAndCleansUpOnReplacementAndNavigation() async throws {
    let results = try await run(host: "www.youtube.com", mode: "hidden", fixture: """
      <div class="html5-video-player">
        <video class="html5-main-video" muted></video>
        <video id="decoy"></video>
        <button class="ytp-subtitles-button" aria-pressed="true">CC</button>
        <div class="ytp-caption-window-container"><span class="caption-visual-line"><span class="ytp-caption-segment">YouTube</span></span></div>
      </div>
      """, checks: """
      const result = [];
      const decoy = document.querySelector("#decoy");
      captions.enter(decoy);
      result.push(String(decoy.textTracks.length));
      captions.enter(video);
      const track = video.textTracks[0];
      result.push(track?.mode, text(track));
      const button = document.querySelector("button");
      button.setAttribute("aria-pressed", "false");
      await settled();
      result.push(text(track));
      button.setAttribute("aria-pressed", "true");
      await settled();
      result.push(text(track));
      const replacement = video.cloneNode(false);
      video.before(replacement);
      await settled();
      result.push(String(video.textTracks.length), reports.at(-1).reason);
      replacement.remove();
      captions.enter(video);
      dispatchEvent(new Event("pagehide"));
      result.push(String(video.textTracks.length), reports.at(-1).reason);
      return result;
      """)
    #expect(results == ["0", "hidden", "YouTube", "", "YouTube", "0", "player", "0", "navigation"])
  }

  @Test func aLateLeaveCannotRemoveTheReplacementMirror() async throws {
    let results = try await run(host: "www.netflix.com", fixture: """
      <div class="VideoContainer">
        <video muted></video>
        <div class="player-timedtext"><div class="player-timedtext-text-container">Show</div></div>
      </div>
      """, checks: """
      captions.enter(video);
      const ad = video.cloneNode(false);
      video.replaceWith(ad);
      document.querySelector(".player-timedtext-text-container").textContent = "Ad";
      captions.enter(ad);
      captions.leave(video);
      await settled();
      const result = [String(video.textTracks.length), text(ad.textTracks[0])];
      ad.replaceWith(video);
      document.querySelector(".player-timedtext-text-container").textContent = "Show";
      captions.enter(video);
      captions.leave(ad);
      await settled();
      return [...result, String(ad.textTracks.length), text(video.textTracks[0])];
      """)
    #expect(results == ["0", "Ad", "0", "Show"])
  }

  @Test func nativeTrackIsReadWithoutReadingTheMirror() async throws {
    let results = try await run(host: "fixture.test", fixture: "<video muted></video>", checks: """
      const source = video.addTextTrack("captions", "English", "en");
      source.mode = "showing";
      source.addCue(new VTTCue(0, 30, "<ruby>Caption<rt>reading</rt></ruby>"));
      Object.defineProperty(source, "activeCues", { get: () => source.cues });
      captions.enter(video);
      await settled();
      const track = Array.from(video.textTracks).find((track) => track.label === "Solara");
      const result = [track?.language, text(track)];
      source.mode = "disabled";
      video.dispatchEvent(new Event("timeupdate"));
      result.push(text(track));
      captions.leave(video);
      return [...result, String(video.textTracks.length), video.textTracks[0].label];
      """)
    #expect(results == ["en", "Caption", "", "1", "English"])
  }
}
