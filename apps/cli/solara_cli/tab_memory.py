import math
import shutil
import unicodedata


def valid_row(row):
    if not isinstance(row, dict):
        return False
    if any(not isinstance(row.get(key), str) for key in ("id", "title", "url", "profile")):
        return False
    if not isinstance(row.get("discarded"), bool) or "bytes" not in row:
        return False
    size = row["bytes"]
    return size is None or (type(size) is int and size >= 0) or (type(size) is float and math.isfinite(size) and size >= 0 and size.is_integer())


def memory(size):
    return f"{size / 1_000_000_000:.1f} GB" if size >= 1_000_000_000 else f"{size / 1_000_000:.1f} MB"


def clean(value):
    return " ".join("".join(" " if unicodedata.category(char).startswith("C") else char for char in value).split())


def cell_width(value):
    return sum(0 if unicodedata.combining(char) else 2 if unicodedata.east_asian_width(char) in "WF" else 1 for char in value)


def shorten(value, width):
    if cell_width(value) <= width:
        return value
    if width <= 0:
        return ""
    result = ""
    used = 0
    for char in value:
        size = cell_width(char)
        if used + size > width - 1:
            break
        result += char
        used += size
    return result + "…"


def host_first(url):
    for prefix in ("https://", "http://"):
        if url.startswith(prefix):
            return url[len(prefix):]
    return url


def table(rows, full=False, *, cpu=False):
    width = max(1, shutil.get_terminal_size((100, 24)).columns)
    key = "cpuPercent" if cpu else "bytes"
    ordered = sorted(rows, key=lambda row: row[key] if row[key] is not None else -1, reverse=True)
    values = [("CPU" if cpu else "Memory", "Title", "URL", "Profile")]
    values.extend(
        (
            "—" if row["discarded"] else "?" if row[key] is None else
            f"{row[key]:.1f}%" if cpu else memory(row[key]),
            clean(row["title"]),
            clean(row["url"]) if full else clean(host_first(row["url"])),
            clean(row["profile"]),
        )
        for row in ordered
    )
    memory_width = max(cell_width(row[0]) for row in values)
    profile_width = min(max(cell_width(row[3]) for row in values), max(4, width // 6))
    available = max(2, width - memory_width - profile_width - 6)
    title_width = max(1, available * 2 // 5)
    url_width = max(1, available - title_width)
    if full:
        url_width = max(cell_width(row[2]) for row in values)
    widths = (memory_width, title_width, url_width, profile_width)
    lines = []
    for row in values:
        cells = [shorten(value, size) for value, size in zip(row, widths)]
        line = "  ".join(value + " " * (size - cell_width(value)) for value, size in zip(cells, widths)).rstrip()
        lines.append(line if full else shorten(line, width))
    if cpu:
        return "\n".join(lines)
    total = sum(row["bytes"] or 0 for row in rows)
    asleep = sum(row["discarded"] for row in rows)
    unknown = sum(row["bytes"] is None and not row["discarded"] for row in rows)
    label = "Known total" if unknown else "Total"
    footer = f"{label} {memory(total)} · {len(rows)} tabs · {asleep} asleep"
    if unknown:
        footer += f" · {unknown} unknown"
    if full or cell_width(footer) <= width:
        lines.extend(("", footer))
    else:
        lines.append("")
        for part in footer.split(" · "):
            lines.append(shorten(part, width))
    return "\n".join(lines)
