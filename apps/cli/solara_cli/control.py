import base64
from contextlib import ExitStack
import json
import os
import re
import secrets
import socket
import stat
import struct
import time
from importlib.resources import files

from solara_cli.commands import TABLE, required_access, validate

PROTOCOL = json.loads(files("solara_cli").joinpath("control.json").read_text(encoding="utf-8"))


class ControlError(Exception):
    def __init__(self, code, message=None):
        self.code = code
        self.detail = message
        super().__init__(message or PROTOCOL["errors"][code])


def refusal(name, arguments, client):
    level = "Act" if arguments.get("preview") is True else required_access(TABLE[name], arguments).title()
    if name == "scripts_install":
        return "Installing scripts needs Developer for Terminal and every normal profile in Settings > Agents."
    if name == "scripts_uninstall":
        return "Removing scripts needs Allow access from Terminal in Settings > Agents."
    if name == "scripts_list" or TABLE[name].get("result") in ("update", "lifecycle"):
        return f"Solara refused this. It needs {level}: set Settings > Agents > Terminal > Access limit to {level}."
    return (f"Solara refused this. It needs {level} for both {client} and the profile in Settings > Agents. "
            "If both allow it, this item is off limits or just changed.")


def check_private(info, kind):
    if not kind(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise ControlError("unavailable")


def endpoint(root, *, raycast=False):
    directory = root / PROTOCOL["directory"]
    check_private(directory.lstat(), stat.S_ISDIR)
    path = directory / PROTOCOL["socket"]
    check_private(path.lstat(), stat.S_ISSOCK)
    credential = "raycast.key" if raycast else PROTOCOL["credential"]
    fd = os.open(directory / credential, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        check_private(info, stat.S_ISREG)
        if info.st_nlink != 1:
            raise ControlError("unauthorized")
        key = stream.read(1025)
    if not 16 <= len(key) <= 1024 or any(c < 33 or c > 126 for c in key):
        raise ControlError("unauthorized")
    return str(path), key.decode("ascii")


def remaining(deadline):
    seconds = deadline - time.monotonic()
    if seconds <= 0:
        raise ControlError("timeout")
    return seconds


def receive(conn, size, deadline, *, wait_header=False):
    data = bytearray()
    while len(data) < size:
        conn.settimeout(remaining(deadline))
        chunk = conn.recv(size - len(data))
        if not chunk:
            if wait_header and not data:
                raise ControlError("protocol", "Wait interrupted. Check the tab, the page and access in Settings > Agents.")
            raise ControlError("protocol")
        data.extend(chunk)
    return data


def unique_object(pairs):
    obj = dict(pairs)
    if len(pairs) != len(obj):
        raise ControlError("protocol")
    return obj


def decode(body, request_id, command=None):
    try:
        reply = json.loads(body.decode("utf-8"), object_pairs_hook=unique_object)
        json.dumps(reply, allow_nan=False, ensure_ascii=False).encode()
    except (ValueError, RecursionError):
        raise ControlError("protocol") from None
    if not isinstance(reply, dict) or reply.get("id") != request_id:
        raise ControlError("protocol")
    if type(reply.get("version")) is not int or reply["version"] != PROTOCOL["version"]:
        raise ControlError("protocol")
    if reply.keys() == set(PROTOCOL["successFields"]) and isinstance(reply["result"], dict):
        return reply["result"]
    if reply.keys() == set(PROTOCOL["failureFields"]):
        error = reply["error"]
        if command == "run_command" and isinstance(error, dict) and error.keys() == {"code", "reason"} and error["code"] in ("unsupported", "denied"):
            reason = error["reason"]
            if isinstance(reason, str) and 0 < len(reason) <= 256 and reason.isprintable():
                raise ControlError(error["code"], reason)
            raise ControlError("protocol")
        if isinstance(error, dict) and error.keys() == {"code", "commands"}:
            names = error["commands"]
            if error["code"] in ("no_match", "ambiguous") and isinstance(names, list) and len(names) <= 100 and all(isinstance(n, str) for n in names):
                reason = "Unknown" if error["code"] == "no_match" else "Ambiguous"
                raise ControlError(error["code"], reason + " menu command. Close matches " + json.dumps(names))
            raise ControlError("protocol")
        if isinstance(error, dict) and error.keys() == {"code", "matches"} and error["code"] == "ambiguous":
            try:
                validate(error["matches"], TABLE["list_elements"]["outputSchema"])
            except ValueError:
                raise ControlError("protocol") from None
            raise ControlError("ambiguous", PROTOCOL["errors"]["ambiguous"] + " " + json.dumps(error["matches"]))
        if isinstance(error, dict) and error.keys() == {"code"}:
            code = error["code"]
            if isinstance(code, str) and code in PROTOCOL["errors"]:
                raise ControlError(code)
    raise ControlError("protocol")


def wire_name(name, arguments):
    if name not in ("click", "type_text", "capture_element", "fill_form", "wait_tab"):
        return name
    selectors = [arguments.get(key, "") for key in ("selector", "visible", "present")]
    selectors.extend(field["selector"] for field in arguments.get("fields", []))
    return "elements." + name if any(s.startswith(("@", "label=", "text=")) for s in selectors) else name


def call(name, arguments, root, *, raycast=False, save_recording=None, timeout=PROTOCOL["timeoutSeconds"]):
    if name not in TABLE or not isinstance(arguments, dict):
        raise ControlError("invalid_arguments")
    try:
        validate(arguments, TABLE[name]["inputSchema"])
        if name == "new_window" and arguments.get("private") and "profile" in arguments:
            raise ValueError()
        if name == "performance" and arguments.get("reload") and "seconds" in arguments:
            raise ValueError()
        if name == "print_pdf" and not 0 <= arguments.get("last", 20) - arguments.get("first", 1) < 20:
            raise ValueError()
        if name == "scroll_page" and (len(arguments) != 2 or arguments.get("by") == 0):
            raise ValueError()
        if name == "wait_tab" and sum(bool(arguments.get(k)) for k in ("url", "loaded", "present", "visible")) > 1:
            raise ValueError()
        if name == "open_tab" and "search" in arguments and ("url" in arguments or not arguments["search"].strip()):
            raise ValueError()
    except ValueError:
        raise ControlError("invalid_arguments") from None
    deadline = time.monotonic() + timeout
    try:
        path, key = endpoint(root, raycast=raycast)
        request_id = secrets.token_hex(16)
        request = dict(version=PROTOCOL["version"], id=request_id, key=key, command=wire_name(name, arguments), arguments=arguments)
        try:
            body = json.dumps(request, allow_nan=False, ensure_ascii=False).encode()
        except (ValueError, TypeError, RecursionError):
            raise ControlError("invalid_arguments") from None
        if len(body) > PROTOCOL["maxRequestBytes"]:
            raise ControlError("too_large")
        with ExitStack() as stack, socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as conn:
            conn.settimeout(remaining(deadline))
            conn.connect(path)
            conn.settimeout(remaining(deadline))
            conn.sendall(struct.pack(">I", len(body)) + body)
            if save_recording:
                conn.settimeout(remaining(deadline))
                header, descriptors, flags, _ = socket.recv_fds(conn, 4, 1)
                for fd in descriptors:
                    stack.callback(os.close, fd)
                if flags & socket.MSG_CTRUNC or not header:
                    raise ControlError("protocol")
                header += receive(conn, 4 - len(header), deadline)
            else:
                header = receive(conn, 4, deadline, wait_header=name == "wait_tab")
            size, = struct.unpack(">I", header)
            if not 0 < size <= PROTOCOL["maxResponseBytes"]:
                raise ControlError("protocol")
            try:
                result = decode(receive(conn, size, deadline), request_id, name)
            except ControlError as error:
                if error.code != "denied" or error.detail:
                    raise
                message = refusal(name, arguments, "Raycast" if raycast else "Terminal")
                raise ControlError("denied", message) from None
            if name == "new_window" and arguments.get("private") and result.keys() != {"success"}:
                raise ControlError("protocol")
            if "outputSchema" in TABLE[name]:
                try:
                    validate(result, TABLE[name]["outputSchema"])
                    if name in ("capture_page", "capture_element", "print_pdf"):
                        data = base64.b64decode(result["data"], validate=True)
                        magic = b"%PDF-" if name == "print_pdf" else b"\x89PNG\r\n\x1a\n"
                        if len(data) > 2097152 or not data.startswith(magic):
                            raise ValueError()
                except ValueError:
                    raise ControlError("protocol") from None
            if name in ("console", "network"):
                rows = result["messages" if name == "console" else "requests"]
                previous = 0
                if result["coverageMs"] != arguments.get("duration_ms", 1000):
                    raise ControlError("protocol")
                for row in rows:
                    if row["sequence"] <= previous:
                        raise ControlError("protocol")
                    previous = row["sequence"]
                if previous - len(rows) > result["overflow"]:
                    raise ControlError("protocol")
            if name == "network":
                bodies = required_access(TABLE[name], arguments) == "developer"
                for row in result["requests"]:
                    path, _, query = row["url"].partition("?")
                    if not re.fullmatch(r"https?://(?:[a-zA-Z0-9._-]+|\[[0-9a-fA-F:]+\])(?::[0-9]{1,5})?/[^\s#]*", path):
                        raise ControlError("protocol")
                    if query and not re.fullmatch(r"[^#&=\s]*=\[redacted\](?:&[^#&=\s]*=\[redacted\])*", query):
                        raise ControlError("protocol")
                    for field in ("requestBody", "responseBody", "requestHeaders", "responseHeaders"):
                        if field in row and not bodies:
                            raise ControlError("protocol")
                        if field in row and field.endswith("Body") and len(row[field].encode()) > 262144:
                            raise ControlError("protocol")
            if save_recording:
                if len(descriptors) != 1 or name not in ("heap_snapshot", "cpu_profile"):
                    raise ControlError("protocol")
                save_recording(descriptors[0])
            return result
    except TimeoutError:
        raise ControlError("timeout") from None
    except OSError:
        raise ControlError("unavailable") from None
