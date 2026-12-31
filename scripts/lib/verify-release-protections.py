from contextlib import contextmanager
import argparse
import plistlib
import re
import subprocess
import sys
from pathlib import Path

APP = {
    "com.apple.application-identifier",
    "com.apple.developer.team-identifier",
    "com.apple.developer.web-browser.public-key-credential",
    "com.apple.developer.icloud-container-identifiers",
    "com.apple.developer.icloud-container-environment",
    "com.apple.developer.icloud-services",
    "com.apple.developer.ubiquity-container-identifiers",
    "com.apple.developer.ubiquity-kvstore-identifier",
    "com.apple.security.automation.apple-events",
    "com.apple.security.device.audio-input",
    "com.apple.security.device.bluetooth",
    "com.apple.security.device.camera",
    "com.apple.security.device.usb",
    "com.apple.security.personal-information.calendars",
    "com.apple.security.personal-information.location",
    "keychain-access-groups",
}
JIT = {"com.apple.security.cs.allow-jit"}
MACH = {magic.to_bytes(4, order) for order in ("big", "little")
        for magic in (0xfeedface, 0xfeedfacf, 0xcafebabe, 0xcafebabf)}
LIBRARIES = {"LC_LOAD_DYLIB", "LC_LOAD_WEAK_DYLIB", "LC_REEXPORT_DYLIB", "LC_LOAD_UPWARD_DYLIB",
             "LC_LAZY_LOAD_DYLIB", "LC_ID_DYLIB", "LC_LOAD_DYLINKER", "LC_LOADFVMLIB"}


@contextmanager
def collect(errors, label):
    try:
        yield
    except Exception as error:
        errors.append(f"{label}: {error}")


def finish(errors):
    if errors:
        raise ValueError("\n".join(errors))


def inventory(app, errors=None):
    failures = [] if errors is None else errors
    contents = app / "Contents"
    paths = {contents / "Helpers/solara-mcp": set()}

    def bundle(path, name, allowed):
        paths[path] = paths[path / "Contents/MacOS" / name] = allowed

    def framework(name):
        path = contents / "Frameworks" / (name + ".framework")
        current = path / "Versions/Current"
        with collect(failures, path):
            target = current.resolve(strict=True)
            if target.parent != path / "Versions":
                raise ValueError(f"unexpected framework version path: {target}")
            current = target
        paths[path] = paths[current / name] = set()
        return current

    bundle(app, "Solara", APP)
    bundle(contents / "PlugIns/DockTile.plugin", "DockTile", set())
    chrome = framework("Chromium Framework")
    for variant in ("", "Renderer", "GPU", "Alerts", "Aperitif", "Aperitif Renderer", "Aperitif GPU", "Aperitif Alerts"):
        name = "Solara Helper" + (f" ({variant})" if variant else "")
        allowed = JIT if variant in ("Renderer", "GPU", "Aperitif Renderer", "Aperitif GPU") else set()
        bundle(chrome / "Helpers" / (name + ".app"), name, allowed)
    for name in ("app_mode_loader", "chrome_crashpad_handler", "web_app_shortcut_copier"):
        paths[chrome / "Helpers" / name] = set()
    for name in ("libEGL", "libGLESv2", "libaperitif", "librenderer", "libvk_swiftshader", "libvulkan", "liboptimization_guide_internal"):
        paths[chrome / "Libraries" / (name + ".dylib")] = set()
    sparkle = framework("Sparkle")
    paths[sparkle / "Autoupdate"] = {"com.apple.application-identifier"}
    bundle(sparkle / "Updater.app", "Updater", set())
    for name in ("Downloader", "Installer"):
        bundle(sparkle / "XPCServices" / (name + ".xpc"), name, set())
    if errors is None:
        finish(failures)
    return paths


def inside(path, root):
    return path == root or root in path.parents


def check_reference(app, binary, value, rpath):
    prefix, _, tail = value.partition("/")
    if prefix == "@rpath" and not rpath and tail and ".." not in tail.split("/") and not tail.startswith("/"):
        return
    if value.startswith(("/usr/lib/", "/System/Library/")) and ".." not in value.split("/"):
        return
    if prefix == "@loader_path":
        base = binary.parent
    elif prefix == "@executable_path":
        executable = binary.parent.name in ("MacOS", "Helpers") or binary.name == "Autoupdate"
        base = binary.parent if executable else app / "Contents/MacOS"
    else:
        raise ValueError(f"external or unsupported load path {value}")
    if not inside((base / tail).resolve(), app):
        raise ValueError(f"load path escapes bundle: {value}")


