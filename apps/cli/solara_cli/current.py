import json
import sys
import unicodedata

from solara_cli import control
from solara_cli.commands import TABLE
from solara_cli.endpoint import data_root

BIDI_CONTROLS = "\u202a\u202b\u202c\u202d\u202e\u2066\u2067\u2068\u2069"


def add_parser(commands):
    current = commands.add_parser("current", help="print the current tab's URL or text")
    fields = current.add_subparsers(dest="field", required=True)
    for row in TABLE.values():
        if row["cli"].startswith("current "):
            parser = fields.add_parser(row["result"], help=row["title"])
            parser.set_defaults(control_command=row["name"])
            parser.add_argument("--data-dir", metavar="DIR", help="use this app data directory")
            parser.add_argument("--json", action="store_true", help="print the app's JSON result")


def terminal_safe(text):
    return "".join(c for c in text if c in "\n\t" or not (unicodedata.category(c) == "Cc" or c in BIDI_CONTROLS))


def run(args):
    try:
        result = control.call(args.control_command, {}, data_root(args.data_dir))
        value = result[args.field]
        output = json.dumps(result, ensure_ascii=False) if args.json else value
        if sys.stdout.isatty():
            output = terminal_safe(output)
        print(output, end="" if output.endswith("\n") else "\n")
        if not args.json and result.get("truncated"):
            print("Page text was truncated.", file=sys.stderr)
        return 0
    except control.ControlError as error:
        print(str(error), file=sys.stderr)
        return 2
