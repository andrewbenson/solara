import os
from pathlib import Path

from solara_cli import identity


def data_root(data_dir: str | None = None) -> Path:
    root = data_dir or os.environ.get("SOLARA_DATA_DIR")
    return Path(root).expanduser() if root else installed_data_dir()


def installed_data_dir() -> Path:
    return Path.home() / "Library" / "Application Support" / identity.BUNDLE_ID


def _alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return False
    return True
