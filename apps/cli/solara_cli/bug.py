import plistlib
import re
import subprocess
from pathlib import Path

from solara_cli import identity


def spotlight_apps() -> list[Path]:
    try:
        query = f"kMDItemCFBundleIdentifier == '{identity.BUNDLE_ID}'"
        out = subprocess.run(["/usr/bin/mdfind", query], capture_output=True, text=True, timeout=5, check=False).stdout
    except (OSError, subprocess.SubprocessError):
        return []
    return [Path(line) for line in out.splitlines() if line.endswith(".app")]


def read_info(app: Path) -> dict | None:
    try:
        with open(app / "Contents" / "Info.plist", "rb") as handle:
            info = plistlib.load(handle)
    except (OSError, plistlib.InvalidFileException, ValueError):
        return None
    return info if isinstance(info, dict) and info.get("CFBundleIdentifier") == identity.BUNDLE_ID else None


def version_key(info: dict) -> tuple:
    def numbers(text):
        return tuple(int(part) if part.isdigit() else 0 for part in re.split(r"[.\-]", str(text)))
    return (numbers(info.get("CFBundleVersion", "")), numbers(info.get("CFBundleShortVersionString", "")))


def installed_info(preferred: list[Path] | None = None, found: list[Path] | None = None) -> dict | None:
    name = f"{identity.PRODUCT}.app"
    for app in [Path("/Applications") / name, Path.home() / "Applications" / name] if preferred is None else preferred:
        info = read_info(app)
        if info is not None:
            return info
    infos = [info for info in map(read_info, spotlight_apps() if found is None else found) if info is not None]
    return max(infos, key=version_key) if infos else None
