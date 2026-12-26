import json
import os
import stat
import tempfile
from pathlib import Path

from solara_cli import commands, control


LIMIT = 262144


def options(parser, row):
    parser.add_argument("--output", metavar="FILE", help="Save owner-only " + row["fileExtension"] + " data containing page contents.")
    parser.add_argument("--overwrite", action="store_true", help="Replace the output file if present.")


def prepare(args, arguments):
    if args.overwrite and not args.output:
        raise ValueError()
    if args.output is not None:
        suffix = commands.TABLE[args.control_command]["fileExtension"]
        if not args.output or (suffix != ".json" and not args.output.endswith(suffix)):
            raise ValueError()
        if not args.overwrite and os.path.lexists(args.output):
            raise control.ControlError("invalid_arguments", "Output exists. Use --overwrite to replace it.")
        if args.control_command == "performance":
            arguments["artifact"] = True


def save(args, result):
    value = result.pop("artifact", None)
    if not isinstance(value, dict) or not isinstance(value.get("traceEvents"), list):
        raise control.ControlError("protocol")
    data = json.dumps(value, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode()
    if len(data) > LIMIT:
        raise control.ControlError("too_large")
    publish(args, lambda stream: stream.write(data))


def export(args, fd):
    info = os.fstat(fd)
    if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 0
            or stat.S_IMODE(info.st_mode) != 0o600 or not 0 < info.st_size <= 128 * 1024 * 1024):
        raise control.ControlError("protocol")

    def copy(stream):
        offset = 0
        while offset < info.st_size:
            chunk = os.pread(fd, min(1024 * 1024, info.st_size - offset), offset)
            if not chunk:
                raise control.ControlError("protocol")
            stream.write(chunk)
            offset += len(chunk)

    try:
        publish(args, copy)
    except (OSError, ValueError):
        raise control.ControlError("invalid_arguments", "Could not save the recording. Check the destination and --overwrite.") from None


def publish(args, write):
    path = Path(args.output)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
        temporary = Path(stream.name)
        try:
            os.fchmod(stream.fileno(), 0o600)
            write(stream)
            stream.close()
            if args.overwrite:
                os.replace(temporary, path)
            else:
                os.link(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)
