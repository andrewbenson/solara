import asyncio
import base64
import json
import re
import secrets
import signal
import time
from dataclasses import dataclass, field
from pathlib import Path

from solara_cli import commands, control, identity
from solara_cli import urlmatch
from solara_cli.userscript import SOURCE_URL_PREFIX, Build, SourceMap, rules

RUN_TIMEOUT = 30
EXPECT_POLL = 0.1
MAX_PAGE_ERRORS = 5
MAX_TEXT = 2000

MATCHER = urlmatch.JS


@dataclass
class Report:
    script: str
    url: str
    final_url: str | None = None
    run_at: str = ""
    frames: list = field(default_factory=list)
    console: list = field(default_factory=list)
    exceptions: list = field(default_factory=list)
    page_errors: list = field(default_factory=list)
    page_console: int = 0
    expect: dict | None = None
    screenshot: str | None = None
    warnings: list = field(default_factory=list)
    error: str | None = None
    kept: str | None = None

    @property
    def ran(self) -> bool:
        return any(frame["state"] in ("start", "done") for frame in self.frames)

    @property
    def unsettled(self) -> int:
        starts = sum(1 for frame in self.frames if frame["state"] == "start")
        dones = sum(1 for frame in self.frames if frame["state"] == "done")
        return max(0, starts - dones)

    @property
    def ok(self) -> bool:
        if self.error or not self.ran or self.exceptions or self.unsettled:
            return False
        return self.expect is None or (not self.expect.get("error") and bool(self.expect.get("truthy")))

    def to_dict(self) -> dict:
        return {
            "ok": self.ok,
            "ran": self.ran,
            "unfinished_passes": self.unsettled,
            "script": self.script,
            "url": self.url,
            "final_url": self.final_url,
            "run_at": self.run_at,
            "frames": self.frames,
            "console": self.console,
            "exceptions": self.exceptions,
            "page_errors": self.page_errors,
            "page_console_messages": self.page_console,
            "expect": self.expect,
            "screenshot": self.screenshot,
            "warnings": self.warnings,
            "error": self.error,
            "kept_target": self.kept,
        }


class Run:
    def __init__(self, build: Build, url: str, report: Report):
        self.build = build
        self.url = url
        self.report = report
        self.mark = secrets.token_hex(12)
        self.source_url = f"{SOURCE_URL_PREFIX}{build.meta.id}.user.js"
        self.location = re.compile(re.escape(self.source_url) + r":(\d+):(\d+)")

    def mapped(self, line: int, column: int) -> str:
        if line not in self.body:
            return f"{identity.COMMAND} test wrapper"
        found = self.map.lookup(line, column)
        if found:
            return f"{found[0]}:{found[1]}:{found[2]}"
        return f"{self.build.path.name} (compiled):{line - self.body.start + 1}:{column + 1}"

    def map_text(self, text: str) -> str:
        return self.location.sub(lambda m: self.mapped(int(m.group(1)) - 1, int(m.group(2)) - 1), text)


def clip(text: str) -> str:
    return text if len(text) <= MAX_TEXT else text[:MAX_TEXT] + f"… ({len(text) - MAX_TEXT} more characters)"


EXPECT_WRAPPER = """(async () => {{
const value = await (
{expression}
);
let shown;
if (value === undefined) shown = {{ undefined: true }};
else if (value === null || ["string", "number", "boolean"].includes(typeof value)) shown = {{ value }};
else if (typeof value === "bigint" || typeof value === "symbol" || typeof value === "function") shown = {{ value: String(value) }};
else {{
try {{ shown = {{ value: JSON.parse(JSON.stringify(value)) }}; }} catch {{ shown = {{ value: Object.prototype.toString.call(value) }}; }}
if (typeof Node !== "undefined" && value instanceof Node) shown = {{ value: value.nodeName ? `<${{value.nodeName.toLowerCase()}}>` : String(value) }};
}}
return {{ truthy: Boolean(value), ...shown }};
}})()"""


