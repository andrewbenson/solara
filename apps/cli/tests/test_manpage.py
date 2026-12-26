import argparse
import os
import re
import shlex
import shutil
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

from solara_cli import cli, commands
from scripts import manpage


class Manual(unittest.TestCase):
    def setUp(self):
        self.page = manpage.render("2026-12-21")
        self.entries = {}
        for entry in self.page.replace(r"\-", "-").split(".TP 4\n")[1:]:
            title, body = entry.split("\n", 1)
            self.entries[title.removeprefix(".B ")] = body.split(".SH ")[0]

    def test_every_public_command_and_option(self):
        def check(parser, name):
            entry = self.entries[name]
            row = commands.TABLE.get(parser.get_default("control_command"))
            if row:
                self.assertIn(row["access"].title(), entry)
            for action in parser._actions:
                if isinstance(action, argparse._SubParsersAction):
                    for word, child in action.choices.items():
                        check(child, name + " " + word)
                elif action.help != argparse.SUPPRESS:
                    for flag in action.option_strings:
                        self.assertRegex(entry, rf"(?<![\w-]){re.escape(flag)}(?![\w-])", name)

        check(cli.build_parser(), "solara")
        self.assertNotIn("raycast", self.page)
        self.assertNotIn("update status", self.page)
        self.assertNotIn("solara exec", self.entries)
        self.assertNotIn("solara mcp", self.entries)
        self.assertIn("--check requires Read", self.entries["solara update"])
        self.assertIn("Act", self.entries["solara update"])
        self.assertIn("none", self.entries["solara start"])
        self.assertIn("Alias for solara quit", self.entries["solara stop"])
        for name in ("quit", "restart"):
            self.assertIn("Act", self.entries["solara " + name])
        self.assertIn("none", self.entries["solara skills install"])
        for command, level in [("test", "Developer"), ("install", "Developer"), ("list", "Read"), ("uninstall", "Terminal access only")]:
            entry = self.entries["solara scripts " + command]
            self.assertIn(level, entry)
            self.assertNotIn("legacy access", entry)

    def test_downloads_and_guarded_previews(self):
        skill = (Path(cli.__file__).parent / "skill" / "SKILL.md").read_text()
        for text in (self.entries["solara download open"], skill, commands.TABLE["open_download"]["description"]):
            self.assertIn("Only Raycast and the owner's terminal", text.replace(r"\(aq", "'"))
            self.assertIn("MCP cannot open downloads", text)
        for verb in ("open", "reveal"):
            command = "solara download " + verb
            self.assertIn("Act", self.entries[command])
            self.assertIn(command + " DOWNLOAD_ID", skill)
            self.assertEqual(set(commands.TABLE[verb + "_download"]["inputSchema"]["properties"]), {"id"})
        for command in ("tab close-duplicates", "tab sleep-idle", "group delete"):
            self.assertIn("--preview", self.entries["solara " + command])

    def test_private_window_guidance(self):
        row = commands.TABLE["new_window"]
        entry = self.entries["solara window new"]
        self.assertIn(row["inputSchema"]["properties"]["private"]["description"], entry)
        skill = (Path(cli.__file__).parent / "skill" / "SKILL.md").read_text()
        self.assertIn("solara window new --private", skill)
        self.assertIn("default normal profile", skill)

    def test_page_targets(self):
        self.assertIn("100 visible", self.entries["solara tab elements"])
        for verb in ("click", "type", "fill-form", "wait", "capture-element", "select", "check", "uncheck", "scroll"):
            for token in ("label=", "text=", "@ref"):
                self.assertIn(token, self.entries["solara tab " + verb])

    def test_disabled_input_is_absent(self):
        skill = (Path(cli.__file__).parent / "skill" / "SKILL.md").read_text()
        for name in ("keys", "mouse"):
            self.assertNotIn("solara tab " + name, self.entries)
            self.assertNotIn("solara tab " + name, skill)
            self.assertNotIn("send_" + name, skill)
            tab = next(action.choices["tab"] for action in cli.build_parser()._actions
                       if isinstance(action, argparse._SubParsersAction))
            self.assertNotRegex(tab.format_help(), rf"\b{name}\b")

    def test_sample_limits_and_append_access(self):
        for name in ("console", "network"):
            entry = self.entries["solara tab " + name]
            for limit in ("25000 ms", "100 rows", "2 MiB", "8192", "overflow", "incomplete"):
                self.assertIn(limit, entry)
        self.assertIn("Developer, isolated world", self.entries["solara tab type"])

    def test_nothing_the_command_lacks(self):
        parsers = {}

        def walk(parser, name):
            parsers[name] = parser
            for action in parser._actions:
                if isinstance(action, argparse._SubParsersAction):
                    for word, child in action.choices.items():
                        walk(child, name + " " + word)

        walk(cli.build_parser(), "solara")
        self.assertLessEqual(self.entries.keys(), parsers.keys())
        for name, entry in self.entries.items():
            known = {flag for action in parsers[name]._actions for flag in action.option_strings}
            shown = entry.split(".br\n")[1]
            self.assertLessEqual(set(re.findall(r"(?<![\w-])--?[a-z][\w-]*", shown)), known, name)

    def test_new_commands_must_state_their_access(self):
        def walk(parser, path=""):
            children = [a for a in parser._actions if isinstance(a, argparse._SubParsersAction)]
            if not children:
                if not parser.get_default("control_command") and path != "update":
                    self.assertIn(path, manpage.OPEN)
            for action in children:
                for word, child in action.choices.items():
                    if "raycast" not in word:
                        walk(child, f"{path} {word}".strip())

        walk(cli.build_parser())

    def test_examples_parse(self):
        examples = self.page.replace(r"\-", "-").split(".SH EXAMPLES\n.nf\n")[1].split("\n.fi")[0].splitlines()
        self.assertGreater(len(examples), 2)
        for line in examples:
            command, *words = shlex.split(line)
            self.assertEqual(command, "solara")
            cli.build_parser().parse_args(words)

    def test_environment_and_exit_codes_match_the_code(self):
        source = "\n".join(path.read_text() for path in Path(cli.__file__).parent.glob("*.py"))
        documented = set(re.findall(r"^\.B (SOLARA_\w+)$", self.page, re.M))
        self.assertEqual(documented, set(re.findall(r"environ(?:\.get\(|\[)\"(SOLARA_\w+)\"", source)))
        status = self.page.split(".SH EXIT STATUS")[1].split(".SH ")[0]
        self.assertLessEqual({"130", "143"} & set(re.findall(r"return (\d{3})\b", source)), set(re.findall(r"\d+", status)))

    def test_catalog_extension(self):
        row = dict(commands.TABLE["current_url"], name="sample", cli="sample show", access="act",
                   title='.sample "title" \\path')
        with patch.dict(commands.TABLE, sample=row):
            page = manpage.render("2026-12-21")
        self.assertIn(".B solara sample show\nAct", page)
        self.assertIn(r'\&.sample \(dqtitle\(dq \epath', page)
        self.assertEqual(manpage.escape("'test\n.SH"), r"\&\(aqtest .SH")
        self.assertIn(r"\-\-data\-dir", page)

    def test_reproducible_release(self):
        for width in ("40", "160"):
            result = subprocess.check_output([sys.executable, "-m", "scripts.manpage", "2026-12-21"],
                                             cwd=Path(manpage.__file__).parents[1], env=dict(os.environ, COLUMNS=width))
            self.assertEqual(result, self.page.encode())
        self.assertIn("2026-12-21", self.page)
        self.assertNotEqual(self.page, manpage.render("2026-12-22"))

    def test_render(self):
        for command in (["mandoc", "-Tlint", "-Wwarning"], ["groff", "-man", "-Tutf8", "-ww"]):
            if shutil.which(command[0]):
                result = subprocess.run(command, input=self.page, capture_output=True, text=True)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(result.stderr, "")
                if command[0] == "groff":
                    self.assertIn("solara", result.stdout)
