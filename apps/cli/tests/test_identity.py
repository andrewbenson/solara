import contextlib
import io
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from solara_cli import cli, endpoint, identity, skills

INSTALL_SCRIPT = Path(__file__).resolve().parents[1] / "install.sh"


class Product(unittest.TestCase):
    def setUp(self):
        self.home = Path(tempfile.mkdtemp(prefix="solara-identity-")).resolve()
        self.addCleanup(shutil.rmtree, self.home, True)

    def test_help_names_the_product_and_command(self):
        for command in (["exec"], ["scripts"], ["scripts", "test"], ["scripts", "install"], ["skills", "install"]):
            out = io.StringIO()
            with contextlib.redirect_stdout(out), self.assertRaises(SystemExit):
                cli.build_parser().parse_args([*command, "--help"])
            self.assertIn(f"usage: {identity.COMMAND} {' '.join(command)}", out.getvalue())
            self.assertIn(identity.PRODUCT, out.getvalue())
        self.assertIn(f"Run Python against the running {identity.PRODUCT}", cli.EXEC_DESCRIPTION)
        self.assertIn(f"{identity.COMMAND} exec 'await tab.title()'", cli.EXEC_DESCRIPTION)
        self.assertIn("SolaraControl.json", cli.EXEC_EPILOG)
        self.assertIn("$SOLARA_DATA_DIR", cli.EXEC_EPILOG)
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            cli.main(["--version"])
        self.assertTrue(out.getvalue().startswith(f"{identity.COMMAND} "))

    def test_the_installed_data_dir_uses_the_bundle_id(self):
        with mock.patch.dict(os.environ, {"HOME": str(self.home)}):
            os.environ.pop("SOLARA_DATA_DIR", None)
            expected = Path.home() / "Library" / "Application Support" / identity.BUNDLE_ID
            self.assertEqual(endpoint.installed_data_dir(), expected)
            self.assertEqual(endpoint.data_root(), expected)
            os.environ["SOLARA_DATA_DIR"] = str(self.home / "scratch")
            self.assertEqual(endpoint.data_root(), self.home / "scratch")

    def test_skill_payload_matches_all_app_destinations_and_files(self):
        import json

        root = Path(__file__).resolve().parents[1]
        payload = json.loads(subprocess.check_output([sys.executable, "-B", "-m", "solara_cli.skills"], cwd=root))
        self.assertEqual(set(payload["folders"]), {"codex", "cursor", "claude-code"})
        for target, relative in payload["folders"].items():
            self.assertEqual(skills.destination(target, False), Path.home() / relative)
        self.assertEqual(payload["files"], {str(path.relative_to(skills.skill_source())): path.read_text()
                                          for path in skills.skill_source().rglob("*.md")})
        self.assertTrue(payload["files"]["SKILL.md"].startswith(payload["header"]))

    def test_skill_identity_and_update(self):
        folder = self.home / "solara"
        self.assertFalse(skills.is_ours(folder))
        skills.install_into(folder)
        file = folder / "SKILL.md"
        self.assertTrue(skills.is_ours(folder))
        file.write_text(skills.HEADER + "old")
        self.assertTrue(skills.is_ours(folder))
        skills.install_into(folder)
        self.assertEqual(file.read_text(), skills.app_skill()["files"]["SKILL.md"])
        for foreign in (b"another skill", b"---\nname: solara-other\n", b"\xff"):
            file.write_bytes(foreign)
            self.assertFalse(skills.is_ours(folder))
            with self.assertRaises(FileExistsError):
                skills.install_into(folder)
            self.assertEqual(file.read_bytes(), foreign)
        file.unlink()
        file.symlink_to(skills.skill_source() / "SKILL.md")
        self.assertFalse(skills.is_ours(folder))
        with self.assertRaises(FileExistsError):
            skills.install_into(folder)
        link = self.home / "other"
        link.symlink_to(skills.skill_source())
        self.assertFalse(skills.is_ours(link))
        with self.assertRaises(FileExistsError):
            skills.install_into(link)

    def test_the_skill_installs_its_source_verbatim(self):
        with mock.patch.object(Path, "home", lambda: self.home), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(skills.install(["claude-code"], False), 0)
            self.assertEqual(skills.install(["claude-code"], False), 0)
        folder = self.home / ".claude" / "skills" / identity.COMMAND
        self.assertTrue(skills.is_ours(folder))
        for source in skills.skill_source().rglob("*.md"):
            installed = folder / source.relative_to(skills.skill_source())
            self.assertEqual(installed.read_bytes(), source.read_bytes())


