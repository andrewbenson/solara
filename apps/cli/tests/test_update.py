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

    def test_restart_waits_for_the_command_to_update(self):
        class Shown:
            stages = []
            def show(self, stage):
                self.stages.append(stage)
        with tempfile.TemporaryDirectory() as directory:
            home = Path(directory) / "CLI"
            package = home / "1.0" / "python" / "solara_cli" / "update.py"
            package.parent.mkdir(parents=True)
            current = home / "current"
            current.symlink_to("1.0")
            def swap(_):
                current.unlink(missing_ok=True)
                current.symlink_to("1.1")
            with patch("solara_cli.update.time.sleep", side_effect=swap) as sleep:
                self.assertTrue(update.refresh_command("1.1", Shown(), package))
                sleep.assert_called_once()
            self.assertEqual(Shown.stages, ["Updating the solara command"])
            self.assertTrue(update.refresh_command("1.2", Shown(), package))
            self.assertEqual(len(Shown.stages), 1)
            current.unlink()
            current.symlink_to("1.0")
            self.assertFalse(update.refresh_command("1.1", Shown(), package, wait=0))
            self.assertTrue(update.refresh_command("", Shown(), package))

    def test_restart_says_when_the_command_is_still_updating(self):
        staged = dict(version="1", channel="stable", status="staged", build="2", interruptions={})
        final = dict(staged, status="restarting", newVersion="1.1")
        with patch("solara_cli.update.reopen"), patch("solara_cli.update.refresh_command", return_value=False), \
             patch("solara_cli.control.call", side_effect=[staged, final]):
            code, out, err = self.invoke("--restart", "--yes")
        self.assertEqual(code, 0, err)
        self.assertIn("Solara 1.1 is open.", out)
        self.assertIn("still updating", out)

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

    def test_recording(self):
        base = dict(version="1", newVersion="2", channel="nightly", size=160000000,
                    headline="Try tabs.\x1b\n", highlights=["Fast\u202etabs"] * 8)
        for width in (100, 60, 30):
            screen = io.StringIO()
            screen.isatty = lambda: True
            results = [dict(base, status="downloading", received=99000000, total=160000000),
                       dict(base, status="downloading", stage="unpacking", fraction=.27),
                       dict(base, status="staged")]
            with redirect_stdout(screen), redirect_stderr(screen), patch("solara_cli.update.time.sleep"), \
                    patch.dict("os.environ", COLUMNS=str(width)), patch("solara_cli.control.call", side_effect=results):
                self.assertEqual(cli.main(["update", "--data-dir", "missing-test-dir"]), 0)
            recording = screen.getvalue().replace("\033[K", "")
            self.assertNotIn("\033", recording)
            self.assertEqual(recording.count("Fasttabs"), 5)
            for value in ("62%", "27%", "100%", "Ready."):
                self.assertIn(value, recording)
            for frame in recording.splitlines():
                if frame.startswith(("Downloading", "Unpacking")):
                    self.assertLessEqual(len(frame), width)

    def test_failure_and_interrupt(self):
        for last, code, text in [(dict(status="failed"), 2, "Downloading failed"),
                                 (KeyboardInterrupt(), 130, "continues in Solara")]:
            with patch("solara_cli.update.time.sleep"), patch("solara_cli.control.call", side_effect=[
                    dict(status="downloading"), last]):
                status, out, err = self.invoke()
            self.assertEqual((status, out), (code, ""))
            self.assertIn(text, err)
            self.assertNotIn("\r", err)

    def test_slow_unknown_and_legacy(self):
        from solara_cli.update_progress import Progress
        view = Progress(False)
        view.stream = io.StringIO()
        view.unicode = False
        with patch("solara_cli.update_progress.time.monotonic", return_value=0) as clock:
            view.show("Downloading")
            self.assertIn("3 s", view.frame(3, 100))
            for second in range(5):
                clock.return_value = second
                view.show("Downloading", {"received": second * 1000000})
                if second == 1:
                    self.assertNotIn("left", view.frame(second, 100))
            unknown = view.frame(4, 100)
            self.assertIn("4 MB", unknown)
            self.assertIn("1.0 MB/s", unknown)
            self.assertNotIn("%", unknown)
            view.data["total"] = 10000000
            self.assertIn("6 s left", view.frame(4, 100))
            self.assertIn("#", view.frame(4, 100))
            self.assertNotIn("left", view.frame(4, 60))
            self.assertNotIn("#", view.frame(4, 30))
            self.assertNotEqual(view.frame(5, 30), view.frame(5.25, 30))
            self.assertNotIn("left", view.frame(5, 100))

    def test_stall(self):
        stalled = dict(status="downloading", received=100, total=200)
        with patch("solara_cli.update.time.monotonic", return_value=0) as clock, \
                patch("solara_cli.control.call", return_value=stalled), \
                patch("solara_cli.update.time.sleep", side_effect=lambda _: setattr(clock, "return_value", 61)):
            code, out, err = self.invoke()
        self.assertEqual((code, out), (2, ""))
        self.assertIn("stalled", err)
        self.assertIn("solara update", err)

    def test_plain_stages(self):
        results = [dict(status="checking"), dict(status="downloading"), dict(status="downloading"),
                   dict(status="downloading", stage="unpacking", fraction=.4), dict(status="staged")]
        with patch("solara_cli.update.time.sleep"), patch("solara_cli.control.call", side_effect=results):
            code, out, err = self.invoke()
        self.assertEqual(code, 0)
        self.assertIn("Ready.", out)
        self.assertEqual(err.splitlines(), ["Checking…", "Downloading…", "Unpacking…"])

    def test_check_summary(self):
        result = dict(status="available", version="1", newVersion="2", size=3000000, headline="New",
                      highlights=["One", "Two"])
        with patch("solara_cli.control.call", return_value=result):
            code, out, err = self.invoke("--check")
        self.assertEqual(code, 0)
        self.assertIn("1 → 2 (3 MB)", out)
        self.assertIn("• Two", out)

    def test_restart_reports_each_transition(self):
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / "Scratch.app"
            contents = app / "Contents"
            contents.mkdir(parents=True)
            (contents / "Info.plist").write_bytes(plistlib.dumps({"CFBundleVersion": "2"}))
            final = dict(status="restarting", build="2", newVersion="1.1", frontmost="no", bundle=str(app),
                         notesLink="https://example.org/release")
            with patch("solara_cli.update.subprocess.run"), patch("solara_cli.control.call", side_effect=[
                    dict(status="staged", build="2", interruptions={}), final]):
                code, out, err = self.invoke("--restart", "--yes")
            self.assertEqual(code, 0)
            self.assertEqual(err.splitlines()[-3:], ["Quitting…", "Installing…", "Reopening…"])
            self.assertEqual(out, "Solara 1.1 is open.\nhttps://example.org/release\n")

    def test_heartbeat_during_blocking_call(self):
        import threading
        screen = io.StringIO()
        screen.isatty = lambda: True
        waiting = threading.Event()
        write = screen.write

        def capture(text):
            if " s" in text:
                waiting.set()
            return write(text)

        def slow(*_):
            self.assertTrue(waiting.wait(1))
            return dict(status="current", version="1", channel="nightly")

        screen.write = capture
        with redirect_stdout(screen), redirect_stderr(screen), patch("solara_cli.control.call", side_effect=slow):
            self.assertEqual(cli.main(["update", "--data-dir", "missing-test-dir"]), 0)
        self.assertIn("Checking", screen.getvalue())

    def test_old_app_terminal_interrupt(self):
        screen = io.StringIO()
        screen.isatty = lambda: True
        with redirect_stderr(screen), patch("solara_cli.update.time.sleep"), \
                patch("solara_cli.control.call", side_effect=[dict(status="downloading"), KeyboardInterrupt()]):
            self.assertEqual(cli.main(["update", "--data-dir", "missing-test-dir"]), 130)
        self.assertIn("Downloading…\nThe download continues in Solara.\n", screen.getvalue())

    def test_json_transport_failure(self):
        code, out, err = self.invoke("--check", "--json")
        self.assertEqual(code, 2)
        self.assertEqual(json.loads(out)["status"], "failed")
        self.assertIn("Open Solara", err)
