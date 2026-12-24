import math

from solara_cli import sidebar, tab_memory


def positive_float(value):
    number = float(value)
    if not math.isfinite(number) or number <= 0 or number > 365:
        import argparse
        raise argparse.ArgumentTypeError("must be greater than zero and at most 365")
    return number


def positive_limit(value):
    import argparse
    number = int(value)
    if not 1 <= number <= 500:
        raise argparse.ArgumentTypeError("must be between 1 and 500")
    return number


def add_tab_options(parser):
    parser.add_argument("--window", metavar="ID", help="limit to a canonical sidebar window ID")
    parser.add_argument("--profile", metavar="ID_OR_NAME", help="limit to one normal profile")
    parser.add_argument("--group", metavar="ID", help="limit to a canonical sidebar group ID")
    asleep = parser.add_mutually_exclusive_group()
    asleep.add_argument("--asleep", action="store_true", help="only sleeping tabs")
    asleep.add_argument("--awake", action="store_true", help="only awake tabs")


def add_parser(commands):
    parsers = {}
    for name in ("profiles", "windows"):
        parser = commands.add_parser(name, help=f"list normal sidebar {name} by canonical ID")
        parsers[name] = parser
        sidebar.add_options(parser, mutation=False)
        parser.add_argument("--profile", metavar="ID_OR_NAME", help="limit to one normal profile")
    find = commands.add_parser("find", help="find literal text in tabs, pins and recent history")
    sidebar.add_options(find, mutation=False)
    find.add_argument("query", metavar="QUERY")
    find.add_argument("--profile", metavar="ID_OR_NAME")
    for source in ("tabs", "pins", "history"):
        find.add_argument(f"--{source}", action="store_true", help=f"search {source} (default: all sources)")
    find.add_argument("--days", type=positive_float, default=7, metavar="N")
    find.add_argument("--limit", type=positive_limit, default=200, metavar="N")
    history = commands.add_parser("history", help="list recent browsing history, newest first")
    sidebar.add_options(history, mutation=False)
    history.add_argument("query", nargs="?", default="", metavar="QUERY")
    history.add_argument("--profile", metavar="ID_OR_NAME")
    history.add_argument("--days", type=positive_float, default=1, metavar="N")
    history.add_argument("--limit", type=positive_limit, default=200, metavar="N")
    history.add_argument("--offset", type=int, metavar="N", help="skip N matching rows")
    history.add_argument("--domains", action="store_true", help="combine pages by domain")
    return dict(parsers, history=history, find=find)


def format_text(rows):
    if not rows:
        return "(none)"
    lines = []
    for row in rows:
        cells = [row.get("source"), row.get("id"), row.get("name", row.get("title", row.get("domain", row.get("top_title"))))]
        cells.extend(f"{key}={row[key]}" for key in ("windowId", "profileId", "groupId", "folderId", "profile") if row.get(key))
        if row.get("parked"):
            cells.append("parked")
        if row.get("homeUrl"):
            cells.append("home=" + row["homeUrl"])
        if row.get("url"):
            cells.append(row["url"])
        if row.get("last_visit"):
            cells.append(row["last_visit"])
        if "discarded" in row:
            cells.append("asleep" if row["discarded"] else "awake")
        if row.get("truncated"):
            cells.append("…")
        lines.append("  ".join(tab_memory.clean(str(cell)) for cell in cells if cell is not None and cell != ""))
    return "\n".join(lines)
