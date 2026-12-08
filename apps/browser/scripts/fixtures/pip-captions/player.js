const video = document.querySelector("video");
const cue = document.querySelector("[data-cue]");
const track = video.querySelector("track");
const youtubeCC = document.querySelector("#movie_player .ytp-subtitles-button");
const netflixCC = document.querySelector(".player-timedtext");
const alternateTrack = video.addTextTrack("captions", "Inactive");
alternateTrack.addCue(new VTTCue(0, 20, "Inactive track cue"));
alternateTrack.mode = "hidden";

function updateCaption() {
  if (!cue) return;
  const time = video.currentTime;
  cue.textContent = time >= 0.1 && time < 1.15 ? "First & ready" : time >= 1.85 && time < 3.2 ? "Second cue" : "";
}

video.addEventListener("timeupdate", updateCaption);
video.addEventListener("seeked", updateCaption);
window.enableCaptions = (enabled) => {
  if (track) track.track.mode = enabled ? "showing" : "disabled";
  if (youtubeCC) youtubeCC.setAttribute("aria-pressed", String(enabled));
  if (netflixCC) netflixCC.hidden = !enabled;
  updateCaption();
};
window.changeCaptionMarkup = () => {
  if (track) track.remove();
  if (cue) {
    const container = cue.closest(".ytp-caption-window-container, .player-timedtext-text-container");
    container.className = "changed-by-site";
    cue.textContent = "Unknown markup";
  }
};
