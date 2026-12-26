import base64
import json
import re
import sys
from urllib.parse import urlsplit

from solara_cli import commands, control, diagnostics, inventory, sidebar, tab_memory, terminal
from solara_cli.endpoint import data_root

RAYCAST = {"search_history", "list_bookmarks", "list_tabs", "list_profiles", "activate_tab", "close_tab", "reload_tab", "switch_profile", "open_tab", "new_window",
           "list_downloads", "open_download", "reveal_download", "pause_download", "resume_download", "cancel_download",
           "list_sidebar", "sidebar_edit", "delete_group", "close_duplicates", "sleep_idle"}
COLLECTIONS = {"tabs", "windows", "profiles", "history", "pins", "matches", "bookmarks", "downloads"}


SECTIONS = ("profiles", "windows", "tabs", "groups", "folders")
OPERATIONS = {
    "group.create": ({"name", "tabs", "color", "windowId"}, {"name", "tabs"}),
    "folder.create": ({"name", "tabs", "windowId"}, {"name", "tabs"}),
    "group.rename": ({"id", "name", "windowId"}, {"id", "name"}),
    "folder.rename": ({"id", "name", "windowId"}, {"id", "name"}),
    "group.delete": ({"id", "windowId"}, {"id"}),
    "folder.delete": ({"id", "windowId"}, {"id"}),
    "tab.move": ({"id", "toGroup", "toFolder", "toWindow", "toProfile"}, {"id"}),
    "tab.pin": ({"id"}, {"id"}),
    "tab.unpin": ({"id"}, {"id"}),
    "tab.rename": ({"id", "title"}, {"id", "title"}),
    "tab.reorder": ({"id", "before", "after"}, {"id"}),
}


def web_url(value):
    try:
        parts = urlsplit(value)
        if parts.scheme not in ("http", "https") or not parts.hostname or parts.username is not None or parts.password is not None or any(ord(char) < 33 for char in value):
            raise ValueError()
        parts.port
    except ValueError:
        raise ValueError("URL must be HTTP(S), with a host and without credentials or whitespace") from None
    return value


def normal_profile(row):
    profile_id = row.get("id")
    return isinstance(profile_id, str) and not any(profile_id.casefold().startswith(prefix) for prefix in ("incognito:", "guest:", "private:", "system:", "guest profile", "system profile"))


def form_field(value):
    try:
        return json.loads(value, object_pairs_hook=control.unique_object)
    except (ValueError, RecursionError, control.ControlError):
        raise ValueError() from None


def generated_parser(actions, groups, existing, row):
    words = row["cli"].split()
    if len(words) == 2:
        group = words[0]
        if group not in groups:
            parent = existing.get(group) or actions.add_parser(group, help=f"{group} commands")
            groups[group] = parent.add_subparsers(required=group not in existing)
        actions = groups[group]
    parser = actions.add_parser(words[-1], help=row["title"], description=row["description"], allow_abbrev=False)
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--data-dir", metavar="DIR")
    if "fileExtension" in row:
        diagnostics.options(parser, row)
    schema = row["inputSchema"]
    for key, field in schema["properties"].items():
        if (row["name"], key) in (("run_command", "name"), ("reopen_tabs", "count")):
            parser.add_argument(key, nargs="?", metavar=key.upper(), type=int if key == "count" else str, default=field.get("default"))
            continue
        if key == "dry_run":
            parser.add_argument("--dry-run", action="store_true")
            continue
        if row["name"] == "open_tab" and key == "url":
            parser.add_argument("url", nargs="?", metavar="URL")
            continue
        positional = key in schema["required"]
        names = [key] if positional else ["--" + re.sub("([A-Z])", r"-\1", key).lower().replace("_", "-")]
        options = {"metavar": key.upper()} if positional else {"dest": key}
        if "default" in field and field["type"] != "boolean":
            options["default"] = field["default"]
        if "description" in field:
            options["help"] = field["description"]
        if key == "focus":
            names.append("--activate")
        if key == "windowId":
            names.append("--window")
        if field["type"] == "boolean":
            options["action"] = "store_true"
            if key in row.get("localArguments", ()):
                options.update(default=None, help=field["description"])
            if key in ("append", "artifact"):
                options["default"] = None
        elif field["type"] == "array":
            options["nargs"] = "+"
            if key == "fields":
                options.update(type=form_field, metavar="FIELD_JSON")
        elif field["type"] in ("integer", "number"):
            options["type"] = int if field["type"] == "integer" else float
        if "enum" in field:
            options["choices"] = field["enum"]
        parser.add_argument(*names, **options)
    return parser


