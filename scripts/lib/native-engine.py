import os
import subprocess
import tempfile
from pathlib import Path

root = Path(__file__).resolve().parents[2]
core = root / "packages/solaracore"
obj = Path(os.environ["OBJROOT"])


def git(*args):
    return subprocess.check_output(["git", "-C", root, *args], text=True).strip()


if git("status", "--porcelain", "--", "engine"):
    raise SystemExit("No prebuilt matches a dirty engine")
tree = git("rev-parse", "HEAD:engine")
entries = [line.split() for line in (core / "prebuilt-engines.tsv").read_text().splitlines() if line.startswith(tree + "\t")]
if len(entries) != 1:
    raise SystemExit(f"Need exactly one prebuilt for {tree}")
_, version, sha = entries[0]
tag = version if version.startswith("engine-") else "v" + version
name = f"SolaraCore-{tree[:12]}.tar.xz"
archive = Path(os.environ.get("SOLARA_NATIVE_ENGINE_ARCHIVE") or obj / name)
if not archive.exists() and not os.environ.get("SOLARA_NATIVE_ENGINE_ARCHIVE"):
    url = f'https://github.com/{os.environ["AC_RELEASE_REPO"]}/releases/download/{tag}/{name}'
    with tempfile.NamedTemporaryFile(dir=obj, delete=False) as download:
        try:
            subprocess.run(["curl", "-fsSL", "--retry", "3", url], stdout=download, check=True)
            download.flush()
            os.replace(download.name, archive)
        finally:
            Path(download.name).unlink(missing_ok=True)
if subprocess.check_output(["shasum", "-a", "256", archive], text=True).split()[0] != sha:
    raise SystemExit(f"Wrong engine archive for {tree}: {archive}")
print(f"Verified prebuilt {tree} {sha}", flush=True)
with tempfile.TemporaryDirectory(dir=obj) as folder:
    subprocess.run(["tar", "-xJf", archive, "-C", folder], check=True)
    framework = Path(folder) / "Chromium Framework.framework"
    subprocess.run(["lipo", "-verify_arch", "arm64", framework / "Versions/Current/Chromium Framework"], check=True)
    env = dict(os.environ, SOLARACORE_FRAMEWORK=str(framework), SOLARACORE_STAGE_CACHE=folder + "/stage")
    subprocess.run([core / "scripts/stage-framework.sh"], env=env, check=True)
