import json
import subprocess
import sys
import time

from solara_cli import control, identity, terminal, update
from solara_cli.endpoint import _alive, data_root


def register(commands, *, raycast=False):
    start = commands.add_parser("start", help="Open Solara without needing agent access", allow_abbrev=False)
    start.add_argument("--background", action="store_true", help="Open without taking focus")
    start.add_argument("--json", action="store_true")
    for name, summary in (("quit", "Quit Solara normally"), ("restart", "Quit and reopen Solara")):
        listing = {} if raycast else {"help": summary}
        parser = commands.add_parser(name, aliases=["stop"] if name == "quit" else [], **listing,
                                     description=summary + ". Requires owner Terminal access at Act or higher.",
                                     allow_abbrev=False)
        parser.set_defaults(control_command=name)
        parser.add_argument("--yes", action="store_true", help="List interruptions without asking for confirmation")
        parser.add_argument("--json", action="store_true")
        parser.add_argument("--data-dir", metavar="DIR")


def running(timeout=5):
    query = f'ObjC.import("AppKit"); $.NSRunningApplication.runningApplicationsWithBundleIdentifier("{identity.BUNDLE_ID}").count'
    try:
        result = subprocess.run(["/usr/bin/osascript", "-l", "JavaScript", "-e", query],
                                capture_output=True, text=True, timeout=timeout, check=True)
        return int(result.stdout) > 0
    except (OSError, ValueError, subprocess.SubprocessError):
        raise control.ControlError("internal", "Could not check whether Solara is open.") from None


def wait_open(deadline):
    while time.monotonic() < deadline:
        if running(min(5, control.remaining(deadline))):
            return "open", "Solara is open."
        time.sleep(.25)
    raise control.ControlError("timeout", "Solara did not open within 30 seconds.")


def start(background):
    deadline = time.monotonic() + 30
    flags = ["-g"] if background else []
    try:
        subprocess.run(["/usr/bin/open", *flags, "-b", identity.BUNDLE_ID], capture_output=True, timeout=15, check=True)
    except subprocess.CalledProcessError:
        from solara_cli.bug import installed_info

        if installed_info() is None:
            raise control.ControlError("not_found", "Solara isn't installed.") from None
        raise control.ControlError("internal", "Could not open Solara.") from None
    except (OSError, subprocess.SubprocessError):
        raise control.ControlError("internal", "Could not open Solara.") from None
    return wait_open(deadline)


def perform(args):
    if args.raycast:
        raise control.ControlError("denied")
    opened = running()
    if args.command == "start":
        return ("already_open", "Solara is already open.") if opened else start(args.background)
    name = args.control_command
    if not opened:
        return start(False) if name == "restart" else ("already_closed", "Solara isn't open.")
    if not args.yes and not sys.stdin.isatty():
        raise control.ControlError("invalid_arguments", f"{name.title()} requires a terminal or --yes.")
    root = data_root(args.data_dir)
    preview = control.call(name, {}, root)
    pid = preview["pid"]
    instance = preview["instance"]
    if type(pid) is not int or not 1 < pid <= 2147483647 or not isinstance(instance, str) or not instance:
        raise control.ControlError("protocol")
    if not update.confirm(name.title(), preview["interruptions"], args.yes):
        return "cancelled", "Cancelled."
    result = control.call(name, {"instance": instance}, root)
    if result["status"] != "quitting":
        raise control.ControlError("protocol")
    deadline = time.monotonic() + 60
    while _alive(pid):
        if time.monotonic() >= deadline:
            raise control.ControlError("timeout", "Solara is still open. Check Solara for a prompt.")
        time.sleep(.25)
    if name == "quit":
        return "closed", "Solara has quit."
    update.reopen(result, running=running)
    return wait_open(time.monotonic() + 30)


def run(args):
    try:
        status, message = perform(args)
    except (control.ControlError, KeyError, TypeError, AttributeError, ValueError) as error:
        if not isinstance(error, control.ControlError):
            error = control.ControlError("protocol")
        if args.json:
            terminal.emit(json.dumps({"status": "failed", "error": error.code}))
        print(error, file=sys.stderr)
        return 2
    terminal.emit(json.dumps({"status": status}) if args.json else message)
    return 0
