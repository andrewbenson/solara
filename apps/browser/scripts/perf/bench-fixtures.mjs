import { createServer } from "node:http";
import { writeFileSync } from "node:fs";
import { join } from "node:path";
import { escapeHtml } from "../../../../scripts/lib/fixture-html.mjs";

const PNG = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==", "base64");

const TONE = (() => {
  const rate = 8000;
  const samples = rate * 2;
  const wav = Buffer.alloc(44 + samples * 2);
  wav.write("RIFF", 0);
  wav.writeUInt32LE(36 + samples * 2, 4);
  wav.write("WAVEfmt ", 8);
  wav.writeUInt32LE(16, 16);
  wav.writeUInt16LE(1, 20);
  wav.writeUInt16LE(1, 22);
  wav.writeUInt32LE(rate, 24);
  wav.writeUInt32LE(rate * 2, 28);
  wav.writeUInt16LE(2, 32);
  wav.writeUInt16LE(16, 34);
  wav.write("data", 36);
  wav.writeUInt32LE(samples * 2, 40);
  for (let i = 0; i < samples; i++) wav.writeInt16LE(Math.round(Math.sin((2 * Math.PI * 440 * i) / rate) * 2000), 44 + i * 2);
  return wav;
})();


export function startServer(port) {
  let pending = 0;
  const server = createServer((req, res) => {
    const url = new URL(req.url, "http://localhost");
    if (url.pathname.startsWith("/img/") || url.pathname === "/favicon.ico") {
      const value = url.searchParams.get("d") ?? "0";
      const delay = Number(value);
      if (!/^\d+$/.test(value) || !Number.isInteger(delay) || delay < 0 || delay > 2000) {
        res.writeHead(400);
        return void res.end();
      }
      if (pending >= 128) {
        res.writeHead(503);
        return void res.end();
      }
      pending++;
      const release = () => {
        clearTimeout(timer);
        res.off("close", release);
        pending--;
      };
      const timer = setTimeout(() => {
        release();
        res.writeHead(200, { "content-type": "image/png", "cache-control": "no-store" });
        res.end(PNG);
      }, delay);
      res.once("close", release);
      return;
    }
    if (url.pathname === "/heavy") {
      const run = url.searchParams.get("run") ?? "";
      const runQuery = escapeHtml(new URLSearchParams({ r: run }).toString());
      const images = Array.from({ length: 40 }, (_, i) => `<img src="/img/${i}?${new URLSearchParams({ d: 40 + ((i * 37) % 900) })}&${runQuery}" width=40 height=40>`).join("");
      res.writeHead(200, { "content-type": "text/html", "cache-control": "no-store" });
      return void res.end(`<!doctype html><html><head><meta name="theme-color" content="#336699"><title>Loading ${escapeHtml(run)}</title>
<link rel="icon" href="/favicon.ico?${new URLSearchParams({ d: 300 })}&${runQuery}"></head><body><h1>Heavy page</h1>${images}
<script>let n=0;const t=setInterval(()=>{document.title='Heavy '+(++n);if(n>=5)clearInterval(t)},150);</script></body></html>`);
    }
    if (url.pathname === "/ticker") {
      res.writeHead(200, { "content-type": "text/html", "cache-control": "no-store" });
      return void res.end(`<!doctype html><html><head><title>Tick 0</title><link id=i rel="icon" href="/favicon.ico?t=0"></head>
<body><p>ticker</p><script>let n=0;setInterval(()=>{document.title='Tick '+(++n);if(n%3===0)document.getElementById('i').href='/favicon.ico?t='+n},1000);</script></body></html>`);
    }
    if (url.pathname === "/tone.wav") {
      res.writeHead(200, { "content-type": "audio/wav", "cache-control": "no-store" });
      return void res.end(TONE);
    }
    if (url.pathname === "/media") {
      res.writeHead(200, { "content-type": "text/html", "cache-control": "no-store" });
      return void res.end(`<!doctype html><html><head><title>Media</title></head><body><audio id=a src="/tone.wav" loop></audio></body></html>`);
    }
    if (url.pathname === "/long") {
      const rows = Array.from({ length: 400 }, (_, i) => `<p style="height:40px">Row ${i}</p>`).join("");
      res.writeHead(200, { "content-type": "text/html", "cache-control": "no-store" });
      return void res.end(`<!doctype html><html><head><title>Long page</title></head><body>${rows}</body></html>`);
    }
    const name = escapeHtml(url.pathname.split("/").pop());
    res.writeHead(200, { "content-type": "text/html", "cache-control": "no-store" });
    res.end(`<!doctype html><html><head><title>Page ${name}</title></head><body><p>${name}</p></body></html>`);
  });
  return new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(port, "127.0.0.1", () => resolve(server));
  });
}

export function writeSwitches(dataDir, text) {
  if (!text) return;
  const switches = {};
  for (const part of text.split(",")) {
    const [name, value] = part.split("=").map((x) => x.trim());
    if (name && value) switches[name] = !["off", "0", "false"].includes(value);
  }
  writeFileSync(join(dataDir, "switches-cache.json"), JSON.stringify({ version: 1, switches }));
}
