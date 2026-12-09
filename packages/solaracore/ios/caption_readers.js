const solaraCaptionReader = (() => {
  const captionState = (enabled = false, text = "") => ({ enabled, text });
  const captionText = (lines) => lines.map((line) => line.trim()).filter(Boolean).join("\n");
  const captionVisible = (element) =>
    element.checkVisibility({ opacityProperty: true, visibilityProperty: true });
  const only = (root, selector) => {
    const matches = root.querySelectorAll(selector);
    return matches.length === 1 ? matches[0] : null;
  };
  const readYouTubeCaptions = (player) => {
    const button = only(player, "button.ytp-subtitles-button");
    if (button?.getAttribute("aria-pressed") !== "true" || button.closest(".html5-video-player") !== player) return captionState();
    const container = only(player, ".ytp-caption-window-container");
    if (!container || container.closest(".html5-video-player") !== player) return captionState(true);
    const lines = [...container.querySelectorAll(".caption-visual-line")].map((line) =>
      [...line.querySelectorAll(".ytp-caption-segment")].filter((segment) => segment.closest(".html5-video-player") === player && captionVisible(segment)).map((segment) => segment.innerText).join("")
    );
    return { ...captionState(true, captionText(lines)), language: container.lang };
  };
  const readNetflixCaptions = (player) => {
    const overlay = only(player, ".player-timedtext");
    if (!overlay || overlay.closest(".VideoContainer") !== player || !captionVisible(overlay)) return captionState();
    const lines = [...overlay.querySelectorAll(".player-timedtext-text-container")].filter((line) => line.closest(".VideoContainer") === player && captionVisible(line));
    return { ...captionState(true, captionText(lines.map((line) => line.innerText))), language: overlay.lang };
  };
  const readTrackCaptions = (video, excludedTrack) => {
    const tracks = [...video.textTracks].filter((track) =>
      track !== excludedTrack && track.mode === "showing" && (track.kind === "subtitles" || track.kind === "captions")
    );
    const lines = tracks.flatMap((track) => [...(track.activeCues ?? [])].flatMap((cue) => {
      if (!(cue instanceof VTTCue)) return [];
      const content = cue.getCueAsHTML();
      for (const reading of content.querySelectorAll("rt")) reading.remove();
      return [content.textContent ?? ""];
    }));
    return { ...captionState(tracks.length > 0, captionText(lines)), language: tracks[0]?.language ?? "" };
  };
  const onSite = (host, name) => host === name || host.endsWith("." + name);

  return (video, host) => {
    const youtube = onSite(host, "youtube.com") || onSite(host, "youtube-nocookie.com");
    const netflix = onSite(host, "netflix.com");
    if (!youtube && !netflix) {
      return { player: video, ownsVideo: () => video.isConnected, read: (excluded) => readTrackCaptions(video, excluded) };
    }

    const selector = youtube ? ".html5-video-player" : ".VideoContainer";
    const videoSelector = youtube ? "video.html5-main-video" : "video";
    const player = video.closest(selector);
    const ownsVideo = () => video.isConnected && video.closest(selector) === player && only(player, videoSelector) === video;
    if (!player || !ownsVideo()) return null;
    const read = youtube ? readYouTubeCaptions : readNetflixCaptions;
    return { player, ownsVideo, read: () => read(player) };
  };
})();
