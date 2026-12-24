import unittest

from solara_cli.cli import build_parser


def arguments(*words):
    return build_parser().parse_args(words)


class Parsers(unittest.TestCase):
    def test_existing_sidebar_action(self):
        self.assertEqual(arguments("tab", "pin", "tab-1").control_command, "pin_tab")

    def test_open_background(self):
        args = arguments("open", "https://example.com", "--background")
        self.assertEqual(args.control_command, "open_tab")
        self.assertFalse(args.focus)

    def test_activation_opt_in(self):
        self.assertFalse(arguments("tab", "activate", "tab-1").focus)
        self.assertTrue(arguments("tab", "activate", "tab-1", "--focus").focus)
