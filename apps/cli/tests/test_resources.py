import contextlib
import io
import json
import unittest
from pathlib import Path
from unittest.mock import patch

from scripts import manpage
from solara_cli import cli, commands, control


class Resources(unittest.TestCase):
    def test_surface(self):
        manual = manpage.render("2026-12-26").replace(r"\-", "-")
        skill = (Path(cli.__file__).parent / "skill" / "SKILL.md").read_text()
        for name in ("list_tabs", "power"):
            row = commands.TABLE[name]
            self.assertEqual(row["access"], "read")
            self.assertIn(row["description"], manual)
            with contextlib.redirect_stdout(io.StringIO()) as out, self.assertRaises(SystemExit):
                cli.main([row["cli"], "--help"])
            self.assertIn(row["description"], " ".join(out.getvalue().split()))
            for flag in (["--cpu"] if name == "list_tabs" else ["--seconds", "--watch"]):
                self.assertIn(flag, skill)
                self.assertIn(flag, out.getvalue())
                self.assertIn(flag, manual)
        seconds = commands.TABLE["power"]["inputSchema"]["properties"]["seconds"]["default"]
        self.assertIn(f"solara {commands.TABLE['power']['cli']} --seconds {seconds} --json", skill)
        self.assertIn(f"solara {commands.TABLE['list_tabs']['cli']} --cpu --json", skill)
        for options in ({}, {"allow_actions": True}, {"developer": True}):
            tools = {tool["name"]: tool for tool in commands.tools(**options)}
            self.assertIn("cpu", tools["list_tabs"]["inputSchema"]["properties"])
            self.assertEqual(set(tools["power"]["inputSchema"]["properties"]), {"seconds"})

    def test_watch_reauthorizes_and_missing_counts(self):
        report = dict(totalMW=None, appMW=None, helpersMW=None, tabsMW=None, screenIncluded=False,
                      groups=[dict(tabs=[dict(id="a", title="One"), dict(id="b", title="Two")], mW=None)],
                      seconds=1, blockedProfiles=1)
        for option in ([], ["--json"]):
            with patch("solara_cli.control.call", side_effect=[report, report, control.ControlError("denied")]) as call, \
                    contextlib.redirect_stdout(io.StringIO()) as out, contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(cli.main(["power", "--watch", "--seconds", "1", *option]), 2)
                self.assertEqual(call.call_count, 3)
                self.assertEqual(call.call_args.args[1], {"seconds": 1})
                if option:
                    self.assertEqual([json.loads(line) for line in out.getvalue().splitlines()], [report, report])
                else:
                    self.assertEqual(out.getvalue().count("One + Two"), 2)
                    self.assertIn("unavailable", out.getvalue())
                    self.assertNotIn("0 mW", out.getvalue())

    def test_bounds(self):
        with patch("solara_cli.control.call") as call, contextlib.redirect_stderr(io.StringIO()):
            for seconds in ("0", "-1", "nan", "inf", "26"):
                self.assertEqual(cli.main(["power", "--seconds", seconds]), 2)
            with self.assertRaises(SystemExit):
                cli.main(["tabs", "--memory", "--cpu"])
            call.assert_not_called()

    def test_cpu_order_and_sleep(self):
        rows = [dict(id=name, title=name, url="", profile="Test", discarded=name == "Sleeping", cpuPercent=value)
                for name, value in (("Quiet", 0), ("Busy", 120), ("Sleeping", None), ("Unknown", None))]
        with patch("solara_cli.control.call", return_value=dict(tabs=rows, blockedProfiles=1)) as call, \
                contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(cli.main(["tabs", "--cpu", "--profile", "Test"]), 0)
            self.assertIs(call.call_args.args[1]["cpu"], True)
            self.assertEqual(call.call_args.args[1]["profile"], "Test")
            text = out.getvalue()
            self.assertLess(text.index("120.0%"), text.index("Quiet"))
            self.assertIn("—", text)
            self.assertIn("?", text)
            self.assertIn("1 blocked profile", text)

    def test_power_units_and_partial_coverage(self):
        report = dict(totalMW=2000, appMW=1250, tabsMW=0, helpersMW=0, otherRenderersMW=750,
                      otherRenderersIncluded=True, unmeasuredProcesses=1, seconds=1, blockedProfiles=0,
                      groups=[dict(tabs=[dict(id="a", title="Quiet")], mW=0)])
        with patch("solara_cli.control.call", return_value=report), contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(cli.main(["power"]), 0)
        self.assertEqual(out.getvalue(), "Solara  2 W over 1 s\nApp  1.25 W    Tabs  0 mW    Helpers  0 mW\n"
                         "Extensions and embedded frames  750 mW\n  0 mW  Quiet\n"
                         "1 process not measured.\nScreen not counted.\n")
        del report["otherRenderersMW"]
        report.update(totalMW=12345678, appMW=12345678, helpersMW=0.000001, tabsMW=0.7,
                      otherRenderersIncluded=False, unmeasuredProcesses=2)
        with patch("solara_cli.control.call", return_value=report), contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(cli.main(["power"]), 0)
        self.assertIn("12345.678 W", out.getvalue())
        self.assertIn("Tabs  1 mW    Helpers  0 mW", out.getvalue())
        self.assertIn("Extensions and embedded frames not counted.", out.getvalue())
        self.assertIn("2 processes not measured.", out.getvalue())
        self.assertNotRegex(out.getvalue(), r"\d[eE][+-]?\d")
