import argparse
import contextlib
import io
import unittest

from solara_cli import inventory


class FilterTests(unittest.TestCase):
    def test_parser_supports_composable_filters_and_sources(self):
        parser = argparse.ArgumentParser()
        commands = parser.add_subparsers(dest="command")
        inventory.add_parser(commands)
        tabs = commands.add_parser("tabs")
        inventory.add_tab_options(tabs)
        args = parser.parse_args(["tabs", "--profile", "work", "--window", "w2", "--awake"])
        self.assertTrue(args.awake)
        args = parser.parse_args(["find", "example", "--tabs", "--history", "--limit", "5"])
        self.assertTrue(args.tabs)
        self.assertEqual(args.limit, 5)
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
            parser.parse_args(["tabs", "--awake", "--asleep"])

    def test_text_sanitizes_terminal_controls(self):
        text = inventory.format_text([{"id": "a", "title": "hello\x1b[2J\nworld", "url": "https://example.test"}])
        self.assertNotIn("\x1b", text)
        self.assertNotIn("\n", text)
