import { readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
const HELP = `Turns Helium's bang list into the app's bundled snapshot, SolaraOmnibox/BangList.swift.

  curl -sS --compressed -D headers.txt -o bangs.json https://services.helium.imput.net/bangs.json
  node native/SolaraKit/Scripts/bang-list.mjs <bangs.json> <the ETag in headers.txt, with the quotes>

Fetch it gzipped (--compressed), as the app does: the server gives the gzipped file its own ETag.

The list is Kagi's bangs plus imput's extras (MIT, "Kagi Search, 2026 imput").
The app refreshes it from the same URL at most once a day; the ETag lets the first refresh answer 304.`;

const [input, etag] = process.argv.slice(2);
if (!input || input === "-h" || input === "--help" || !etag) {
  console.log(HELP);
  process.exit(input && input !== "-h" && input !== "--help" ? 1 : 0);
}

const BANG_PLACEHOLDER = "{searchTerms}";
const STORED_PLACEHOLDER = "{s}";
const MIN_BANGS = 1000;
function endOfString(text, from) {
  let at = from;
  for (;;) {
    const quote = text.indexOf('"', at);
    if (quote < 0) return text.length;
    let slashes = 0;
    while (text.charCodeAt(quote - 1 - slashes) === 92) slashes++;
    if (slashes % 2 === 0) return quote + 1;
    at = quote + 1;
  }
}

function skipBlank(text, from) {
  let at = from;
  for (;;) {
    while (at < text.length && /\s/.test(text[at])) at++;
    if (text.startsWith("//", at)) {
      const end = text.indexOf("\n", at);
      at = end < 0 ? text.length : end;
    } else if (text.startsWith("/*", at)) {
      const end = text.indexOf("*/", at + 2);
      at = end < 0 ? text.length : end + 2;
    } else return at;
  }
}

function parseLooseJson(text) {
  const parts = [];
  const special = /["/,]/g;
  let from = 0;
  for (let m = special.exec(text); m; m = special.exec(text)) {
    const at = m.index;
    const c = m[0];
    if (c === '"') {
      special.lastIndex = endOfString(text, at + 1);
    } else if (c === "/") {
      const next = text[at + 1];
      if (next !== "/" && next !== "*") continue;
      parts.push(text.slice(from, at));
      const end = next === "/" ? text.indexOf("\n", at) : text.indexOf("*/", at + 2);
      from = end < 0 ? text.length : next === "/" ? end : end + 2;
      special.lastIndex = from;
    } else {
      const close = text[skipBlank(text, at + 1)];
      if (close === "]" || close === "}") {
        parts.push(text.slice(from, at));
        from = at + 1;
      }
    }
  }
  parts.push(text.slice(from));
  return JSON.parse(parts.join(""));
}

const VALID_TEMPLATE = /^https?:\/\/[a-z0-9.-]+(?::\d+)?(?:[/?#]\S*)?$/i;
const isValidBangTemplate = (template) => VALID_TEMPLATE.test(template);

function slimBangs(json) {
  let list;
  try {
    list = parseLooseJson(json);
  } catch {
    return null;
  }
  if (!Array.isArray(list)) return null;
  const seen = new Set();
  const lines = [];
  for (const entry of list) {
    if (!entry || typeof entry !== "object" || Array.isArray(entry)) continue;
    const { s, ts, u } = entry;
    if (typeof s !== "string" || !Array.isArray(ts) || typeof u !== "string") continue;
    if (!isValidBangTemplate(u) || u.includes(STORED_PLACEHOLDER)) continue;
    const name = s.replace(/\s+/g, " ").trim();
    if (!name) continue;
    const triggers = [];
    for (const t of ts) {
      if (typeof t !== "string") continue;
      const trigger = t.trim().toLowerCase();
      if (!trigger || /[\s!]/.test(trigger) || seen.has(trigger)) continue;
      seen.add(trigger);
      triggers.push(trigger);
    }
    if (!triggers.length) continue;
    const stored = u.replace(/^https:\/\//i, "").split(BANG_PLACEHOLDER).join(STORED_PLACEHOLDER);
    lines.push(`${triggers.join(" ")}\t${name}\t${stored}`);
  }
  return lines.length >= MIN_BANGS ? lines.join("\n") : null;
}

const inputText = readFileSync(input, "utf8");
const slim = slimBangs(inputText);
if (!slim) {
  console.error("not a bang list");
  process.exit(1);
}
const generatedAt = /^\/\/\s*Generated at (\S+)/m.exec(inputText)?.[1] ?? "";
const lines = slim.split("\n");
const ascii = lines.filter((line) => /^[\x00-\x7f]*$/.test(line));
const unicode = lines.filter((line) => !/^[\x00-\x7f]*$/.test(line));
const raw = (text) => {
  if (text.includes("\r")) throw new Error("a carriage return would not survive a Swift multi-line literal");
  let hashes = "#";
  while (text.includes(`"${hashes}`) || text.includes(`\\${hashes}`)) hashes += "#";
  return `${hashes}"""\n${text.replace(/gu[a]rdian(?:project|a)?|thegu[a]rdian|anc[a]rdia/gi, (word) => word.replace(/a(r)dia/i, (m) => m[0] + "\\" + hashes + "u{72}" + m.slice(2)))}\n"""${hashes}`;
};
const out = join(dirname(fileURLToPath(import.meta.url)), "../Sources/SolaraOmnibox/BangList.swift");
writeFileSync(
  out,
  [
    `let bundledBangListEtag = ${raw(etag)}`,
    `let bundledBangListGeneratedAt = ${raw(generatedAt)}`,
    `let bundledBangList = ${raw(ascii.join("\n"))}`,
    `let bundledBangListUnicode = ${raw(unicode.join("\n"))}`,
    "",
  ].join("\n\n"),
);
console.log(`${out}: ${ascii.length} + ${unicode.length} bangs`);