class InstallFixture:
    def setUp(self):
        self.root = Path(tempfile.mkdtemp(prefix="solara-install-")).resolve()
        self.addCleanup(shutil.rmtree, self.root, True)
        self.home = self.root / "home"
        self.home.mkdir()

    def tarball(self, says: str, version: str = "1.2.3", page=False) -> str:
        top = self.root / "src" / f"solara-cli-{version}"
        (top / "bin").mkdir(parents=True, exist_ok=True)
        launcher = top / "bin" / "solara"
        launcher.write_text(f"#!/bin/sh\necho '{says} {version}'\n")
        launcher.chmod(0o755)
        if page:
            manual = top / "share/man/man1/solara.1"
            manual.parent.mkdir(parents=True, exist_ok=True)
            manual.write_text(version)
        path = self.root / f"solara-cli-{version}-macos-arm64.tar.gz"
        with tarfile.open(path, "w:gz") as archive:
            archive.add(top, arcname=top.name)
        digest = subprocess.run(["shasum", "-a", "256", str(path)], capture_output=True, text=True, check=True).stdout
        Path(f"{path}.sha256").write_text(digest)
        return path.as_uri()

    def install(self, url: str, *flags: str) -> subprocess.CompletedProcess:
        env = {key: value for key, value in os.environ.items() if not key.startswith("SOLARA_CLI_")}
        env.update(HOME=str(self.home), SOLARA_CLI_URL=url, SHELL="/bin/zsh")
        return subprocess.run(["/bin/sh", str(INSTALL_SCRIPT), *flags], env=env, capture_output=True, text=True, timeout=120)


@unittest.skipUnless(sys.platform == "darwin" and os.uname().machine == "arm64", "install.sh runs on Apple silicon only")
class Installer(InstallFixture, unittest.TestCase):
    def test_solara_installs_its_command_and_home(self):
        result = self.install(self.tarball("solara"), "--product", "Solara", "--repo", "andrewbenson/solara")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        link = self.home / ".local" / "bin" / "solara"
        cli_home = self.home / "Library" / "Application Support" / "Solara" / "CLI"
        self.assertIn(f"installed {link}", result.stdout)
        self.assertEqual(os.readlink(link), str(cli_home / "current" / "bin" / "solara"))
        self.assertEqual(os.readlink(cli_home / "current"), "1.2.3")
        result = self.install(self.tarball("solara"), "--product", "Solara", "--uninstall")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(link.is_symlink())
        self.assertFalse((cli_home / "current").is_symlink())
        self.assertFalse((cli_home / "1.2.3").exists())

    def test_without_repo_it_downloads_from_solaras_releases(self):
        shims = self.root / "shims"
        shims.mkdir()
        record = self.root / "curl-args"
        curl = shims / "curl"
        curl.write_text(f"#!/bin/sh\nprintf '%s\\n' \"$@\" >> '{record}'\nexit 22\n")
        curl.chmod(0o755)
        env = {key: value for key, value in os.environ.items() if not key.startswith("SOLARA_CLI_")}
        env.update(HOME=str(self.home), SHELL="/bin/zsh", PATH=f"{shims}:{env.get('PATH', '/usr/bin:/bin')}")
        result = subprocess.run(["/bin/sh", str(INSTALL_SCRIPT)], env=env, capture_output=True, text=True, timeout=120)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        urls = [line for line in record.read_text().splitlines() if line.startswith("https://")]
        self.assertTrue(urls, result.stdout + result.stderr)
        self.assertEqual(identity.RELEASE_REPO, "andrewbenson/solara")
        for url in urls:
            self.assertTrue(url.startswith(f"https://github.com/{identity.RELEASE_REPO}/") or url.startswith(f"https://api.github.com/repos/{identity.RELEASE_REPO}/"), url)

    def test_a_tarball_baked_for_another_app_is_refused(self):
        result = self.install(self.tarball("other"), "--product", "Solara")
        self.assertEqual(result.returncode, 1)
        self.assertIn("error the tarball is for another app: it says other 1.2.3, not solara 1.2.3", result.stdout)
        self.assertFalse((self.home / ".local" / "bin" / "solara").exists())

    def test_bad_names_are_refused(self):
        for flags in (["--product", "../x"], ["--product", "My App"], ["--repo", "no-slash"], ["--repo", "a/b c"]):
            result = self.install(self.tarball("solara"), *flags)
            self.assertEqual(result.returncode, 1, flags)
            self.assertTrue(result.stdout.startswith("error bad --"), result.stdout)