def bind(parser, row):
    parser.allow_abbrev = False
    parser.set_defaults(control_command=row["name"])
    if "dry_run" in row["inputSchema"]["properties"]:
        parser.add_argument("--apply", action="store_true", help="apply the change instead of previewing it")


def register(actions, existing, groups):
    for row in commands.TABLE.values():
        if not row["socket"] or row["result"] in ("update", "lifecycle") or row["name"].startswith("scripts_"):
            continue
        spelling = row["cli"]
        parser = existing.get(spelling) or generated_parser(actions, groups, existing, row)
        if spelling == "bug":
            parser.add_argument("--no-open", action="store_true", help="print only (the default)")
        if spelling in ("group delete", "folder delete"):
            parser.add_argument("--window", "--window-id", dest="windowId")
        if spelling == "group delete":
            parser.add_argument("--preview")
        bind(parser, row)
    edit = commands.TABLE["sidebar_edit"]
    if edit["socket"]:
        canonical = {row["cli"] for row in commands.TABLE.values()}
        for operation in edit["inputSchema"]["properties"]["operation"]["enum"]:
            spelling = operation.replace(".", " ")
            if spelling in canonical:
                continue
            parser = existing[spelling]
            bind(parser, edit)
            parser.set_defaults(operation=operation)


def arguments_for(row, args):
    schema = row["inputSchema"]
    fields = schema["properties"]
    values = vars(args).copy()
    if values.get("focus") and ("focus" not in fields or values.get("background")):
        raise ValueError()
    if "background" in fields:
        values["background"] = not args.focus
    if "dry_run" in fields:
        if args.apply and args.dry_run:
            raise ValueError()
        if args.apply or args.dry_run or row["name"] in ("close_duplicates", "sleep_idle"):
            values["dry_run"] = not args.apply
        else:
            values.pop("dry_run", None)
    elif values.get("dry_run"):
        raise ValueError()
    result = {key: values[key] for key in fields if values.get(key) is not None}
    if row["name"] == "run_command" and (bool(args.name) == args.list or args.list and args.focus):
        raise ValueError("Give a command name or --list")
    if row["name"] == "split_tabs" and (args.separate != (len(args.tabs) == 1) or len(set(args.tabs)) != len(args.tabs)):
        raise ValueError("Give two or three distinct tabs or --separate TAB")
    if row["name"] == "power":
        result.pop("watch", None)
    commands.validate(result, schema)
    if row["name"] in ("open_download", "reveal_download") and ("/" in result["id"] or "\\" in result["id"]):
        raise ValueError()
    if "url" in result:
        web_url(result["url"])
    if row["name"] == "config_set":
        parsed = json.loads(result["value"], object_pairs_hook=control.unique_object)
        json.dumps(parsed, allow_nan=False, ensure_ascii=False).encode()
    if "operation" in result:
        operation = result["operation"]
        allowed, required = OPERATIONS[operation]
        supplied = result.keys() - {"operation", "dry_run"}
        if supplied - allowed or required - supplied - {"tabs"}:
            raise ValueError()
        if operation == "tab.move" and len(supplied & {"toGroup", "toFolder", "toWindow", "toProfile"}) != 1:
            raise ValueError()
        if operation == "tab.reorder" and len(supplied & {"before", "after"}) != 1:
            raise ValueError()
    return result


def check_listing(result, sections):
    count = result.get("blockedProfiles")
    if type(count) is not int or count < 0 or result.keys() != set(sections) | {"blockedProfiles"}:
        raise control.ControlError("protocol")
    for section in sections:
        if not isinstance(result[section], list):
            raise control.ControlError("protocol")
        for item in result[section]:
            if not isinstance(item, dict) or any(item.get(k) for k in ("private", "isPrivate", "incognito", "isIncognito", "blocked")):
                raise control.ControlError("protocol")
            for field in ("profileId", "id"):
                if field in item and not normal_profile({"id": item[field]}):
                    raise control.ControlError("protocol")
    return count