PAGE_PROBE = r"""
(() => {
const events = [], undo = [];
const record = (...row) => {
  if (events.length < 200) events.push(row);
  else if (events.length === 200) events.push(["overflow"]);
};
const show = value => {
  try { return (typeof value === "object" ? JSON.stringify(value) : String(value)).slice(0, 2000); }
  catch { return "[object]"; }
};
const visit = (w, top) => {
  let href;
  try { href = w.location.href; } catch { record("missing"); return; }
  if (!/^https?:\/\//i.test(href)) { record("missing"); return; }
  const verdict = match(rules, href);
  if (verdict !== "run") record("skip", top, href, verdict);
  else {
    const failed = (e, ours) => record("error", top, String(e?.stack || e).slice(0, 4000), ours);
    const error = e => failed(e.error || e.message, false);
    const rejected = e => failed(e.reason, false);
    w.addEventListener("error", error);
    w.addEventListener("unhandledrejection", rejected);
    undo.push(() => {
      w.removeEventListener("error", error);
      w.removeEventListener("unhandledrejection", rejected);
    });
    for (const level of ["log","info","warn","error","debug","trace","dir","table","group","groupEnd"]) {
      const original = w.console[level];
      const log = (...args) => {
        record("log", top, new Error().stack, level, args.map(show).join(" ").slice(0, 2000));
        return original.apply(w.console, args);
      };
      w.console[level] = log;
      undo.push(() => { if (w.console[level] === log) w.console[level] = original; });
    }
    record("start", top, href);
    try {
      if (top) script();
      else w.eval("\n\n(" + script.toString() + ")()\n//# sourceURL=" + source);
    } catch (e) { failed(e, true); }
    record("done", top, href);
  }
  if (!rules.noframes) for (let i = 0; i < w.frames.length; i++) visit(w.frames[i], false);
};
const finish = () => {
  clearTimeout(timer);
  delete window[key];
  for (const restore of undo) { try { restore(); } catch {} }
  return events;
};
const timer = setTimeout(finish, lifetime);
window[key] = finish;
try { visit(window, true); } catch (e) { finish(); throw e; }
return location.href;
})()
"""


def probe(run, wait):
    head = "(() => {\nfunction script() {\n"
    run.map = SourceMap(run.build.sourcemap, 3)
    run.body = range(3, 3 + len(run.build.js.splitlines()))
    return (head + run.build.js + "\n}\n" +
            f"const match = {MATCHER}, rules = {json.dumps(rules(run.build.meta))};\n"
            f"const key = '{run.mark}', source = '{run.source_url}', lifetime = {wait * 1000 + 35000};\n"
            f"return {PAGE_PROBE.strip()}\n}})()\n//# sourceURL={run.source_url}")


def collect(run, events):
    report = run.report
    if not isinstance(events, list):
        raise control.ControlError("protocol")
    for row in events:
        if row == ["overflow"]:
            report.error = "The test exceeded 200 events. Its report is incomplete."
            continue
        if row == ["missing"]:
            report.warnings.append("An inaccessible frame was skipped. Cross-origin frames are unavailable.")
            continue
        if not isinstance(row, list) or len(row) < 3 or type(row[1]) is not bool or not isinstance(row[2], str):
            raise control.ControlError("protocol")
        kind, top, text, *data = row
        if kind in ("skip", "start", "done"):
            report.frames.append(dict(state=kind, top=top, url=text, detail=data[0] if data else None))
            continue
        at = next((run.mapped(int(line) - 1, int(col) - 1) for line, col in run.location.findall(text)
                   if int(line) - 1 in run.body), None)
        entry = dict(frame=None if top else "iframe")
        if at:
            entry["at"] = at
        if kind == "error":
            entry["text"] = clip(run.map_text(text))
            if at or data == [True]:
                report.exceptions.append(entry)
            elif len(report.page_errors) < MAX_PAGE_ERRORS:
                report.page_errors.append(entry)
        elif kind == "log" and len(data) == 2 and all(isinstance(item, str) for item in data):
            if at:
                report.console.append(dict(entry, level=data[0], text=clip(run.map_text(data[1]))))
            else:
                report.page_console += 1
        else:
            raise control.ControlError("protocol")


