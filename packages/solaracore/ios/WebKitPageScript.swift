enum WebKitPageScript {
  static let source = #"""
(() => {
  if (window.__solara) return;
  const isTop = window === window.top;
  const frame = Math.random().toString(36).slice(2);
  const post = (kind, data) => {
    try {
      window.webkit.messageHandlers.solara.postMessage({ kind, data: data === undefined ? null : data, frame });
    } catch (e) {}
  };
  let muted = false;
  const mutedByUs = new WeakSet();
  const mediaEvents = ["play", "playing", "pause", "ended", "volumechange", "emptied", "loadedmetadata", "seeked", "ratechange"];
  const detached = new Set();
  const listened = new WeakSet();
  const heard = new WeakSet();
  let candidate = null;
  const audibleSince = new WeakMap();
  const hadAudio = new WeakSet();
  const hasAudio = (m) => {
    if (!m.audioTracks?.length) return hadAudio.has(m) || m.webkitAudioDecodedByteCount > 0;
    return Array.from(m.audioTracks).some(track => track.enabled);
  };
  let lastMedia = null;
  let lastHeard = null;
  let pageActions = [];
  const callActions = ["togglemicrophone", "togglecamera", "hangup"];
  const devices = {};
  let pagePosition = null;
  const allMedia = () => {
    const list = Array.from(document.querySelectorAll("video, audio"));
    for (const m of detached) if (!list.includes(m)) list.push(m);
    return list;
  };
  const playing = (m) => !m.paused && !m.ended;
  const audible = (m) => playing(m) && !m.muted && m.volume > 0;
  const applyMute = (m) => {
    if (muted && !m.muted) {
      m.muted = true;
      mutedByUs.add(m);
    }
  };
  const active = (list) => {
    const present = (m) => (m && list.includes(m) ? m : null);
    return list.find((m) => heard.has(m) && playing(m)) || present(lastHeard) || list.find(playing) || present(lastMedia);
  };
  const sessionState = () => (navigator.mediaSession ? navigator.mediaSession.playbackState : "none");
  const advancePosition = (state) => {
    const playingNow = state === "playing";
    if (playingNow === pagePosition.playing) return;
    const now = Date.now();
    if (pagePosition.playing) pagePosition.position += ((now - pagePosition.at) / 1000) * pagePosition.playbackRate;
    pagePosition.at = now;
    pagePosition.playing = playingNow;
  };
  const positionOf = (m, state) => {
    if (!pagePosition) return isFinite(m.currentTime) ? m.currentTime : 0;
    advancePosition(state);
    const { position, duration, playbackRate, at, playing } = pagePosition;
    const now = position + (playing ? ((Date.now() - at) / 1000) * playbackRate : 0);
    return Math.max(0, duration > 0 ? Math.min(now, duration) : now);
  };
  const movePagePosition = (m, state, to) => {
    if (!pagePosition) return;
    positionOf(m, state);
    pagePosition.position = Math.max(0, pagePosition.duration > 0 ? Math.min(to, pagePosition.duration) : to);
    pagePosition.at = Date.now();
  };
  let queued = false;
  let hiddenDocument = false;
  const report = () => {
    queued = false;
    if (hiddenDocument) return;
    const list = allMedia();
    post("media", { playing: list.some(audible), muted });
    const m = active(list);
    const session = navigator.mediaSession;
    const fromSession = sessionState();
    if ((!m || (m.paused && !m.currentTime && fromSession === "none")) && !callActions.some((a) => pageActions.includes(a))) return post("nowPlaying", null);
    const meta = session && session.metadata;
    const art = meta && meta.artwork && meta.artwork.length ? meta.artwork[meta.artwork.length - 1].src : null;
    const state = fromSession !== "none" ? fromSession : !m ? "none" : playing(m) ? "playing" : "paused";
    const duration = pagePosition && pagePosition.duration > 0 ? pagePosition.duration : m?.duration;
    post("nowPlaying", {
      title: (meta && meta.title) || document.title || "",
      artist: (meta && meta.artist) || "",
      album: (meta && meta.album) || "",
      artwork: art,
      playbackState: state,
      position: m ? positionOf(m, state) : 0,
      duration: isFinite(duration) ? duration : null,
      playbackRate: pagePosition ? pagePosition.playbackRate : m?.playbackRate || 1,
      timestamp: Date.now(),
      hasVideo: m?.tagName === "VIDEO" && m.videoWidth > 0,
      actions: pageActions,
      ...devices,
      silentPreview: !!m?.srcObject && !heard.has(m),
      controllable: !!m && (fromSession !== "none" || !(m.duration > 0 && m.duration <= 5)),
    });
  };
  const schedule = () => {
    if (queued) return;
    queued = true;
    setTimeout(report, 100);
  };
  const listen = (m) => {
    if (listened.has(m)) return;
    listened.add(m);
    for (const type of mediaEvents) m.addEventListener(type, onMedia);
  };
  const track = (m) => {
    listen(m);
    if (detached.has(m)) return;
    if (detached.size >= 8) for (const old of detached) if (!playing(old)) {
      detached.delete(old);
      break;
    }
    detached.add(m);
  };
  const onMedia = (e) => {
    const m = e.target;
    if (!(m instanceof HTMLMediaElement)) return;
    if (!m.isConnected) track(m);
    lastMedia = m;
    if (e.type === "play" || e.type === "playing") {
      applyMute(m);
      listen(m);
    }
    if (e.type === "volumechange") applyMute(m);
    if (candidate?.deref() === m && ["play", "pause", "emptied"].includes(e.type)) candidate = null;
    if (e.type === "emptied" || e.type === "loadedmetadata") hadAudio.delete(m);
    if (e.type === "playing" && hasAudio(m)) hadAudio.add(m);
    if (audible(m)) {
      if (!audibleSince.has(m) || e.type === "play") audibleSince.set(m, performance.timeOrigin + performance.now());
      heard.add(m);
      lastHeard = m;
    } else audibleSince.delete(m);
    schedule();
  };
  for (const type of mediaEvents) document.addEventListener(type, onMedia, true);
  document.addEventListener(
    "solara:media-element",
    (e) => {
      const m = e.relatedTarget;
      if (!(m instanceof HTMLMediaElement)) return;
      track(m);
      schedule();
    },
    true,
  );
  const knownActions = ["play", "pause", "stop", "seekbackward", "seekforward", "seekto", "previoustrack", "nexttrack", "skipad", "enterpictureinpicture", ...callActions];
  document.addEventListener(
    "solara:media-session",
    (e) => {
      let data = null;
      try {
        data = typeof e.detail === "string" && e.detail.length <= 8192 ? JSON.parse(e.detail) : null;
      } catch (error) {}
      if (!data || typeof data !== "object") return;
      pageActions = Array.isArray(data.actions) ? knownActions.filter((a) => data.actions.includes(a)) : [];
      for (const key of ["microphoneActive", "cameraActive"]) {
        if (typeof data[key] === "boolean") devices[key] = data[key];
        else delete devices[key];
      }
      const p = data.position;
      const finite = (n) => typeof n === "number" && isFinite(n);
      if (!p || !finite(p.position) || !finite(p.duration)) pagePosition = null;
      else {
        const sample = finite(p.id) ? p.id : null;
        if (!pagePosition || sample === null || pagePosition.sample !== sample)
          pagePosition = {
            position: Math.max(0, p.position),
            duration: p.duration,
            playbackRate: finite(p.playbackRate) && p.playbackRate ? p.playbackRate : 1,
            at: finite(p.at) ? p.at : Date.now(),
            sample,
            playing: p.playing === true,
          };
      }
      schedule();
    },
    true,
  );
  const captions = typeof createWebKitPiPCaptions === "function"
    ? createWebKitPiPCaptions(location.hostname, captionMode, reportCaptionTrack && ((state) => post(reportCaptionTrack, state)))
    : null;
  const inPiP = (v) => v?.webkitPresentationMode === "picture-in-picture" ||
    (v && !v.webkitPresentationMode && document.pictureInPictureElement === v);
  let owner = null;
  let ownerRequest = "";
  let handoff = null;
  const currentPiP = () => [owner, document.pictureInPictureElement].find(inPiP);
  const bestVideo = (replacement = false, automatic = false) => {
    let best = null;
    for (const v of document.querySelectorAll("video")) {
      if (replacement && handoff.preexisting.has(v)) continue;
      if (!v.videoWidth || v.readyState < 2 || (replacement && !playing(v))) continue;
      if (v.checkVisibility && !v.checkVisibility({ checkOpacity: true, checkVisibilityCSS: true })) continue;
      const rect = v.getBoundingClientRect();
      const width = Math.min(innerWidth, rect.right) - Math.max(0, rect.left);
      const height = Math.min(innerHeight, rect.bottom) - Math.max(0, rect.top);
      if (width <= 0 || height <= 0 || getComputedStyle(v).visibility !== "visible") continue;
      const since = automatic ? audibleSince.get(v) : 0;
      if (automatic && (!since || muted || !audible(v) || !v.playbackRate || width < 100 || height < 100 ||
          !hasAudio(v))) continue;
      const area = width * height;
      const rank = playing(v) ? (audible(v) || mutedByUs.has(v) ? 2 : 1) : 0;
      if (!best || since > best.since || (since === best.since && (rank > best.rank || (rank === best.rank && area > best.area))))
        best = { v, rank, area, since };
    }
    return best;
  };
  const cancelPiP = () => {
    candidate = null;
    if (!handoff) return;
    handoff.observer.disconnect();
    handoff.listeners.abort();
    clearTimeout(handoff.timer);
    handoff = null;
  };
  const cancelled = new WeakMap();
  const openPiP = (v, request = "") => {
    cancelled.delete(v);
    cancelPiP();
    const state = {
      v, request, url: location.href, confirmed: false, emptied: false, switching: false,
      lostAt: 0, listeners: new AbortController(),
      preexisting: new WeakSet(Array.from(document.querySelectorAll("video")).filter(other => other !== v && playing(other))),
    };
    const check = () => {
      if (handoff !== state || !state.confirmed) return;
      if (location.href !== state.url) return cancelPiP();
      if (v.isConnected && !state.emptied) {
        state.lostAt = 0;
        return;
      }
      if (!state.lostAt) state.lostAt = performance.now();
      const elapsed = performance.now() - state.lostAt;
      if (elapsed >= 4000) return cancelPiP();
      clearTimeout(state.timer);
      const next = bestVideo(true)?.v;
      if (next === v && inPiP(v)) {
        state.emptied = false;
        state.lostAt = 0;
        captions?.enter(v);
        return;
      }
      if (next && !state.emptied && inPiP(v) && !state.switching) {
        state.switching = true;
        v.webkitSetPresentationMode("inline");
      }
      if (next && !inPiP(v) && elapsed >= 700 && (state.emptied || document.pictureInPictureElement !== v)) {
        openPiP(next, state.request);
        return;
      }
      state.timer = setTimeout(check, 150);
    };
    state.observer = new MutationObserver(() => {
      if (!v.isConnected && !state.lostAt) check();
    });
    state.observer.observe(document, { childList: true, subtree: true });
    v.addEventListener("emptied", (e) => {
      if (!e.isTrusted || !state.confirmed || !inPiP(v)) return;
      state.emptied = true;
      check();
    }, { signal: state.listeners.signal });
    handoff = state;
    state.timer = setTimeout(() => { if (handoff === state && !state.confirmed) cancelPiP(); }, 3000);
    try {
      if (v.webkitSupportsPresentationMode?.("picture-in-picture")) v.webkitSetPresentationMode("picture-in-picture");
      else if (v.requestPictureInPicture) v.requestPictureInPicture().catch(() => { if (handoff === state) cancelPiP(); });
      else { cancelPiP(); return false; }
      return true;
    } catch {
      cancelPiP();
      return false;
    }
  };
  const pip = (e) => {
    const v = e.target;
    if (!e.isTrusted || !(v instanceof HTMLVideoElement)) return;
    const on = inPiP(v);
    const request = handoff?.v === v ? handoff.request : "";
    if (!on) cancelled.delete(v);
    if (on) {
      if (performance.now() < cancelled.get(v)) {
        v.webkitSetPresentationMode("inline");
        return;
      }
      if (owner === v) return;
      if (owner) captions?.leave(owner);
      owner = v;
      ownerRequest = request;
      if (handoff?.v === v) handoff.confirmed = true;
      else cancelPiP();
      v.addEventListener("leavepictureinpicture", pip);
      v.addEventListener("webkitpresentationmodechanged", pip);
      captions?.enter(v);
    } else {
      if (owner !== v) return;
      owner = null;
      ownerRequest = "";
      if (handoff?.v === v && !handoff.emptied && !handoff.switching) cancelPiP();
      captions?.leave(v);
      v.removeEventListener("leavepictureinpicture", pip);
      v.removeEventListener("webkitpresentationmodechanged", pip);
    }
    post("pip", { active: !!on, request });
  };
  document.addEventListener("enterpictureinpicture", pip, true);
  document.addEventListener("webkitpresentationmodechanged", pip, true);
  addEventListener("pagehide", cancelPiP);
  addEventListener("pagehide", (event) => {
    if (!event.isTrusted) return;
    hiddenDocument = true;
    post("media", { playing: false, muted });
    post("nowPlaying", null);
  });
  addEventListener("pageshow", (event) => {
    if (!event.isTrusted || !event.persisted) return;
    hiddenDocument = false;
    schedule();
  });
  addEventListener("popstate", cancelPiP);
  addEventListener("hashchange", cancelPiP);
  window.navigation?.addEventListener("currententrychange", cancelPiP);

  let hovered = "";
  document.addEventListener(
    "mouseover",
    (e) => {
      const link = e.target && e.target.closest ? e.target.closest("a[href]") : null;
      const href = link ? link.href : "";
      if (href === hovered) return;
      hovered = href;
      post("status", href);
    },
    true,
  );
  document.addEventListener("mouseleave", () => hovered && post("status", (hovered = "")), true);

  const sendIcons = () => {
    if (!isTop) return;
    const links = Array.from(document.querySelectorAll('link[rel~="icon"], link[rel="shortcut icon"], link[rel~="apple-touch-icon"]'));
    const urls = links.map((l) => l.href).filter((h) => /^(https?|data):/.test(h));
    if (!urls.length && /^https?:$/.test(location.protocol)) urls.push(location.origin + "/favicon.ico");
    if (urls.length) post("icons", { urls });
  };
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", sendIcons, { once: true });
  else sendIcons();
  addEventListener("load", sendIcons, { once: true });

  if (isTop) {
    let anchor = 0;
    let sent = null;
    let inputAt = -1e9;
    const noteInput = () => (inputAt = performance.now());
    for (const type of ["wheel", "keydown", "mousedown"]) addEventListener(type, noteInput, { passive: true, capture: true });
    addEventListener(
      "scroll",
      () => {
        const y = window.scrollY;
        let state = null;
        if (y <= 2) state = "top";
        else if (performance.now() - inputAt > 1000) anchor = y;
        else if (y - anchor >= 24 && document.documentElement.scrollHeight - innerHeight >= 120) state = "down";
        else if (anchor - y >= 12) state = "up";
        if (state) anchor = y;
        if (!state || state === sent) return;
        sent = state;
        post("scroll", { state });
      },
      { passive: true },
    );
  }

  window.__solara = {
    mute(on) {
      muted = !!on;
      for (const m of allMedia()) {
        if (muted) applyMute(m);
        else if (mutedByUs.has(m)) {
          m.muted = false;
          mutedByUs.delete(m);
        }
      }
      report();
    },
    media(action, seconds, expected) {
      if (expected && expected !== frame) return;
      if (callActions.includes(action)) {
        if (pageActions.includes(action)) document.dispatchEvent(new CustomEvent("solara:call-press", { detail: action }));
        return;
      }
      const m = active(allMedia());
      const call = (name, details) =>
        pageActions.includes(name) &&
        !document.dispatchEvent(new CustomEvent("solara:media-action", { cancelable: true, detail: JSON.stringify({ action: name, ...details }) }));
      const isPlaying = sessionState() === "playing" || (!!m && playing(m));
      if (action === "play") call("play") || (m && m.play());
      else if (action === "pause") call("pause") || (m && m.pause());
      else if (action === "stop") call("stop") || (m && m.pause());
      else if (action === "toggle") isPlaying ? call("pause") || (m && m.pause()) : call("play") || (m && m.play());
      else if (action === "next") call("nexttrack");
      else if (action === "previous") call("previoustrack");
      else if (action === "seekBy") {
        const handled = seconds >= 0 ? call("seekforward", { seekOffset: seconds }) : call("seekbackward", { seekOffset: -seconds });
        if (!handled && m) {
          const state = isPlaying ? "playing" : "paused";
          const from = pagePosition ? positionOf(m, state) : m.currentTime;
          m.currentTime = Math.max(0, Math.min(m.duration || Infinity, m.currentTime + seconds));
          movePagePosition(m, state, from + seconds);
        }
      } else if (action === "seekTo" && !call("seekto", { seekTime: seconds }) && m) {
        m.currentTime = Math.max(0, seconds);
        movePagePosition(m, isPlaying ? "playing" : "paused", seconds);
      }
      schedule();
      return !!m || pageActions.length > 0;
    },
    cancelDrainedPiP() {
      if (handoff?.confirmed && !currentPiP()) cancelPiP();
    },
    pipActive(expected, request) {
      return (!expected || expected === frame) && (!request || ownerRequest === request) && !!currentPiP();
    },
    pipChoice(automatic = false) {
      if (!automatic) cancelPiP();
      if (currentPiP()) return { frame, active: true };
      const best = bestVideo(false, automatic);
      if (automatic) candidate = best && new WeakRef(best.v);
      return best && { frame, rank: best.rank, area: best.area, since: best.since };
    },
    pictureInPicture(on, expected, request = "", since = 0, pause = false) {
      if (expected && expected !== frame) return false;
      const current = currentPiP();
      if (request && on) {
        if (current || handoff || hiddenDocument || document.fullscreenElement) return false;
        const best = bestVideo(false, true);
        return !!best && best.v === candidate?.deref() && best.since === since && openPiP(best.v, request);
      }
      if (request && handoff?.request !== request && ownerRequest !== request) return false;
      if (!on && handoff?.request && !handoff.confirmed) cancelled.set(handoff.v, performance.now() + 3000);
      cancelPiP();
      if (!on) {
        if (!current) return false;
        if (pause) current.pause();
        if (document.pictureInPictureElement === current) document.exitPictureInPicture().catch(() => {});
        if (inPiP(current)) current.webkitSetPresentationMode("inline");
        return true;
      }
      const best = bestVideo();
      return !!current || (!!best && openPiP(best.v));
    },
    count(text) {
      if (!text || !document.body) return 0;
      const haystack = document.body.innerText.toLowerCase();
      const needle = text.toLowerCase();
      let n = 0;
      for (let at = haystack.indexOf(needle); at >= 0 && n < 1000; at = haystack.indexOf(needle, at + needle.length)) n++;
      return n;
    },
  };
})();
"""#

  static let mediaBridge = #"""
(() => {
  const apply = Reflect.apply;
  const dispatch = EventTarget.prototype.dispatchEvent;
  const listen = EventTarget.prototype.addEventListener;
  const preventDefault = Event.prototype.preventDefault;
  const detailOf = Object.getOwnPropertyDescriptor(CustomEvent.prototype, "detail").get;
  const connected = Object.getOwnPropertyDescriptor(Node.prototype, "isConnected").get;
  const { stringify, parse } = JSON;
  const Custom = CustomEvent;
  const Mouse = MouseEvent;
  const now = Date.now;
  const doc = document;
  const handedOver = new WeakSet();
  const mediaProto = HTMLMediaElement.prototype;
  const play = mediaProto.play;
  mediaProto.play = function () {
    if (!handedOver.has(this) && !apply(connected, this, [])) {
      handedOver.add(this);
      try {
        apply(dispatch, doc, [new Mouse("solara:media-element", { relatedTarget: this })]);
      } catch (e) {}
    }
    return apply(play, this, arguments);
  };

  const session = navigator.mediaSession;
  const proto = session && Object.getPrototypeOf(session);
  if (!proto) return;
  const handlers = new Map();
  const getHandler = Map.prototype.get;
  const isCall = (action) => action === "togglemicrophone" || action === "togglecamera" || action === "hangup";
  const devices = {};
  let position = null;
  let samples = 0;
  const notify = () => {
    try {
      apply(dispatch, doc, [new Custom("solara:media-session", { detail: stringify({ actions: Array.from(handlers.keys()), position, ...devices }) })]);
    } catch (e) {}
  };
  const setActionHandler = proto.setActionHandler;
  if (typeof setActionHandler === "function") {
    proto.setActionHandler = function (action, handler) {
      const name = `${action}`;
      const result = apply(setActionHandler, this, [name, handler]);
      if (typeof handler === "function") handlers.set(name, handler);
      else handlers.delete(name);
      notify();
      return result;
    };
  }
  for (const [name, key] of [["setMicrophoneActive", "microphoneActive"], ["setCameraActive", "cameraActive"]]) {
    const original = proto[name];
    if (typeof original !== "function") continue;
    proto[name] = function (active) {
      const result = apply(original, this, arguments);
      devices[key] = !!active;
      notify();
      return result;
    };
  }
  apply(listen, doc, ["solara:call-press", (event) => {
    const action = apply(detailOf, event, []);
    if (isCall(action)) apply(getHandler, handlers, [action])?.({ action });
  }, true]);
  const setPositionState = proto.setPositionState;
  if (typeof setPositionState === "function") {
    proto.setPositionState = function (state) {
      const result = apply(setPositionState, this, arguments);
      position =
        state && typeof state === "object"
          ? { duration: +state.duration, position: +(state.position || 0), playbackRate: +(state.playbackRate || 1), at: now(), id: ++samples, playing: this.playbackState === "playing" }
          : null;
      notify();
      return result;
    };
  }
  for (const name of ["metadata", "playbackState"]) {
    const d = Object.getOwnPropertyDescriptor(proto, name);
    if (!d || !d.set) continue;
    Object.defineProperty(proto, name, {
      ...d,
      set(value) {
        apply(d.set, this, [value]);
        notify();
      },
    });
  }
  apply(listen, doc, [
    "solara:media-action",
    (e) => {
      let request = null;
      try {
        request = parse(apply(detailOf, e, []));
      } catch (error) {}
      const action = request?.action;
      if (typeof action !== "string" || isCall(action)) return;
      const handler = apply(getHandler, handlers, [action]);
      if (typeof handler !== "function") return;
      apply(preventDefault, e, []);
      const details = { action };
      if (typeof request.seekOffset === "number") details.seekOffset = request.seekOffset;
      if (typeof request.seekTime === "number") details.seekTime = request.seekTime;
      try {
        handler(details);
      } catch (error) {}
    },
    true,
  ]);
})();
"""#
}
