import json
import plistlib
import subprocess
import sys
import time
from pathlib import Path

from solara_cli import control, terminal
from solara_cli.endpoint import data_root


def register(commands):
    parser = commands.add_parser("update", help="Check for or stage a Solara update", allow_abbrev=False)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--check", action="store_true", help="Check without downloading")
    modes.add_argument("--restart", action="store_true", help="Restart after staging")
    parser.add_argument("--yes", action="store_true", help="Confirm restart without prompting")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--data-dir", metavar="DIR")


def clear(progress):
    if progress and sys.stderr.isatty():
        print("\r\033[K", end="", file=sys.stderr, flush=True)
        return ""
    return progress


def reopen(result):
    bundle = Path(result["bundle"])
    if not bundle.is_absolute() or bundle.suffix != ".app":
        raise control.ControlError("protocol")
    deadline = time.monotonic() + 120
    while time.monotonic() < deadline:
        try:
            with (bundle / "Contents/Info.plist").open("rb") as stream:
                info = plistlib.load(stream)
        except (OSError, plistlib.InvalidFileException):
            info = {}
        if info.get("CFBundleVersion") == result["build"]:
            flags = [] if result["frontmost"] == "yes" else ["-g"]
            try:
                subprocess.run(["/usr/bin/open", *flags, str(bundle)], timeout=15, check=True, stderr=subprocess.DEVNULL)
            except (OSError, subprocess.SubprocessError):
                raise control.ControlError("internal") from None
            return
        time.sleep(.25)
    raise control.ControlError("timeout")


def run(args):
    if args.raycast:
        print(control.ControlError("denied"), file=sys.stderr)
        return 2
    if args.yes and not args.restart:
        print("--yes requires --restart.", file=sys.stderr)
        return 2
    if args.restart and not args.yes and not sys.stdin.isatty():
        print("Restart requires a terminal or --yes.", file=sys.stderr)
        return 2
    root = data_root(args.data_dir)
    progress = ""
    try:
        options = {"preview": True} if args.restart else {}
        result = control.call("update_check" if args.check else "update", options, root)
        deadline = time.monotonic() + 540
        while result.get("status") in ("checking", "downloading"):
            if time.monotonic() >= deadline:
                raise control.ControlError("timeout")
            message = result["status"].capitalize() + "…"
            if message != progress:
                if sys.stderr.isatty():
                    print("\r\033[K" + message, end="", file=sys.stderr, flush=True)
                elif not progress:
                    print(message, end="", file=sys.stderr, flush=True)
                progress = message
            time.sleep(.4)
            result = control.call("update_status", options, root)
        progress = clear(progress)
        if args.restart and result.get("status") == "staged":
            counts = result["interruptions"]
            summary = ", ".join(f"{name}: {count}" for name, count in counts.items()) or "none known"
            print((" " if progress else "") + "Interruptions: " + summary, end="", file=sys.stderr)
            progress = "prompt"
            if not args.yes:
                print(". Restart Solara? [y/N] ", file=sys.stderr, end="", flush=True)
            if args.yes or sys.stdin.readline().strip().lower() in ("y", "yes"):
                result = control.call("update_restart", {"build": result["build"]}, root)
                if result.get("status") == "restarting":
                    reopen(result)
        status = result["status"]
        messages = {
            "available": "New build available: " + str(result.get("build", "")),
            "current": "Already current.",
            "staged": "Update staged. It will install at the next quit.",
            "restarting": "Restart requested.",
            "failed": "Update failed. Check your connection and try again.",
            "unavailable": "Updates are unavailable for this build.",
        }
        message = messages[status]
        failed = status in ("failed", "unavailable")
        if args.json:
            terminal.emit(json.dumps(result, ensure_ascii=False))
        elif failed:
            print((" " if progress else "") + message, file=sys.stderr, end="")
            progress = "error"
        else:
            terminal.emit(f"Solara {result['version']} ({result['channel']}). {message}")
        return 2 if failed else 0
    except (control.ControlError, KeyError, TypeError, AttributeError) as error:
        if progress != "prompt":
            progress = clear(progress)
        message = str(error if isinstance(error, control.ControlError) else control.ControlError("protocol"))
        print((" " if progress else "") + message, file=sys.stderr)
        progress = ""
        return 2
    finally:
        if progress:
            print(file=sys.stderr)
