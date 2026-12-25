from solara_cli import identity
from solara_cli.tab_memory import clean


def add_options(parser, mutation=True):
    parser.add_argument("--data-dir", metavar="DIR", help=f"the {identity.PRODUCT} data dir (default: $SOLARA_DATA_DIR, else the installed app's)")
    parser.add_argument("--json", action="store_true", help="print the result as JSON")
    if mutation:
        parser.add_argument("--dry-run", action="store_true", help="validate and print the change without applying it")


def add_parser(commands, existing=None):
    if existing is None:
        existing = {}
    groups = {}
    sidebar = commands.add_parser("sidebar", help="list sidebar tab, group, folder, window and profile ids", description="Pins include url and homeUrl. Parked pins have parked=true and no live tab ID. Sidebar lists them under parkedPins.")
    sidebar.add_argument("--groups-only", action="store_true", default=None, help="show groups and their member tabs")
    existing["sidebar"] = sidebar
    add_options(sidebar, mutation=False)
    for kind in ("group", "folder"):
        parser = commands.add_parser(kind, help=f"create, rename and delete sidebar {kind}s")
        actions = parser.add_subparsers(dest="sidebar_action", metavar="<command>", required=True)
        groups[kind] = actions
        create = actions.add_parser("create", help=f"create a {kind} from tabs (default: the active tab)")
        create.add_argument("name", metavar="NAME")
        create.add_argument("--tabs", nargs="+", metavar="ID", help="sidebar tab ids (default: active tab)")
        create.add_argument("--window", dest="windowId", metavar="ID", help="window for the default active tab")
        if kind == "group":
            create.add_argument("--color", metavar="COLOR", help="group color: grey, blue, red, yellow, green, pink, purple, cyan, orange, none or neutral")
        rename = actions.add_parser("rename", help=f"rename a {kind}")
        rename.add_argument("id", metavar="ID")
        rename.add_argument("name", metavar="NAME")
        delete = actions.add_parser("delete", help=f"delete a {kind}")
        delete.add_argument("id", metavar="ID")
        for action, child in (("create", create), ("rename", rename), ("delete", delete)):
            existing[f"{kind} {action}"] = child
            add_options(child)
    tab = commands.add_parser("tab", help="act on and organize sidebar tabs")
    actions = tab.add_subparsers(dest="sidebar_action", metavar="<command>", required=True)

    groups["tab"] = actions
    move = actions.add_parser("move", help="move a tab to a group, folder, window or profile")
    move.add_argument("id", metavar="ID")
    target = move.add_mutually_exclusive_group(required=True)
    for option, field in (("group", "toGroup"), ("folder", "toFolder"), ("window", "toWindow"), ("profile", "toProfile")):
        target.add_argument(f"--to-{option}", dest=field, metavar="NAME" if option == "profile" else "ID")
    rename = actions.add_parser("rename", help="set a tab's custom title")
    rename.add_argument("id", metavar="ID")
    rename.add_argument("title", metavar="TITLE")
    reorder = actions.add_parser("reorder", help="place a tab before or after another sidebar row")
    reorder.add_argument("id", metavar="ID")
    anchor = reorder.add_mutually_exclusive_group(required=True)
    anchor.add_argument("--before", metavar="ID")
    anchor.add_argument("--after", metavar="ID")
    children = [("move", move), ("rename", rename), ("reorder", reorder)]
    for action in ("pin", "unpin"):
        child = actions.add_parser(action, help=f"{action} a tab")
        child.add_argument("id", metavar="ID")
        children.append((action, child))
    for action, child in children:
        existing[f"tab {action}"] = child
        add_options(child)
    return groups


def format_text(value):
    lines = []
    for key in ("profiles", "windows", "tabs", "groups", "folders", "parkedPins"):
        if key not in value:
            continue
        lines.append(key.capitalize())
        for row in value[key]:
            cells = ["parked" if key == "parkedPins" else row["id"], row.get("name", row.get("title", ""))]
            for field in ("profileId", "windowId", "groupId", "folderId"):
                if row.get(field):
                    cells.append(f"{field}={row[field]}")
            if row.get("homeUrl"):
                cells.append("home=" + row["homeUrl"])
            if row.get("url"):
                cells.append(row["url"])
            if row.get("truncated"):
                cells.append("…")
            for field, count in row.get("more", {}).items():
                if count:
                    cells.append(f"({count} more {field})")
            lines.append("  ".join(clean(str(cell)) for cell in cells if cell))
        more = value.get("more", {}).get(key, 0)
        if more:
            lines.append(f"({more} more {key})")
        elif not value[key]:
            lines.append("(none)")
    return "\n".join(lines)