async def test_page(build, url, root, expect, wait, screenshot, keep):
    report = Report(script=str(build.path), url=url, run_at=build.meta.run_at)
    report.warnings.extend(build.meta.warnings + build.warnings)
    report.warnings.append("Testing after load in the page world. Exact @run-at timing, early page errors and cross-origin frames are unavailable.")
    if build.meta.world == "ISOLATED":
        report.warnings.append("@inject-into content runs in the page world for this test.")
    run = Run(build, url, report)
    expression = probe(run, wait)
    check = EXPECT_WRAPPER.format(expression=expect) if expect is not None else None
    if check is not None:
        check = f"typeof window['{run.mark}'] === 'function' && ({check}).catch(e => ({{error: String(e)}}))"
    limit = commands.TABLE["evaluate"]["inputSchema"]["properties"]["expression"]["x-maxUtf8Bytes"]
    if max(len(expression.encode()), len((check or "").encode())) > limit:
        report.error = "Test exceeds the page tool’s 16 KiB expression limit."
        return report
    loop = asyncio.get_running_loop()
    for signum in (signal.SIGTERM, signal.SIGHUP):
        loop.add_signal_handler(signum, asyncio.current_task().cancel)
    opened = control.call("scripts_test", {"url": url}, root)
    target = opened.get("id")
    if opened.get("success") is not True or not isinstance(target, str) or not target:
        raise control.ControlError("protocol")

    def evaluate_page(js):
        return control.call("evaluate", {"target_id": target, "expression": js}, root)["value"]

    finish = f"window['{run.mark}']()"
    active = False
    try:
        deadline = time.monotonic() + RUN_TIMEOUT
        while True:
            try:
                if evaluate_page("document.readyState === 'complete' && /^https?:$/.test(location.protocol)") is True:
                    break
            except control.ControlError as error:
                if error.code not in ("no_page", "not_found"):
                    raise
            if time.monotonic() >= deadline:
                report.error = "No loaded HTTP(S) page appeared within 30 seconds."
                return report
            await asyncio.sleep(EXPECT_POLL)
        report.final_url = evaluate_page(expression)
        active = True
        deadline = time.monotonic() + wait
        if check is not None:
            while True:
                try:
                    value = evaluate_page(check)
                except control.ControlError as error:
                    if error.code != "invalid_arguments":
                        raise
                    value = {"error": "Invalid --expect expression"}
                if value is False:
                    report.error = "The test document changed before --expect finished."
                    return report
                if not isinstance(value, dict):
                    raise control.ControlError("protocol")
                report.expect = dict(value, expression=expect)
                if value.get("truthy") or time.monotonic() >= deadline:
                    break
                await asyncio.sleep(EXPECT_POLL)
        await asyncio.sleep(max(0, deadline - time.monotonic()))
        active = False
        collect(run, evaluate_page(finish))
        if screenshot:
            shot = control.call("screenshot_tab", {"id": target}, root)
            try:
                if shot.get("mimeType") != "image/png":
                    raise ValueError("expected PNG")
                data = base64.b64decode(shot["data"], validate=True)
                path = Path(screenshot).expanduser()
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(data)
                report.screenshot = str(path)
            except (ValueError, OSError, KeyError, TypeError) as error:
                report.warnings.append(f"no screenshot: {error}")
        return report
    finally:
        if keep:
            report.kept = target
        try:
            if not keep:
                control.call("close_tab", {"id": target}, root)
            elif active:
                evaluate_page(finish)
        except control.ControlError as error:
            report.warnings.append(f"Could not clean up the test tab: {error}")


def format_report(report: Report) -> str:
    lines = [f"warning: {warning}" for warning in report.warnings]
    lines.append(f"url: {report.final_url or report.url}")
    top = [frame for frame in report.frames if frame["top"]]
    sub = [frame for frame in report.frames if not frame["top"]]
    if top:
        last = top[-1]
        if last["state"] == "skip":
            lines.append(f"top frame: skipped ({last['detail']})")
        elif last["state"] == "start":
            lines.append(f"top frame: ran at {report.run_at}, but its first pass never finished")
        else:
            lines.append("top frame: ran after load")
    elif not report.error:
        lines.append("top frame: the script never ran")
    if sub:
        ran = sum(1 for frame in sub if frame["state"] == "done")
        skipped = sum(1 for frame in sub if frame["state"] == "skip")
        lines.append(f"iframes: ran in {ran}, skipped {skipped}")
    for entry in report.console:
        where = f"  ({entry['at']}{', iframe' if entry['frame'] else ''})"
        lines.append(f"console.{entry['level']}: {entry['text']}{where}")
    for entry in report.exceptions:
        where = f"  ({entry['at']})" if entry.get("at") and entry["at"] not in entry["text"] else ""
        lines.append(f"exception{' in iframe' if entry['frame'] else ''}: {entry['text']}{where}")
    for entry in report.page_errors:
        first = entry["text"].splitlines()[0] if entry["text"] else ""
        lines.append(f"page error (not from the script): {first}")
    if report.expect is not None:
        if report.expect.get("error"):
            lines.append(f"expect: {report.expect['expression']} threw {report.expect['error']}")
        else:
            value = "undefined" if report.expect.get("undefined") else json.dumps(report.expect.get("value"), ensure_ascii=False)
            verdict = "truthy" if report.expect.get("truthy") else "falsy"
            lines.append(f"expect: {report.expect['expression']} -> {clip(value)} ({verdict})")
    if report.screenshot:
        lines.append(f"screenshot: {report.screenshot}")
    if report.kept:
        lines.append(f"kept the tab open (target {report.kept})")
    lines.append("ok" if report.ok else f"failed: {failure(report)}")
    return "\n".join(lines)


def failure(report: Report) -> str:
    if report.error:
        return report.error
    if not report.ran:
        return "the script didn't run on this page"
    if report.exceptions:
        return f"{len(report.exceptions)} uncaught exception{'s' if len(report.exceptions) > 1 else ''}"
    if report.unsettled:
        return "the script's first pass never finished in some frame (an endless loop?)"
    return "--expect wasn't truthy"
