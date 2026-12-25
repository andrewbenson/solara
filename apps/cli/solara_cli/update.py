import json
import plistlib
import subprocess
import sys
import time
from pathlib import Path

from solara_cli import control, terminal
from solara_cli.endpoint import data_root
from solara_cli.update_progress import Progress, clean, printable, summary


def register(commands):
    parser = commands.add_parser("update", help="Check for or stage a Solara update", allow_abbrev=False)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--check", action="store_true", help="Check without downloading")
    modes.add_argument("--restart", action="store_true", help="Restart after staging")
    parser.add_argument("--yes", action="store_true", help="Confirm restart without prompting")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--data-dir", metavar="DIR")


def confirm(action, counts, yes):
    interruptions = ", ".join(f"{name}: {count}" for name, count in counts.items() if count) or "none known"
    print("Interruptions: " + interruptions, end="\n" if yes else "", file=sys.stderr)
    if yes:
        return True
    print(f". {action} Solara? [y/N] ", file=sys.stderr, end="", flush=True)
    return sys.stdin.readline().strip().lower() in ("y", "yes")


def reopen(result, progress=None, socket=None, running=None):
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
        replaced = info.get("CFBundleVersion") == result["build"]
        if progress and progress.stage == "Quitting" and (replaced or socket is None or not socket.exists()):
            progress.show("Installing")
        if replaced:
            if running and running():
                return
            if progress:
                progress.show("Reopening")
            flags = [] if result["frontmost"] == "yes" else ["-g"]
            try:
                subprocess.run(["/usr/bin/open", *flags, str(bundle)], timeout=15, check=True, stderr=subprocess.DEVNULL)
            except (OSError, subprocess.SubprocessError):
                raise control.ControlError("internal") from None
            return
        time.sleep(.25)
    raise control.ControlError("timeout")


def refresh_command(version, progress, package=None, wait=30):
    package = package or Path(__file__).resolve()
    folder = next((path for path in package.parents if path.parent.name == "CLI" or (path / ".leases").is_dir()), None)
    if not folder or not version:
        return True
    current = folder.parent / "current"

    def linked():
        try:
            return current.readlink().name
        except OSError:
            return None

    if linked() != folder.name:
        return True
    progress.show("Updating the solara command")
    deadline = time.monotonic() + wait
    while linked() != version:
        if time.monotonic() >= deadline:
            return False
        time.sleep(.25)
    return True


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
    with Progress(args.json) as progress:
        try:
            return update(args, root, progress)
        except KeyboardInterrupt:
            stage = progress.stage
            progress.finish()
            message = "The download continues in Solara." if stage in ("Downloading", "Unpacking") else "Interrupted."
            print(message, file=sys.stderr)
            return 130
        except (control.ControlError, KeyError, TypeError, AttributeError, ValueError) as error:
            stage = progress.stage
            progress.finish()
            if not isinstance(error, control.ControlError):
                error = control.ControlError("protocol")
            if args.json:
                terminal.emit(json.dumps({"status": "failed", "stage": stage.lower(), "error": error.code}))
            print((stage + " failed. " if stage else "") + str(error), file=sys.stderr)
            return 2


def update(args, root, progress):
    options = {"preview": True} if args.restart else {}
    progress.show("Checking", delay=True)
    result = control.call("update_check" if args.check else "update", options, root)
    deadline = time.monotonic() + 540
    announced = False
    while result["status"] in ("checking", "downloading"):
        stage = "Checking"
        if result["status"] == "downloading":
            stage = "Unpacking" if result.get("stage") == "unpacking" else "Downloading"
            if not announced and not args.json and not args.check and result.get("newVersion"):
                progress.finish()
                print(summary(result, sys.stderr), file=sys.stderr, flush=True)
                announced = True
        progress.show(stage, result)
        now = time.monotonic()
        numbered = result.get("received") is not None or result.get("fraction") is not None
        if now >= deadline or (numbered and now - progress.changed >= 60):
            raise control.ControlError("timeout", "Progress stalled. Check your connection and run solara update again.")
        time.sleep(.25)
        result = control.call("update_status", options, root)

    refreshed = True
    last = progress.stage
    staged = result["status"] == "staged"
    if staged and last == "Downloading" and result.get("stage") == "unpacking":
        progress.show("Unpacking", result)
    progress.finish(staged)
    if staged and not announced and not args.json and not args.check and result.get("newVersion"):
        print(summary(result, sys.stderr), file=sys.stderr)
    if args.restart and staged:
        if confirm("Restart", result["interruptions"], args.yes):
            last = "Quitting"
            progress.show(last)
            result = control.call("update_restart", {"build": result["build"]}, root)
            if result["status"] == "restarting":
                if progress.quiet:
                    reopen(result)
                else:
                    reopen(result, progress, root / control.PROTOCOL["directory"] / control.PROTOCOL["socket"])
                refreshed = refresh_command(clean(result.get("newVersion")), progress)
                progress.finish()
    elif progress.quiet and last:
        print(last, file=sys.stderr)

    status = result["status"]
    failed = status in ("failed", "unavailable")
    if args.json:
        terminal.emit(json.dumps(result, ensure_ascii=True))
    elif failed:
        if result.get("stage") in ("downloading", "unpacking") and last != "Quitting":
            last = result["stage"].capitalize()
        message = {
            "Checking": "Check your connection and try again.",
            "Downloading": "Check your connection and run solara update again.",
            "Unpacking": "Check free disk space and run solara update again.",
            "Quitting": "Check Solara for a quit prompt and try again.",
        }.get(last, "Try again.")
        print(f"{last} failed. {message}" if status == "failed" else "Updates are unavailable for this build.", file=sys.stderr)
    elif status == "restarting":
        version = clean(result.get("newVersion"))
        link = clean(result.get("notesLink"), 2048)
        message = f"Solara {version} is open." if version else "Solara is open."
        if not refreshed:
            message += "\nThe solara command is still updating. Check it with solara --version in a minute."
        if link.startswith(("https://", "http://")):
            message += "\n" + link
        terminal.emit(printable(sys.stdout, message))
    elif status == "current":
        terminal.emit(printable(sys.stdout, f"Solara {clean(result['version'])} ({clean(result['channel'])}). Already current."))
    elif status in ("available", "staged"):
        if args.check or not staged:
            terminal.emit(summary(result, sys.stdout, True) or f"New build available: {clean(result.get('build'))}")
        if staged:
            terminal.emit("Ready. It installs the next time you quit Solara.")
    else:
        raise control.ControlError("protocol")
    return 2 if failed else 0
