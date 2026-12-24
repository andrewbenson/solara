import contextlib
import io
import unittest
from unittest import mock

from solara_cli import cli


class Sidebar(unittest.TestCase):
    def run_cli(self, *args):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err), mock.patch("solara_cli.control.call", side_effect=AssertionError):
            with self.assertRaises(SystemExit) as error:
                cli.main(list(args))
        return error.exception.code, out.getvalue(), err.getvalue()

    def test_mutually_exclusive_destinations_and_reorder_anchors_are_required(self):
        cases = [
            ("tab", "move", "t1"),
            ("tab", "move", "t1", "--to-group", "g", "--to-window", "w"),
            ("tab", "reorder", "t1"),
            ("tab", "reorder", "t1", "--before", "t2", "--after", "t3"),
            ("group",),
            ("folder",),
            ("tab",),
        ]
        for args in cases:
            with self.subTest(args=args):
                code, out, err = self.run_cli(*args)
                self.assertEqual(code, 2)
                self.assertIn("usage:", err)
