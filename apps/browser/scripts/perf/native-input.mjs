import { setTimeout as sleep } from "node:timers/promises";

export async function exercisePage(instance, url) {
  if (new URL(url).hostname !== "127.0.0.1") throw new Error("Expected a loopback fixture");
  const page = await instance.page((target) => target.url === url);
  try {
    await page.eval(`(() => {
      document.body.style.height = "16000px";
      document.body.style.overflow = "auto";
      document.documentElement.style.overflow = "auto";
      const field = document.createElement("input");
      field.id = "native-bench-input";
      document.body.prepend(field);
      field.focus();
      scrollTo(0, 0);
      return true;
    })()`);
    const start = performance.now();
    const value = "solara fixture";
    for (const text of value) await page.send("Input.insertText", { text });
    if (await page.eval('document.getElementById("native-bench-input").value') !== value) throw new Error("Page typing failed");
    const wheel = performance.now();
    await page.send("Input.dispatchMouseEvent", { type: "mouseWheel", x: 110, y: 120, deltaX: 0, deltaY: 480 });
    while (performance.now() - wheel < 5000) {
      if (await page.eval("scrollY > 0")) return { typingMs: wheel - start, scrollMs: performance.now() - wheel };
      await sleep(10);
    }
    throw new Error("Page did not scroll");
  } finally {
    page.close();
  }
}
