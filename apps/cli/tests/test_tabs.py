import contextlib
import copy
import io
import json
import os
import unicodedata
import unittest
from unittest import mock

from solara_cli import cli


ROWS = [
    {"id": "small", "title": "Small", "url": "https://small.test/path", "profile": "Personal", "discarded": False, "bytes": 125000000},
    {"id": "sleep", "title": "Sleeping", "url": "https://sleep.test/", "profile": "Personal", "discarded": True, "bytes": None},
    {"id": "large", "title": "Large", "url": "https://large.test/path", "profile": "Work", "discarded": False, "bytes": 1500000000},
    {"id": "unknown", "title": "Unknown", "url": "https://unknown.test/", "profile": "Work", "discarded": False, "bytes": None},
    {"id": "zero", "title": "Zero", "url": "https://zero.test/", "profile": "Work", "discarded": False, "bytes": 0},
]


class Tabs(unittest.TestCase):
    def setUp(self):
        self.rows = copy.deepcopy(ROWS)

    def run_cli(self, *args, width=100):
        result = {"tabs": self.rows, "blockedProfiles": 0}
        with mock.patch("solara_cli.control.call", return_value=result) as call:
            response = self.invoke(*args, width=width)
            call.assert_called_once()
            return response

    def invoke(self, *args, width=100):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), mock.patch("shutil.get_terminal_size", return_value=os.terminal_size((width, 24))):
            try:
                code = cli.main(["tabs", "--memory", *args])
            except SystemExit as error:
                code = error.code
        return code, out.getvalue(), err.getvalue()

    def test_table_sorts_bytes_and_keeps_sleeping_unknown_and_zero_distinct(self):
        code, out, err = self.run_cli()
        self.assertEqual((code, err), (0, ""))
        lines = out.splitlines()
        self.assertIn("Memory", lines[0])
        self.assertIn("Title", lines[0])
        self.assertIn("URL", lines[0])
        self.assertIn("Profile", lines[0])
        self.assertLess(out.index("Large"), out.index("Small"))
        self.assertLess(out.index("Small"), out.index("Zero"))
        self.assertLess(out.index("Zero"), out.index("Sleeping"))
        for title, memory in (("Large", "1.5 GB"), ("Small", "125.0 MB"), ("Zero", "0.0 MB"), ("Sleeping", "—"), ("Unknown", "?")):
            self.assertIn(memory, next(line for line in lines if title in line))
        self.assertIn("1.6 GB", lines[-1])
        self.assertIn("5 tabs", lines[-1])
        self.assertIn("1 asleep", lines[-1])
        self.assertIn("1 unknown", lines[-1])
        self.assertIn("Known total", lines[-1])
        self.assertEqual(self.rows, ROWS)

    def test_json_keeps_endpoint_order_and_exact_byte_values(self):
        code, out, err = self.run_cli("--json")
        self.assertEqual((code, err), (0, ""))
        self.assertEqual(json.loads(out)["tabs"], ROWS)

    def test_integral_float_bytes_preserve_native_json_values(self):
        self.rows[0]["bytes"] = 125000000.0
        code, out, err = self.run_cli("--json")
        self.assertEqual((code, err), (0, ""))
        self.assertIs(type(json.loads(out)["tabs"][0]["bytes"]), float)
        self.assertEqual(json.loads(out)["tabs"], self.rows)
        code, out, err = self.run_cli()
        self.assertEqual((code, err), (0, ""))
        self.assertIn("125.0 MB", out)

    def test_rendering_failure_exits_one_without_traceback(self):
        self.rows[0]["bytes"] = 10 ** 400
        code, out, err = self.run_cli()
        self.assertEqual((code, out), (1, ""))
        self.assertTrue(err)
        self.assertNotIn("Traceback", err)

    def test_widths_use_host_first_urls_and_safe_single_line_cells(self):
        self.rows = [{"id": "wide", "title": "資料" * 40 + "\n\x1b[31m", "url": "https://host.example/" + "long-path/" * 30, "profile": "仕事" * 20, "discarded": False, "bytes": 12000000}]
        for width in (40, 60, 80, 120):
            with self.subTest(width=width):
                code, out, err = self.run_cli(width=width)
                self.assertEqual((code, err), (0, ""))
                self.assertNotIn("\x1b", out)
                self.assertNotIn("https://", out)
                self.assertIn("host.example", out)
                for line in out.splitlines():
                    cells = sum(0 if unicodedata.combining(char) else 2 if unicodedata.east_asian_width(char) in "WF" else 1 for char in line)
                    self.assertLessEqual(cells, width, line)

    def test_full_keeps_whole_urls_even_when_they_exceed_terminal_width(self):
        url = "https://host.example/" + "long/" * 50 + "?query=whole#fragment"
        self.rows[0]["url"] = url
        code, out, err = self.run_cli("--full", width=40)
        self.assertEqual((code, err), (0, ""))
        self.assertIn(url, out)

    def test_empty_snapshot_has_zero_footer(self):
        self.rows = []
        code, out, err = self.run_cli()
        self.assertEqual((code, err), (0, ""))
        self.assertIn("0.0 MB", out)
        self.assertIn("0 tabs", out)
        self.assertIn("0 asleep", out)