class ManualInstaller(InstallFixture, unittest.TestCase):
    def setUp(self):
        super().setUp()
        self.page = self.home / ".local/share/man/man1/solara.1"
        self.link = self.home / ".local/bin/solara"
        if sys.platform == "linux":
            script = self.root / "install.sh"
            source = INSTALL_SCRIPT.read_text().replace("/usr/bin/lockf -s -t 120 9", "flock -w 120 9")
            script.write_text("""
uname() { if [ "$1" = -s ]; then echo Darwin; else echo arm64; fi; }
ln() { if [ "$1" = -sfh ]; then shift; command ln -sfn "$@"; else command ln "$@"; fi; }
mv() { if [ "$1" = -fh ]; then shift; command mv -fT "$@"; else command mv "$@"; fi; }
""" + source)
            override = mock.patch(__name__ + ".INSTALL_SCRIPT", script)
            override.start()
            self.addCleanup(override.stop)

    def run_install(self, version="1.2.3", *flags):
        result = self.install(self.tarball("solara", version, page=True), *flags)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        if "--uninstall" not in flags:
            self.assertTrue(self.link.is_file())

    def test_page_follows_current_and_reinstall_repairs_link(self):
        self.run_install()
        self.assertEqual(self.page.read_text(), "1.2.3")
        self.page.unlink()
        self.run_install()
        self.assertEqual(self.page.read_text(), "1.2.3")
        self.run_install("1.2.4")
        self.assertEqual(self.page.read_text(), "1.2.4")
        self.run_install("1.2.4", "--uninstall")
        self.assertFalse(os.path.lexists(self.page))

    def test_foreign_file_and_symlink_survive(self):
        self.page.parent.mkdir(parents=True)
        self.page.write_text("mine")
        self.run_install()
        self.run_install("1.2.3", "--uninstall")
        self.assertEqual(self.page.read_text(), "mine")
        self.page.unlink()
        self.page.symlink_to("missing")
        self.run_install()
        self.run_install("1.2.3", "--uninstall")
        self.assertEqual(os.readlink(self.page), "missing")

    def test_older_release_removes_only_the_owned_link(self):
        self.run_install()
        result = self.install(self.tarball("solara", "1.2.2"))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue(self.link.is_file())
        self.assertFalse(os.path.lexists(self.page))

    def test_blocked_man_path(self):
        share = self.home / ".local/share"
        share.parent.mkdir()
        share.write_text("mine")
        self.run_install()
        self.assertEqual(share.read_text(), "mine")

    def test_unwritable_directory(self):
        self.page.parent.mkdir(parents=True)
        self.page.parent.chmod(0o555)
        try:
            self.run_install()
            if not os.access(self.page.parent, os.W_OK):
                self.assertFalse(os.path.lexists(self.page))
        finally:
            self.page.parent.chmod(0o755)


if __name__ == "__main__":
    unittest.main()
