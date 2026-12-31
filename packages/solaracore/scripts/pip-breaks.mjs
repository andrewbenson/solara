function player() {
  const events = [];
  const videos = [];
  let mutations = 0;
  const observer = new MutationObserver(records => mutations += records.length);
  const types = ["enterpictureinpicture", "leavepictureinpicture", "webkitpresentationmodechanged", "emptied", "playing", "pause"];
  const record = (e) => events.push([e.target.id, e.type, e.currentTarget === document ? "document" : "element", e.target.isConnected, e.target.webkitPresentationMode]);
  for (const type of types) document.addEventListener(type, record, true);
  const add = (id, width = 320) => {
    const v = document.createElement("video");
    v.id = id;
    if (params.has("opted")) {
      v.setAttribute("disablepictureinpicture", "fixture");
      observer.observe(v, { attributeFilter: ["disablepictureinpicture"] });
    }
    v.playsInline = v.muted = v.loop = true;
    v.width = width;
    v.src = "/clip.mp4?" + id;
    for (const type of types) v.addEventListener(type, record);
    videos.push(v);
    document.body.append(v);
    v.play().catch(e => events.push([id, e.name]));
    return v;
  };
  const params = new URLSearchParams(location.search);
  if (params.has("multi")) {
    add("hidden", 800).hidden = true;
    add("preview", 96);
  }
  const show = add("show");
  if (params.has("child")) document.addEventListener("click", () => show.requestPictureInPicture());
  const run = (action) => {
    if (["empty", "detach", "drain"].includes(action)) {
      if (action === "detach") show.remove();
      show.removeAttribute("src");
      show.load();
      if (action !== "drain") add("ad");
    }
    if (action === "close") {
      show.remove();
      show.webkitSetPresentationMode("inline");
      add("ad");
    }
    if (action === "remove" || action === "replace") show.remove();
    if (action === "hide") {
      show.pause();
      show.hidden = true;
    }
    if (action === "replace" || action === "hide" || action === "ad") add("ad");
    if (action === "return") {
      const ad = document.querySelector("#ad");
      ad.remove();
      ad.removeAttribute("src");
      ad.load();
      if (!show.src) show.src = "/clip.mp4?back";
      if (!show.isConnected) document.body.append(show);
      show.hidden = false;
      show.play().catch(e => events.push(["return", e.name]));
    }
    if (action === "source") {
      show.src = "/clip.mp4?changed";
      show.play().catch(e => events.push(["source", e.name]));
    }
    if (action === "move") document.body.appendChild(document.createElement("section")).append(show);
    if (action === "request") show.requestPictureInPicture().then(
      () => document.body.dataset.request = "opened",
      error => document.body.dataset.request = error.name);
    if (action === "fake") show.dispatchEvent(new Event("enterpictureinpicture"));

    return {
      mutations, opted: videos.every(v => v.getAttribute("disablepictureinpicture") === "fixture"),
      events, owner: document.pictureInPictureElement?.id ?? null,
      mode: videos.find(v => v.webkitPresentationMode === "picture-in-picture")?.id ?? null,
      playing: videos.filter(v => v.isConnected && !v.paused && v.videoWidth).map(v => v.id),
    };
  };
  if (parent === window) document.addEventListener("fixture", () => {
    document.body.dataset.result = JSON.stringify(run(document.body.dataset.action));
  });
  else addEventListener("message", e => {
    if (e.source === parent) parent.postMessage(run(e.data), "*");
  });
}

export function breakPage(frame) {
  if (!frame) return `<script>(${player})()</script>`;
  return `<iframe width="480" height="360" allow="autoplay; picture-in-picture" src="${frame}/pip-break?child"></iframe>
    <script>
      const child = document.querySelector("iframe").contentWindow;
      document.addEventListener("fixture", () => child.postMessage(document.body.dataset.action, "*"));
      addEventListener("message", e => {
        if (e.source === child) document.body.dataset.result = JSON.stringify(e.data);
      });
    </script>`;
}

