import io
import json
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest.mock import patch

from solara_cli import cli, control, identity, lifecycle


class Discovery(unittest.TestCase):
    def test_appkit_probe(self):
        with patch("subprocess.run") as probe:
            for raw, opened in [("1", True), ("0", False)]:
                probe.return_value.stdout = raw
                self.assertEqual(lifecycle.running(), opened)
                command = probe.call_args.args[0]
                self.assertIn(identity.BUNDLE_ID, command[-1])
                self.assertIn("NSRunningApplication", command[-1])
            probe.return_value.stdout = ""
            with self.assertRaises(control.ControlError):
                lifecycle.running()

    def test_raycast_help(self):
        out = io.StringIO()
        with redirect_stdout(out), self.assertRaises(SystemExit):
            cli.main(["--raycast", "--help"])
        self.assertNotIn("quit (stop)", out.getvalue())
        self.assertNotIn("restart", out.getvalue())


class Lifecycle(unittest.TestCase):
    def setUp(self):
        self.running = self.enterContext(patch.object(lifecycle, "running", return_value=True))
        self.open = self.enterContext(patch("subprocess.run"))
        self.call = self.enterContext(patch.object(control, "call"))
        self.preview = dict(instance="original", pid=42, interruptions={"downloads": 2})
        self.result = dict(status="quitting", bundle="/Test.app", frontmost="no", build="2")
        self.call.side_effect = [self.preview, self.result]

    def invoke(self, *args):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            code = cli.main(list(args))
        return code, out.getvalue(), err.getvalue()

    def test_already_open(self):
        self.assertEqual(self.invoke("start"), (0, "Solara is already open.\n", ""))
        self.open.assert_not_called()
        self.call.assert_not_called()

    def test_background(self):
        self.running.side_effect = [False, True]
        self.assertEqual(self.invoke("start", "--background"), (0, "Solara is open.\n", ""))
        self.assertEqual(self.open.call_args.args[0], ["/usr/bin/open", "-g", "-b", identity.BUNDLE_ID])
        self.call.assert_not_called()

    def test_closed(self):
        self.running.side_effect = [False, False, True]
        self.assertEqual(self.invoke("quit"), (0, "Solara isn't open.\n", ""))
        self.assertEqual(self.invoke("restart")[0], 0)
        self.assertEqual(self.open.call_args.args[0], ["/usr/bin/open", "-b", identity.BUNDLE_ID])
        self.call.assert_not_called()

    def test_missing(self):
        self.running.return_value = False
        self.open.side_effect = lifecycle.subprocess.CalledProcessError(1, "open")
        with patch("solara_cli.bug.installed_info", return_value=None):
            code, out, err = self.invoke("start", "--json")
        self.assertEqual((code, json.loads(out)["status"]), (2, "failed"))
        self.assertIn("installed", err)

    def test_refuse(self):
        with patch("sys.stdin", io.StringIO("yes\n")):
            for name in ("quit", "restart", "stop"):
                self.assertEqual(self.invoke(name)[0], 2)
                code, out, _ = self.invoke("--raycast", name, "--yes", "--json")
                self.assertEqual((code, json.loads(out)["error"]), (2, "denied"))
        self.call.assert_not_called()

    def test_decline(self):
        with patch("sys.stdin", io.StringIO("no\n")) as stdin:
            stdin.isatty = lambda: True
            code, out, err = self.invoke("restart", "--json")
        self.assertEqual((code, json.loads(out)["status"]), (0, "cancelled"))
        self.assertEqual(err, "Interruptions: downloads: 2. Restart Solara? [y/N] ")
        self.call.assert_called_once()
        self.open.assert_not_called()

    def test_stop(self):
        with patch("sys.stdin", io.StringIO("Y\n")) as stdin, patch.object(lifecycle, "_alive", return_value=False):
            stdin.isatty = lambda: True
            code, out, err = self.invoke("stop", "--json")
        self.assertEqual((code, json.loads(out)["status"]), (0, "closed"))
        self.assertIn("Quit Solara? [y/N]", err)
        self.assertEqual([c.args[:2] for c in self.call.call_args_list], [("quit", {}), ("quit", {"instance": "original"})])
        self.open.assert_not_called()

    def test_restart(self):
        self.running.side_effect = [True, True]
        with patch.object(lifecycle, "_alive", side_effect=[True, False]) as alive, patch("time.sleep"), \
                patch("solara_cli.update.reopen") as reopen:
            code, out, err = self.invoke("restart", "--yes", "--json")
        self.assertEqual((code, json.loads(out)["status"]), (0, "open"))
        self.assertEqual(err, "Interruptions: downloads: 2\n")
        self.assertEqual([c.args for c in alive.call_args_list], [(42,), (42,)])
        reopen.assert_called_once_with(self.result, running=lifecycle.running)

    def test_restart_frontmost(self):
        self.result["frontmost"] = "yes"
        self.running.side_effect = [True, False, True]
        with patch.object(lifecycle, "_alive", return_value=False), patch("pathlib.Path.open"), \
                patch("plistlib.load", return_value={"CFBundleVersion": "2"}):
            self.assertEqual(self.invoke("restart", "--yes")[0], 0)
        self.assertEqual(self.open.call_args.args[0], ["/usr/bin/open", "/Test.app"])

    def test_start_timeout(self):
        self.running.return_value = False
        with patch("time.monotonic", side_effect=[0, 30]):
            code, out, err = self.invoke("start", "--json")
        self.assertEqual((code, json.loads(out)["error"]), (2, "timeout"))
        self.assertIn("30 seconds", err)

    def test_access_off(self):
        self.call.side_effect = control.ControlError("unavailable")
        code, out, err = self.invoke("restart", "--yes", "--json")
        self.assertEqual((code, json.loads(out)["error"]), (2, "unavailable"))
        self.assertIn("Allow agent access", err)
        self.assertIn("Allow access from Terminal", err)
        self.open.assert_not_called()

    def test_reopened_during_install(self):
        self.running.side_effect = [True, True, True]
        with patch.object(lifecycle, "_alive", return_value=False), patch("pathlib.Path.open"), \
                patch("plistlib.load", side_effect=[{"CFBundleVersion": "1"}, {"CFBundleVersion": "2"}]) as load, \
                patch("time.sleep"):
            self.assertEqual(self.invoke("restart", "--yes")[0], 0)
        self.assertEqual(load.call_count, 2)
        self.open.assert_not_called()

    def test_cancelled_in_app(self):
        with patch.object(lifecycle, "_alive", return_value=True), patch("time.monotonic", side_effect=[0, 60]):
            code, out, err = self.invoke("restart", "--yes", "--json")
        self.assertEqual((code, json.loads(out)["error"]), (2, "timeout"))
        self.assertIn("still open", err)
        self.assertIn("prompt", err)
        self.open.assert_not_called()
