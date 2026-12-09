const createWebKitPiPCaptions = (host, mode, report) => {
  let session = null;

  const publish = (state, reason) => {
    if (!report) return;
    const { track, text } = state;
    const snapshot = {
      mode: track.mode,
      cueCount: track.cues?.length ?? 0,
      activeCueCount: track.activeCues?.length ?? 0,
      currentCue: text,
      reason,
    };
    const serialized = JSON.stringify(snapshot);
    if (state.lastReport === serialized) return;
    state.lastReport = serialized;
    report(snapshot);
  };

  const clear = (state) => {
    if (state.cue?.track === state.track) state.track.removeCue(state.cue);
    state.cue = null;
    state.text = "";
  };

  const stop = (reason) => {
    const state = session;
    if (!state) return;
    session = null;
    state.listeners.abort();
    state.observer.disconnect();
    clearInterval(state.timer);
    clear(state);
    state.track.mode = "disabled";
    state.element.remove();
    if (state.sheet) document.adoptedStyleSheets = document.adoptedStyleSheets.filter((sheet) => sheet !== state.sheet);
    publish(state, reason);
  };

  const update = () => {
    const state = session;
    if (!state) return;
    const { video, reader, track } = state;
    if (location.href !== state.url) return stop("navigation");
    if (!reader.ownsVideo() || state.element.parentNode !== video) return stop("player");

    const caption = reader.read(track);
    const text = caption.enabled && !video.seeking && !video.ended ? caption.text.slice(0, 2048) : "";
    if (track.mode !== mode) track.mode = mode;
    if (text !== state.text || (state.cue && state.cue.track !== track)) {
      clear(state);
      if (text) {
        const escaped = text.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;");
        const time = video.currentTime;
        state.cue = new VTTCue(time, time + 86400, "<c.solara-pip-caption>" + escaped + "</c>");
        track.addCue(state.cue);
        state.text = text;
      }
    }
    publish(state, "mirror");
  };

  addEventListener("pagehide", () => stop("navigation"));
  addEventListener("popstate", update);
  addEventListener("hashchange", update);
  window.navigation?.addEventListener("currententrychange", update);

  return {
    enter(video) {
      if (!(video instanceof HTMLVideoElement) || !video.isConnected || session?.video === video) return;
      stop("player");
      const reader = solaraCaptionReader(video, host);
      if (!reader) {
        report?.({ mode: "disabled", cueCount: 0, activeCueCount: 0, currentCue: "", reason: "unrecognized-player" });
        return;
      }
      const element = document.createElement("track");
      element.kind = "subtitles";
      element.label = "Solara";
      element.srclang = reader.read().language || "und";
      const sheet = mode === "showing" ? new CSSStyleSheet() : null;
      if (sheet) {
        sheet.replaceSync("video::cue(.solara-pip-caption) { opacity: 0 !important; }");
        document.adoptedStyleSheets = [...document.adoptedStyleSheets, sheet];
      }
      video.append(element);
      const { track } = element;
      const listeners = new AbortController();
      const options = { signal: listeners.signal };
      const observer = new MutationObserver((changes) => {
        if (!video.isConnected || changes.some(({ target }) => reader.player.contains(target))) update();
      });
      observer.observe(document.documentElement, {
        childList: true,
        subtree: true,
        characterData: true,
        attributes: true,
        attributeFilter: ["aria-pressed", "hidden", "class", "style"],
      });
      session = { video, reader, element, track, sheet, listeners, observer, url: location.href, cue: null, text: "" };
      for (const event of ["timeupdate", "seeking", "seeked", "ended"]) video.addEventListener(event, update, options);
      video.addEventListener("emptied", () => stop("player"), options);
      video.textTracks.addEventListener("change", update, options);
      if (report) track.addEventListener("cuechange", update, options);
      session.timer = setInterval(update, 250);
      update();
    },
    leave(video) {
      if (session?.video === video) stop("leave");
    },
  };
};