export async function exerciseBreaks({ navigate, reload, clickChild, clickControl, evaluate, enter, leave, away, back, store, until, sleep, log, locked, webkit }) {
  const read = async (action = "read") => evaluate(`
    const d = document.body.dataset;
    delete d.result;
    d.action = ${JSON.stringify(action)};
    document.dispatchEvent(new Event("fixture"));
    let tries = 0;
    function read() {
      if (d.result || ++tries > 40) post("result", d.result || "null");
      else setTimeout(read, 25);
    }
    read();
  `);
  const expect = async (step, id) => {
    let latest;
    await until(step + " PiP " + id, async () => {
      const snapshot = await read();
      if (!snapshot) return false;
      latest = { ...snapshot, app: await store() };
      const active = webkit ? latest.mode : latest.owner;
      return active === id && latest.app === (id ? "video" : null);
    }, 5000).finally(() => log(step, latest));
    return latest;
  };
  const cases = ["remove", "detach", "empty", "replace", "hide", "source", "move", "same", "cross", "multi", "opted"];
  if (webkit) cases.push("close", "timeout", "cancel", "back", "navigate");
  for (const kind of cases) {
    await navigate(kind);
    await until("show playing " + kind, async () => (await read())?.playing.includes("show"), 10000);
    await sleep(350);
    if (webkit) await read("fake");
    await expect(kind + " before", null);
    if (!webkit && kind === "opted") {
      await read("request");
      const result = await until("page request settled", () => evaluate('post("result", JSON.stringify(document.body.dataset.request || null))'), 5000);
      if (result !== "InvalidStateError") throw new Error("page request: " + result);
      await expect("page denied", null);
    }
    if (!webkit && ["same", "cross"].includes(kind)) await clickChild();
    else await enter();
    const unchanged = snapshot => {
      if (kind === "opted" && (!snapshot.opted || snapshot.mutations)) throw new Error(JSON.stringify(snapshot));
    };
    unchanged(await expect(kind + " entered", "show"));
    await sleep(900);
    if (webkit && locked) {
      await leave();
      await expect(kind + " exit started", null);
      continue;
    }
    const swap = ["replace", "same", "cross", "multi", "opted"].includes(kind);
    if (["timeout", "cancel", "back", "navigate"].includes(kind)) {
      if (kind === "back") await away();
      await read("drain");
      await expect(kind + " drained", null);
      if (kind === "timeout") await sleep(4300);
      if (kind === "cancel") await leave();
      if (kind === "back") await back();
      if (kind === "navigate") await navigate("next");
      await read("ad");
      await sleep(1500);
      await expect(kind + " not reopened", null);
      continue;
    }
    if (webkit && kind === "detach") await away();
    await read(swap ? "replace" : kind);
    await sleep(1300);
    const ad = swap || ["detach", "empty"].includes(kind);
    const expected = kind === "close" ? null : webkit && ad ? "ad" : "show";
    const after = await expect(kind + " break", expected);
    unchanged(after);
    if (kind === "remove") {
      await reload();
      await until("reloaded show", async () => (await read())?.playing.includes("show"), 10000);
      await sleep(400);
      await expect(kind + " reload", null);
      await clickControl();
      await expect(kind + " reentry", "show");
    }
    if (kind === "close") {
      await clickControl();
      await expect(kind + " retry", "ad");
    }
    if (ad || kind === "hide") {
      if (!after.playing.includes("ad")) throw new Error(kind + " ad did not play");
      await read("return");
      await sleep(1400);
      const returned = await expect(kind + " return", "show");
      unchanged(returned);
      if (!returned.playing.includes("show")) throw new Error(kind + " show did not resume");
    }
    if (webkit && kind === "detach") {
      await back();
      await sleep(1000);
      await expect("manual handoff survived return", "show");
    }
    await leave();
    await sleep(800);
    await expect(kind + " exit", null);
  }
}
