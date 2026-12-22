import json
import sys

from solara_cli import control
from solara_cli.commands import TABLE
from solara_cli.endpoint import data_root


def add_parser(commands):
    current = commands.add_parser("current", help="print the current tab's URL or text")
    fields = current.add_subparsers(dest="field", required=True)
    for row in TABLE.values():
        if row["cli"].startswith("current "):
            parser = fields.add_parser(row["result"], help=row["title"])
            parser.set_defaults(control_command=row["name"])
            parser.add_argument("--data-dir", metavar="DIR", help="use this app data directory")
            parser.add_argument("--json", action="store_true", help="print the app's JSON result")


def run(args):
    try:
        result = control.call(args.control_command, {}, data_root(args.data_dir))
        value = result[args.field]
        if args.json:
            print(json.dumps(result, ensure_ascii=False))
        else:
            print(value, end="" if value.endswith("\n") else "\n")
            if result.get("truncated"):
                print("Page text was truncated.", file=sys.stderr)
        return 0
    except control.ControlError as error:
        print(str(error), file=sys.stderr)
        return 2
