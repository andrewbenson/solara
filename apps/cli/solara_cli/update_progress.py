import os
import shutil
import sys
import threading
import time
import unicodedata
from collections import deque


def clean(value, limit=160):
    if not isinstance(value, str):
        return ""
    return "".join(c for c in value if unicodedata.category(c) not in ("Cc", "Cf", "Zl", "Zp"))[:limit].strip()


def supports(stream, text):
    try:
        text.encode(stream.encoding or "utf-8")
        return True
    except UnicodeEncodeError:
        return False


def printable(stream, text):
    encoding = stream.encoding or "utf-8"
    return text.encode(encoding, "replace").decode(encoding)


def megabytes(count):
    return f"{count / 1e6:.0f}" if count >= 10000000 or count % 1000000 == 0 else f"{count / 1e6:.1f}"


def summary(result, stream, check=False):
    version = clean(result.get("newVersion"))
    if not version:
        return ""
    arrow = "→" if supports(stream, "→") else "->"
    lines = [f"Solara {clean(result.get('version'))} {arrow} {version}"]
    if check and result.get("size"):
        lines[0] += f" ({megabytes(result['size'])} MB)"
    headline = clean(result.get("headline"))
    if headline:
        lines.append("  " + headline)
        leads = result.get("highlights")
        bullet = "•" if supports(stream, "•") else "-"
        if isinstance(leads, list):
            lines.extend(f"  {bullet} {lead}" for item in leads[:5] if (lead := clean(item, 120)))
    return printable(stream, "\n".join(lines))


class Progress:
    def __init__(self, json_output):
        self.stream = sys.stderr
        self.tty = self.stream.isatty()
        self.quiet = json_output and not self.tty
        self.stage = ""
        self.data = {}
        self.samples = deque()
        self.lock = threading.RLock()
        self.stop = threading.Event()
        self.started = self.changed = time.monotonic()
        self.last_line = ""
        self.visible_since = self.started
        self.unicode = supports(self.stream, "█░…")

    def __enter__(self):
        if self.tty:
            threading.Thread(target=self.heartbeat, daemon=True).start()
        return self

    def __exit__(self, *args):
        self.stop.set()
        self.finish()

    def heartbeat(self):
        while not self.stop.wait(.25):
            with self.lock:
                if self.stage and not self.stop.is_set():
                    self.draw(time.monotonic())

    def finish(self, complete=False):
        with self.lock:
            if self.tty and self.last_line:
                if complete and self.stage in ("Downloading", "Unpacking"):
                    self.draw(time.monotonic(), True)
                clear = self.stage == "Checking" and not self.data.get("stage")
                print("\r\033[K" if clear else "\n", file=self.stream, end="", flush=True)
            self.stage = ""
            self.last_line = ""

    def show(self, stage, data=None, delay=False):
        with self.lock:
            now = time.monotonic()
            data = data or {}
            if self.stage != stage:
                self.finish(stage == "Unpacking")
                self.stage = stage
                self.started = self.changed = now
                self.samples.clear()
                self.data = {}
            received = data.get("received")
            if received is not None and stage == "Downloading":
                if self.samples and received < self.samples[-1][1]:
                    self.samples.clear()
                self.samples.append((now, received))
                while len(self.samples) > 1 and now - self.samples[0][0] > 4:
                    self.samples.popleft()
            if (received, data.get("fraction")) != (self.data.get("received"), self.data.get("fraction")):
                self.changed = now
            self.data = data
            if self.quiet:
                return
            if not self.tty:
                if not self.last_line:
                    print(stage + ("…" if self.unicode else "..."), file=self.stream, flush=True)
                    self.last_line = stage
            elif not delay:
                self.draw(now)

    def rate(self):
        if len(self.samples) < 2:
            return 0, False
        start, first = self.samples[0]
        end, last = self.samples[-1]
        if end - start < .5:
            return 0, False
        speed = (last - first) / (end - start)
        steady = end - start >= 2 and all(
            abs(count - first - speed * (stamp - start)) < (last - first) * .15
            for stamp, count in self.samples
        )
        return speed, steady

    def draw(self, now, complete=False):
        try:
            columns = os.get_terminal_size(self.stream.fileno()).columns
        except (OSError, AttributeError):
            columns = 0
        width = max(1, (columns or shutil.get_terminal_size().columns) - 1)
        line = self.frame(now, width, complete)[:width]
        if line == self.last_line:
            if complete or now - self.visible_since < .65:
                return
            line = self.frame(now, width, animate=True)[:width]
        print("\r\033[K" + line, end="", file=self.stream, flush=True)
        self.last_line = line
        self.visible_since = now

    def frame(self, now, width, complete=False, animate=False):
        age = now - self.started
        spinner = "|/-\\"[int(age * 4) % 4]
        idle = animate or now - self.changed >= .65
        total = self.data.get("total")
        received = self.data.get("received")
        fraction = self.data.get("fraction")
        if self.stage == "Downloading" and received is not None and total:
            fraction = received / total
        if received is None and fraction is None:
            title = "Checking for updates" if self.stage == "Checking" and self.data.get("stage") else self.stage
            if age < .25:
                return title + ("…" if self.unicode else "...")
            elapsed = f"{spinner} {int(age)} s"
            return f"{title[:max(1, width - len(elapsed) - 1)]} {elapsed}"
        if complete and fraction is not None:
            fraction = 1
            received = total or received
        amount = speed = eta = bar = percent = ""
        if fraction is not None:
            fraction = min(1, max(0, fraction))
            filled = round(fraction * 16)
            full, empty = ("█", "░") if self.unicode else ("#", "-")
            bar = full * filled + empty * (16 - filled)
            percent = f"{fraction:4.0%}"
        if self.stage == "Downloading" and received is not None:
            amount = megabytes(received) + (f" of {megabytes(total)}" if total else "") + " MB"
            rate, steady = self.rate()
            if rate:
                speed = f"{rate / 1e6:.1f} MB/s" if rate >= 100000 else f"{rate / 1000:.1f} KB/s"
                if total and steady and received < total and not idle:
                    eta = f"{max(1, round((total - received) / rate))} s left"
        label = self.stage.ljust(11) + (" " + spinner if idle and not complete else " ")
        for parts in ((bar, percent, amount, speed, eta), (bar, percent, amount, speed),
                      (bar, percent, amount), (percent, amount), (percent or amount,)):
            line = "  ".join([label, *(part for part in parts if part)])
            if len(line) <= width:
                break
        return line