def check_loads(app, binary, output):
    blocks = re.split(r"(?m)^Load command \d+\s*$", output)[1:]
    errors = []
    if len(blocks) != len(re.findall(r"(?m)^\s*cmd\s+", output)):
        errors.append("unreadable Mach-O commands")
    signed = False
    for index, block in enumerate(blocks):
        with collect(errors, f"load command {index}"):
            command = re.search(r"(?m)^\s*cmd (LC_\w+)\s*$", block)
            if not command or command[1] == "LC_DYLD_ENVIRONMENT":
                raise ValueError("invalid or unsafe load command")
            if command[1] == "LC_CODE_SIGNATURE":
                signed = True
            if command[1] in LIBRARIES or command[1] == "LC_RPATH":
                field = re.search(r"(?m)^\s*(?:path|name) (.+) \(offset \d+\)\s*$", block)
                if not field:
                    raise ValueError(f"unreadable {command[1]}")
                check_reference(app, binary, field[1], command[1] == "LC_RPATH")
    if not signed:
        errors.append("missing signed Mach-O load commands")
    finish(errors)


def check_signature(details, data, allowed):
    errors = []
    flags = re.search(r"\bflags=0x[\da-fA-F]+\(([^)]*)\)", details)
    if not flags or "runtime" not in flags[1].split(","):
        errors.append("hardened runtime missing")
    with collect(errors, "entitlements"):
        grants = plistlib.loads(data) if data else {}
        if not isinstance(grants, dict):
            raise ValueError("malformed entitlements")
        if {"get-task-allow", "com.apple.security.get-task-allow"} & grants.keys():
            errors.append("get-task-allow is forbidden")
        if "com.apple.security.cs.disable-library-validation" in grants:
            errors.append("library validation disabled")
        extra = grants.keys() - allowed
        if extra:
            errors.append(f"unexpected entitlements: {sorted(extra)}")
    finish(errors)

def output(*args):
    return subprocess.run(args, check=True, capture_output=True, timeout=30).stdout.decode()


def inspect_code(app, path, allowed):
    binary = path
    if path.is_dir():
        info = path / ("Resources" if path.suffix == ".framework" else "Contents") / "Info.plist"
        name = plistlib.loads(info.read_bytes())["CFBundleExecutable"]
        binary = ((path if path.suffix == ".framework" else path / "Contents/MacOS") / name).resolve(strict=True)
        if not inside(binary, path) or not binary.is_file():
            raise ValueError("invalid bundle executable")
    arches = output("lipo", "-archs", binary).split()
    if not arches:
        raise ValueError("no architectures")
    errors = []
    for arch in arches:
        with collect(errors, f"{arch} signature"):
            signature = subprocess.run(["codesign", "-dvv", "--arch", arch, "--entitlements", "-", "--xml", path],
                                       capture_output=True, check=True, timeout=30)
            check_signature(signature.stderr.decode(), signature.stdout, allowed)
        if path == binary:
            with collect(errors, f"{arch} loads"):
                check_loads(app, binary, output("otool", "-m", "-arch", arch, "-l", binary))
    finish(errors)

def verify(app):
    app = app.resolve(strict=True)
    errors = []
    paths = inventory(app, errors)

    def inspect(path):
        if path.is_symlink():
            target = path.resolve(strict=True)
            if not inside(target, app):
                raise ValueError(f"symlink leaves bundle: {path}")
            if path in paths or (target.is_file() and target.stat().st_mode & 0o111 and
                                 (path.name != target.name or path.parent.suffix != ".framework")):
                raise ValueError(f"unexpected executable symlink: {path}")
            return
        if path.is_dir():
            code = path == app or path.suffix in (".app", ".framework", ".plugin", ".xpc", ".appex")
        elif path.is_file():
            with path.open("rb") as stream:
                code = stream.read(4) in MACH or path.stat().st_mode & 0o111 or path.suffix == ".dylib"
        else:
            raise ValueError(f"unexpected file type: {path}")
        if code or path in paths:
            if path not in paths:
                raise ValueError(f"unknown executable or bundle: {path}")
            inspect_code(app, path, paths[path])

    def visit(path):
        with collect(errors, path):
            inspect(path)
        with collect(errors, path):
            if not path.is_symlink() and path.is_dir():
                for child in path.iterdir():
                    visit(child)

    visit(app)
    finish(errors)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("app", type=Path)
    try:
        verify(parser.parse_args().app)
    except (OSError, ValueError, RuntimeError) as error:
        sys.exit(f"release protections: {error}")
    print("Verified signed bundle protections")