def format_result(kind, result, args):
    if kind == "diagnostic":
        return "Untrusted page data\n" + result["summary"]
    if kind == "power":
        return format_power(result)
    if kind == "elements":
        rows = "\n".join("  ".join(tab_memory.clean(row[key]) for key in ("ref", "role", "name", "state"))
                       for row in result["elements"]) or "(none)"
        return "Untrusted page data\n" + rows
    if kind in ("requests", "messages"):
        return "\n".join(json.dumps(item, ensure_ascii=False) for item in result[kind]) or "(none)"
    if kind == "evaluation":
        value = result["value"]
        return value if isinstance(value, str) else json.dumps(value, ensure_ascii=False)
    if kind in COLLECTIONS or kind == "sidebar":
        sections = SECTIONS if kind == "sidebar" else (kind,)
        if kind == "sidebar" and "parkedPins" in result:
            sections = (*sections, "parkedPins")
        count = check_listing(result, sections)
        if kind == "sidebar":
            text = sidebar.format_text(result)
        elif kind == "tabs" and args.cpu:
            text = tab_memory.table(result[kind], args.full, cpu=True)
        elif kind == "tabs" and args.memory and all(tab_memory.valid_row(row) for row in result[kind]):
            text = tab_memory.table(result[kind], args.full)
        elif kind == "downloads":
            text = "\n".join("  ".join(tab_memory.clean(str(cell)) for cell in (
                item["id"], item.get("filename") or item.get("name"), item.get("state") or item.get("status"),
                item.get("url")) if cell) for item in result[kind]) or "(none)"
        else:
            text = inventory.format_text(result[kind])
        if count:
            text += f"\n{count} blocked profile" + ("s" if count != 1 else "")
        return text
    if kind in ("url", "text"):
        if args.command == "bug":
            if result.keys() != {"url"} or not isinstance(result["url"], str):
                raise control.ControlError("protocol")
            web_url(result["url"])
        return result[kind]
    if kind == "page":
        if result.keys() != {"title", "url", "text", "truncated"} or type(result["truncated"]) is not bool:
            raise control.ControlError("protocol")
        if not all(isinstance(result[key], str) for key in ("title", "url", "text")):
            raise control.ControlError("protocol")
        return result["text"]
    if kind in ("png", "pdf"):
        return result["data"]
    if kind == "image":
        if result.keys() != {"mimeType", "data"} or result["mimeType"] != "image/png" or not isinstance(result["data"], str):
            raise control.ControlError("protocol")
        if not base64.b64decode(result["data"], validate=True):
            raise control.ControlError("protocol")
        return result["data"]
    if kind == "setting":
        source = result.get("source")
        if result.keys() - {"source"} != {"key", "value"} or result["key"] != args.key or source not in (None, "config.json"):
            raise control.ControlError("protocol")
        return json.dumps(result["value"], ensure_ascii=False) + ("  (config.json)" if source else "")
    if kind == "settings":
        overrides = result.get("overridden", [])
        if (result.keys() - {"overridden"} != {"settings"} or not isinstance(result["settings"], dict)
                or not isinstance(overrides, list) or not all(key in result["settings"] for key in overrides)):
            raise control.ControlError("protocol")
        result = {key: f"{value}  (config.json)" if key in overrides else value for key, value in result["settings"].items()}
    if kind == "receipt" and type(result.get("success")) is not bool:
        raise control.ControlError("protocol")
    if getattr(args, "control_command", None) == "run_command" and getattr(args, "list", False):
        return "\n".join("\t".join((tab_memory.clean(item["name"]), tab_memory.clean(item["title"]),
                                    tab_memory.clean(item["shortcut"]), "available" if item["available"] else "disabled"))
                         for item in result["commands"]) or "(none)"
    lines = [f"{tab_memory.clean(key)}  {tab_memory.clean(str(value))}" for key, value in result.items()]
    bulk = getattr(args, "control_command", None) in ("close_duplicates", "sleep_idle")
    preview = getattr(args, "dry_run", False) or (bulk and not args.apply)
    if kind == "receipt" and result.get("dryRun", preview):
        lines.insert(0, "Dry run:")
    return "\n".join(lines) or "(none)"


