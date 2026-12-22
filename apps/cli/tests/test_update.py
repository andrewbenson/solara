import io
import json
import plistlib
import tempfile
import unittest
from pathlib import Path
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch

from solara_cli import cli, commands, update


class Update(unittest.TestCase):
    def invoke(self, *words):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            try:
                code = cli.main(["update", *words, "--data-dir", "missing-test-dir"])
            except SystemExit as error:
                code = error.code
        return code, out.getvalue(), err.getvalue()

    def test_not_running(self):
        code, out, err = self.invoke("--check")
        self.assertEqual((code, out), (2, ""))
        self.assertIn("Open Solara", err)

    def test_private(self):
        self.assertFalse(any(t["name"].startswith("update") for t in commands.tools(True)))
        with patch("solara_cli.control.call") as call:
            self.assertEqual(cli.main(["--raycast", "update", "--json"]), 2)
            call.assert_not_called()

    def test_results(self):
        base = dict(version="1", channel="stable")
        for option, status in [(["--check"], "available"), ([], "current"), ([], "staged"),
                               (["--restart", "--yes"], "restarting")]:
            staged = dict(base, status="staged", build="2", interruptions={"downloads": 2})
            final = dict(base, status=status, build="2")
            results = [staged, final] if option and option[0] == "--restart" else [final]
            with patch("solara_cli.update.reopen") as reopen, patch("solara_cli.control.call", side_effect=[dict(base, status="checking"), *results]) as call:
                code, out, err = self.invoke(*option, "--json")
                self.assertEqual(code, 0, err)
                self.assertEqual(json.loads(out), final)
                self.assertEqual(call.call_args_list[1].args[0], "update_status")
                self.assertEqual(len(err.splitlines()), 1)
                if status == "restarting":
                    reopen.assert_called_once_with(final)
                    self.assertIn("downloads", err)
                    self.assertEqual(call.call_args.args[:2], ("update_restart", {"build": "2"}))

    def test_background_relaunch_waits_for_replacement(self):
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / "Scratch.app"
            contents = app / "Contents"
            contents.mkdir(parents=True)
            plist = contents / "Info.plist"
            plist.write_bytes(plistlib.dumps({"CFBundleVersion": "1"}))
            def replace(_):
                launch.assert_not_called()
                plist.write_bytes(plistlib.dumps({"CFBundleVersion": "2"}))
            with patch("solara_cli.update.subprocess.run") as launch, patch("solara_cli.update.time.sleep", side_effect=replace):
                update.reopen(dict(bundle=str(app), build="2", frontmost="no"))
                launch.assert_called_once()
                self.assertEqual(launch.call_args.args[0], ["/usr/bin/open", "-g", str(app)])

    def test_old_tabs_names_both_switches(self):
        err = io.StringIO()
        with redirect_stderr(err), tempfile.TemporaryDirectory() as root:
            self.assertEqual(cli.main(["tabs", "--data-dir", root]), 2)
        for switch in ("Allow agent access", "Allow access from Terminal"):
            self.assertIn(switch, err.getvalue())

    def test_terminal_progress_is_cleared_before_the_result(self):
        class Terminal(io.StringIO):
            def isatty(self):
                return True

        screen = Terminal()
        results = [dict(status="checking"), dict(status="current", version="1", channel="nightly")]
        with redirect_stdout(screen), redirect_stderr(screen), patch("solara_cli.update.time.sleep"), \
                patch("solara_cli.control.call", side_effect=results):
            self.assertEqual(cli.main(["update", "--data-dir", "missing-test-dir"]), 0)
        self.assertEqual(screen.getvalue(), "\r\033[KChecking…\r\033[KSolara 1 (nightly). Already current.\n")

    def test_refusal(self):
        with patch("sys.stdin", io.StringIO("y\n")), patch("solara_cli.control.call") as call:
            self.assertEqual(self.invoke("--restart")[0], 2)
            call.assert_not_called()
        with patch("solara_cli.control.call", return_value={"status": "staged", "build": "2", "interruptions": {"private windows": 1}}) as call, patch("sys.stdin", io.StringIO("\n")) as stdin:
            stdin.isatty = lambda: True
            code, out, err = self.invoke("--restart", "--json")
            self.assertIn("private windows", err)
            self.assertIn("y/N", err)
            self.assertEqual(call.call_count, 1)
            self.assertEqual(json.loads(out)["status"], "staged")

    def test_errors(self):
        for status in ("failed", "unavailable"):
            with patch("solara_cli.control.call", return_value={"status": status}):
                code, out, err = self.invoke("--json")
                self.assertEqual(code, 2)
                self.assertEqual(json.loads(out)["status"], status)
