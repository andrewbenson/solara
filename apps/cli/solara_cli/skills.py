import json
import os
import shutil
import tempfile
from pathlib import Path

from solara_cli import identity

HEADER = f"---\nname: {identity.COMMAND}\n"
TARGETS = {
    "general": (".agents/skills", ".agents/skills"),
    "codex": (".agents/skills", ".agents/skills"),
    "claude-code": (".claude/skills", ".claude/skills"),
    "cursor": (".cursor/skills", ".cursor/skills"),
    "opencode": (".config/opencode/skills", ".opencode/skills"),
}


def skill_source() -> Path:
    return Path(__file__).resolve().parent / "skill"


def is_ours(folder: Path) -> bool:
    try:
        file = folder / "SKILL.md"
        if folder.is_symlink() or file.is_symlink() or not file.is_file() or file.stat().st_nlink != 1:
            return False
        head = file.read_text(encoding="utf-8")[:200]
    except (OSError, UnicodeError):
        return False
    return head.startswith(HEADER)


def destination(target: str, project: bool) -> Path:
    user_dir, project_dir = TARGETS[target]
    base = Path.cwd() / project_dir if project else Path.home() / user_dir
    return base / identity.COMMAND


def install_into(folder: Path) -> None:
    folder.parent.mkdir(parents=True, exist_ok=True)
    if folder.is_symlink() or (folder.exists() and not is_ours(folder)):
        raise FileExistsError(f"{folder} exists and isn't the {identity.COMMAND} skill; move it away first")
    staging = Path(tempfile.mkdtemp(prefix=".solara-skill-", dir=folder.parent))
    try:
        fresh = staging / identity.COMMAND
        shutil.copytree(skill_source(), fresh, ignore=shutil.ignore_patterns("__pycache__", "*.pyc"))
        if folder.exists():
            old = staging / "old"
            os.rename(folder, old)
        os.rename(fresh, folder)
    finally:
        shutil.rmtree(staging, ignore_errors=True)


def install(targets: list[str], project: bool) -> int:
    written: dict[Path, list[str]] = {}
    for target in dict.fromkeys(targets):
        written.setdefault(destination(target, project), []).append(target)
    status = 0
    for folder, names in written.items():
        try:
            install_into(folder)
        except OSError as error:
            print(f"{', '.join(names)}: error {error}")
            status = 1
            continue
        print(f"{', '.join(names)}: {folder}")
    return status


def app_skill():
    source = skill_source()
    return {
        "header": HEADER,
        "folders": {key: str(Path(TARGETS[key][0]) / identity.COMMAND) for key in ("claude-code", "codex", "cursor")},
        "files": {str(path.relative_to(source)): path.read_text(encoding="utf-8") for path in sorted(source.rglob("*.md"))},
    }


if __name__ == "__main__":
    print(json.dumps(app_skill()))