def format_power(result):
    def reading(value):
        if value is None:
            return "unavailable"
        mw = round(value)
        if mw <= 1000:
            return f"{mw} mW"
        return f"{mw / 1000:.3f}".rstrip("0").rstrip(".") + " W"

    count = result["blockedProfiles"]
    seconds = result["seconds"]
    duration = "(sample interrupted by sleep)"
    if seconds is not None:
        duration = "over " + f"{seconds:.2f}".rstrip("0").rstrip(".") + " s"
    lines = [f"Solara  {reading(result['totalMW'])} {duration}",
             "    ".join(f"{label}  {reading(result[key])}" for label, key in
                         (("App", "appMW"), ("Tabs", "tabsMW"), ("Helpers", "helpersMW")))]
    if result.get("otherRenderersIncluded"):
        lines.append(f"Extensions and embedded frames  {reading(result['otherRenderersMW'])}")
    elif result.get("otherRenderersIncluded") is False:
        lines.append("Extensions and embedded frames not counted.")
    for group in result["groups"]:
        check_listing({"tabs": group["tabs"], "blockedProfiles": count}, ("tabs",))
        names = [tab_memory.clean(tab.get("title") or tab.get("url") or tab["id"]) for tab in group["tabs"]]
        lines.append(f"  {reading(group['mW'])}  " + " + ".join(names))
    missing = result.get("unmeasuredProcesses", 0)
    if missing:
        lines.append(f"{missing} process{'es' if missing != 1 else ''} not measured.")
    reason = result.get("unavailableReason")
    if reason == "zeroEnergyCounter":
        lines.append("macOS returned a zero energy count. Power is unavailable.")
    elif result["totalMW"] is None and reason != "sleep":
        lines.append("App energy unavailable.")
    if reason == "missingRenderer":
        lines.append("Renderer IDs are unavailable for one or more tabs.")
    lines.append("Screen not counted.")
    if count:
        lines.append(f"{count} blocked profile" + ("s" if count != 1 else ""))
    return "\n".join(lines)


def run(args):
    if getattr(args, "control_command", None) != "power" or not args.watch:
        return run_once(args)
    try:
        while True:
            status = run_once(args)
            if status:
                return status
            sys.stdout.flush()
    except (KeyboardInterrupt, BrokenPipeError):
        return 0


def run_once(args):
    name = getattr(args, "control_command", None)
    try:
        if args.raycast and (name not in RAYCAST or not args.json):
            raise control.ControlError("denied")
        row = commands.TABLE[name]
        try:
            arguments = arguments_for(row, args)
        except (ValueError, RecursionError, control.ControlError):
            raise control.ControlError("invalid_arguments") from None
        if args.raycast and name == "sidebar_edit" and arguments.get("operation") != "group.rename":
            raise control.ControlError("denied")
        if args.raycast and name in ("delete_group", "close_duplicates", "sleep_idle") and args.apply and "preview" not in arguments:
            raise control.ControlError("denied")
        if "fileExtension" in row:
            try:
                diagnostics.prepare(args, arguments)
            except (OSError, ValueError, RecursionError):
                raise control.ControlError("invalid_arguments", "Check the output path and recording options.") from None
        recording = name in ("heap_snapshot", "cpu_profile") and args.output
        if recording:
            result = control.call(name, arguments, data_root(args.data_dir), save_recording=lambda fd: diagnostics.export(args, fd))
        else:
            result = control.call(name, arguments, data_root(args.data_dir), raycast=args.raycast)
        if name == "performance" and args.output:
            try:
                diagnostics.save(args, result)
            except (OSError, ValueError):
                raise control.ControlError("invalid_arguments", "Could not save the recording. Check the destination and --overwrite.") from None
        try:
            text = format_result(row["result"], result, args)
        except (KeyError, TypeError, AttributeError, ValueError):
            raise control.ControlError("protocol") from None
        if args.json:
            terminal.emit(json.dumps(result, ensure_ascii=False))
        else:
            terminal.emit(text)
            if row["result"] in ("requests", "messages") and (result["overflow"] or result["incomplete"]):
                loss = f"{result['overflow']} overflow and {result['incomplete']} incomplete"
                print(f"Sample covered {result['coverageMs']} ms with {loss}.", file=sys.stderr)
            if result.get("truncated"):
                print("Element list was truncated." if row["result"] == "elements" else "Page text was truncated.", file=sys.stderr)
        return 0
    except OverflowError:
        print("Cannot display the result.", file=sys.stderr)
        return 1
    except control.ControlError as error:
        print(str(error), file=sys.stderr)
        return 1 if error.code == "page_error" else 2
